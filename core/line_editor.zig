//! The session's line editor: one entry, possibly of several lines, edited in
//! place in the terminal's normal screen, with history and completion. The
//! caller supplies the language: whether an entry is finished, the colour of
//! each byte and the names to complete.

const std = @import("std");
const posix = std.posix;
const Allocator = std.mem.Allocator;
const Bytes = std.ArrayList(u8);

extern "c" fn isatty(fd: c_int) c_int;
extern "c" fn ioctl(fd: c_int, request: c_ulong, ...) c_int;
extern "c" fn wcwidth(character: u32) c_int;
extern "c" fn setlocale(category: c_int, locale: ?[*:0]const u8) ?[*:0]const u8;
extern "c" fn tcgetattr(fd: c_int, state: *Termios) c_int;
extern "c" fn tcsetattr(fd: c_int, action: c_int, state: *const Termios) c_int;
extern "c" fn raise(signal: c_int) c_int;
extern "c" fn flock(fd: c_int, operation: c_int) c_int;

const tcsadrain = 1;

/// libc's `termios` has more control characters than the kernel's, which is
/// the one Zig declares; the fields named here lie where the two agree.
const Termios = extern struct {
    state: posix.termios,
    rest: [64]u8,
};

// ---- Display width ----

/// `wcwidth` knows nothing past ASCII in the C locale.
pub fn useUtf8() void {
    const ctype = 0;
    if (setlocale(ctype, "C.UTF-8") == null) _ = setlocale(ctype, "");
}

pub const Glyph = struct { len: usize, width: usize, printable: bool };

/// The character that starts `bytes`, as it is drawn: a tab is two spaces, any
/// other control or invalid byte one replacement mark.
pub fn glyph(bytes: []const u8) Glyph {
    const first = bytes[0];
    if (first == '\t') return .{ .len = 1, .width = 2, .printable = false };
    if (first >= 0x20 and first < 0x7f) return .{ .len = 1, .width = 1, .printable = true };
    const bad: Glyph = .{ .len = 1, .width = 1, .printable = false };
    const length = std.unicode.utf8ByteSequenceLength(first) catch return bad;
    if (length == 1 or length > bytes.len) return bad;
    const point = std.unicode.utf8Decode(bytes[0..length]) catch return bad;
    const columns = wcwidth(point);
    if (columns < 0) return .{ .len = length, .width = 1, .printable = false };
    return .{ .len = length, .width = @intCast(columns), .printable = true };
}

pub fn width(bytes: []const u8) usize {
    var total: usize = 0;
    var i: usize = 0;
    while (i < bytes.len) {
        const g = glyph(bytes[i..]);
        total += g.width;
        i += g.len;
    }
    return total;
}

/// The width of a line with the colour codes in it.
pub fn visible(bytes: []const u8) usize {
    var total: usize = 0;
    var i: usize = 0;
    while (i < bytes.len) {
        if (bytes[i] == 0x1b) {
            i = (std.mem.indexOfScalarPos(u8, bytes, i, 'm') orelse return total) + 1;
            continue;
        }
        const g = glyph(bytes[i..]);
        total += g.width;
        i += g.len;
    }
    return total;
}

pub fn appendGlyph(a: Allocator, out: *Bytes, bytes: []const u8, g: Glyph) !void {
    if (g.printable) return out.appendSlice(a, bytes[0..g.len]);
    try out.appendSlice(a, if (bytes[0] == '\t') "  " else "\u{fffd}");
}

// ---- Editing ----

fn continuation(byte: u8) bool {
    return byte & 0xc0 == 0x80;
}

/// The start of the character before `at`, with any combining marks on it.
pub fn previous(text: []const u8, at: usize) usize {
    var i = at;
    while (i != 0) {
        i -= 1;
        while (i != 0 and continuation(text[i])) i -= 1;
        if (text[i] == '\n' or glyph(text[i..]).width != 0) break;
    }
    return i;
}

pub fn next(text: []const u8, at: usize) usize {
    if (at >= text.len) return text.len;
    var i = at + glyph(text[at..]).len;
    while (i < text.len and text[i] != '\n' and glyph(text[i..]).width == 0) i += glyph(text[i..]).len;
    return i;
}

fn wordByte(byte: u8) bool {
    return std.ascii.isAlphanumeric(byte) or byte == '_' or byte >= 0x80;
}

pub fn wordLeft(text: []const u8, at: usize) usize {
    var i = at;
    while (i != 0 and !wordByte(text[i - 1])) i -= 1;
    while (i != 0 and wordByte(text[i - 1])) i -= 1;
    return i;
}

pub fn wordRight(text: []const u8, at: usize) usize {
    var i = at;
    while (i < text.len and !wordByte(text[i])) i += 1;
    while (i < text.len and wordByte(text[i])) i += 1;
    return i;
}

/// Where Ctrl-W stops: back over spaces, then over what is not a space.
pub fn spaceWordLeft(text: []const u8, at: usize) usize {
    var i = at;
    while (i != 0 and (text[i - 1] == ' ' or text[i - 1] == '\n')) i -= 1;
    while (i != 0 and text[i - 1] != ' ' and text[i - 1] != '\n') i -= 1;
    return i;
}

pub fn lineStart(text: []const u8, at: usize) usize {
    return if (std.mem.lastIndexOfScalar(u8, text[0..at], '\n')) |i| i + 1 else 0;
}

pub fn lineEnd(text: []const u8, at: usize) usize {
    return std.mem.indexOfScalarPos(u8, text, at, '\n') orelse text.len;
}

/// The same column one line up or down, or null at the first or last line.
pub fn verticalMove(text: []const u8, at: usize, down: bool) ?usize {
    const start = lineStart(text, at);
    const column = width(text[start..at]);
    var i: usize = undefined;
    if (down) {
        const end = lineEnd(text, at);
        if (end == text.len) return null;
        i = end + 1;
    } else {
        if (start == 0) return null;
        i = lineStart(text, start - 1);
    }
    const end = lineEnd(text, i);
    var used: usize = 0;
    while (i < end) {
        const g = glyph(text[i..]);
        if (used + g.width > column) break;
        used += g.width;
        i += g.len;
    }
    return i;
}

/// How far to indent the line after `line`: as that one, and two more if it
/// leaves a block or a bracket open. `classes` are the colours of its bytes.
pub fn indentAfter(line: []const u8, classes: []const u8) usize {
    var spaces: usize = 0;
    while (spaces < line.len and line[spaces] == ' ') spaces += 1;
    var open: isize = 0;
    var last: u8 = 0;
    for (line, classes) |byte, class| {
        if (class == @backingInt(Class.string) or class == @backingInt(Class.comment) or byte == ' ' or byte == '\t') continue;
        last = byte;
        if (byte == '(' or byte == '[') open += 1;
        if (byte == ')' or byte == ']') open -= 1;
    }
    return spaces + @as(usize, if (last == ':' or open > 0) 2 else 0);
}

pub fn commonPrefix(words: []const []const u8) []const u8 {
    if (words.len == 0) return "";
    var length = words[0].len;
    for (words[1..]) |word| {
        var i: usize = 0;
        while (i < length and i < word.len and word[i] == words[0][i]) i += 1;
        length = i;
    }
    while (length != 0 and length < words[0].len and continuation(words[0][length])) length -= 1;
    return words[0][0..length];
}

/// The start of the name that ends at `at`; a leading `:` belongs to a command.
pub fn completionStart(text: []const u8, at: usize) usize {
    var i = at;
    while (i != 0 and (wordByte(text[i - 1]) or text[i - 1] == '$' or text[i - 1] == '@')) i -= 1;
    if (i == 1 and text[0] == ':') i = 0;
    return i;
}

// ---- Keys ----

pub const Key = union(enum) {
    text: u8,
    enter,
    newline,
    tab,
    backspace,
    delete,
    left,
    right,
    up,
    down,
    home,
    end,
    word_left,
    word_right,
    kill_word,
    kill_word_right,
    kill_home,
    kill_end,
    clear,
    cancel,
    eof,
    suspend_,
    paste_start,
    other,
};

pub fn control(byte: u8) Key {
    return switch (byte) {
        1 => .home,
        2 => .left,
        3 => .cancel,
        4 => .eof,
        5 => .end,
        6 => .right,
        8, 127 => .backspace,
        9 => .tab,
        10, 13 => .enter,
        11 => .kill_end,
        12 => .clear,
        14 => .down,
        16 => .up,
        21 => .kill_home,
        23 => .kill_word,
        26 => .suspend_,
        else => if (byte < 32) .other else .{ .text = byte },
    };
}

/// What an escape sequence means; `sequence` is what follows ESC.
pub fn escape(sequence: []const u8) Key {
    if (sequence.len == 0) return .other;
    if (sequence.len == 1) return switch (sequence[0]) {
        'b' => .word_left,
        'f' => .word_right,
        'd' => .kill_word_right,
        8, 127 => .kill_word,
        10, 13 => .newline,
        else => .other,
    };
    const final = sequence[sequence.len - 1];
    const body = sequence[1 .. sequence.len - 1];
    const modified = std.mem.indexOfScalar(u8, body, ';') != null;
    return switch (final) {
        'A' => .up,
        'B' => .down,
        'C' => if (modified) .word_right else .right,
        'D' => if (modified) .word_left else .left,
        'H' => .home,
        'F' => .end,
        '~' => if (std.mem.eql(u8, body, "1") or std.mem.eql(u8, body, "7"))
            .home
        else if (std.mem.eql(u8, body, "4") or std.mem.eql(u8, body, "8"))
            .end
        else if (std.mem.eql(u8, body, "3"))
            .delete
        else if (std.mem.eql(u8, body, "200"))
            .paste_start
        else
            .other,
        else => .other,
    };
}

// ---- Colours ----

pub const Class = enum(u8) { plain, string, number, comment, keyword, global };
pub const marked: u8 = 0x80;

fn sgr(class: u8) []const u8 {
    return switch (@as(Class, @fromBackingInt(class & ~marked))) {
        .plain => "",
        .string => "32",
        .number => "36",
        .comment => "2",
        .keyword => "35",
        .global => "33",
    };
}

// ---- Layout ----

pub const Row = struct {
    start: usize,
    end: usize,
    /// 0 the prompt, 1 a new line of the entry, 2 the rest of a wrapped one.
    kind: u8,
};

pub const Layout = struct {
    rows: std.ArrayList(Row) = .empty,
    cursor_row: usize = 0,
    cursor_column: usize = 2,

    pub fn deinit(layout: *Layout, a: Allocator) void {
        layout.rows.deinit(a);
    }
};

/// Break the entry into the rows it is drawn on. Every row starts with two
/// columns of prompt and leaves the terminal's last column free.
pub fn arrange(a: Allocator, text: []const u8, cursor: usize, columns: usize) !Layout {
    var layout: Layout = .{};
    errdefer layout.deinit(a);
    const limit = @max(columns, 8) - 1;
    var row: Row = .{ .start = 0, .end = 0, .kind = 0 };
    var column: usize = 2;
    var i: usize = 0;
    while (i < text.len) {
        const g = glyph(text[i..]);
        if (text[i] != '\n' and column + g.width > limit) {
            row.end = i;
            try layout.rows.append(a, row);
            row = .{ .start = i, .end = i, .kind = 2 };
            column = 2;
        }
        if (i == cursor) {
            layout.cursor_row = layout.rows.items.len;
            layout.cursor_column = column;
        }
        if (text[i] == '\n') {
            row.end = i;
            try layout.rows.append(a, row);
            row = .{ .start = i + 1, .end = i + 1, .kind = 1 };
            column = 2;
        } else column += g.width;
        i += g.len;
    }
    row.end = text.len;
    try layout.rows.append(a, row);
    if (cursor >= text.len) {
        layout.cursor_row = layout.rows.items.len - 1;
        layout.cursor_column = column;
    }
    return layout;
}

// ---- The terminal ----

var saved: Termios = undefined;
var have_saved = false;
var colored_output = false;
var escapes = false;
pub var interrupted: std.atomic.Value(bool) = .init(false);
var resized: std.atomic.Value(bool) = .init(false);

fn write(bytes: []const u8) void {
    var rest = bytes;
    while (rest.len != 0) {
        const count = std.c.write(1, rest.ptr, rest.len);
        if (count > 0) rest = rest[@intCast(count)..] else if (posix.errno(count) != .INTR) return;
    }
}

/// The terminal as the session found it. Safe in a signal handler.
pub fn restore() void {
    if (!have_saved) return;
    if (escapes) write(if (colored_output) "\x1b[?2004l\x1b[0m\x1b[?25h" else "\x1b[?2004l\x1b[?25h");
    _ = tcsetattr(0, tcsadrain, &saved);
}

fn cooked() void {
    if (!have_saved) return;
    write("\x1b[?2004l");
    _ = tcsetattr(0, tcsadrain, &saved);
}

/// Keys one at a time, unechoed; output processing stays, so that a panic's
/// report still reads normally.
fn raw() void {
    var copy = saved;
    const state = &copy.state;
    state.lflag.ICANON = false;
    state.lflag.ECHO = false;
    state.lflag.ISIG = false;
    state.lflag.IEXTEN = false;
    state.iflag.IXON = false;
    state.iflag.ICRNL = false;
    state.cc[@backingInt(std.c.V.MIN)] = 1;
    state.cc[@backingInt(std.c.V.TIME)] = 0;
    _ = tcsetattr(0, tcsadrain, &copy);
    write("\x1b[?2004h");
}

fn onInterrupt(_: posix.SIG) callconv(.c) void {
    interrupted.store(true, .monotonic);
}

fn onResize(_: posix.SIG) callconv(.c) void {
    resized.store(true, .monotonic);
}

/// Restore the terminal, then die of the signal as if unhandled.
fn onFatal(signal: posix.SIG) callconv(.c) void {
    restore();
    const default: posix.Sigaction = .{ .handler = .{ .handler = posix.SIG.DFL }, .mask = posix.sigemptyset(), .flags = 0 };
    posix.sigaction(signal, &default, null);
    _ = raise(@intCast(@backingInt(signal)));
}

fn handle(signal: posix.SIG, handler: *const fn (posix.SIG) callconv(.c) void) void {
    // No SA_RESTART: a waiting read must notice.
    const action: posix.Sigaction = .{ .handler = .{ .handler = handler }, .mask = posix.sigemptyset(), .flags = 0 };
    posix.sigaction(signal, &action, null);
}

/// Take charge of an interactive terminal. A panic ends in SIGABRT, so the
/// fatal handlers cover it too.
pub fn install(color: bool, editing: bool) void {
    escapes = editing;
    have_saved = tcgetattr(0, &saved) == 0;
    colored_output = color;
    handle(.INT, onInterrupt);
    handle(.WINCH, onResize);
    for ([_]posix.SIG{ .TERM, .HUP, .QUIT, .ABRT, .SEGV, .BUS, .ILL, .FPE }) |signal| handle(signal, onFatal);
}

/// Put back what a command of the last entry may have changed.
pub fn settle() void {
    if (have_saved) _ = tcsetattr(0, tcsadrain, &saved);
}

pub const Size = struct { rows: usize = 24, columns: usize = 80 };

pub fn size() Size {
    var dim: posix.winsize = undefined;
    if (ioctl(1, @as(c_ulong, posix.T.IOCGWINSZ), &dim) == 0 and dim.row != 0 and dim.col != 0)
        return .{ .rows = dim.row, .columns = dim.col };
    return .{};
}

/// Whether a byte arrives within `milliseconds`.
fn pending(milliseconds: i32) bool {
    var watched = [_]posix.pollfd{.{ .fd = 0, .events = posix.POLL.IN, .revents = 0 }};
    return (posix.poll(&watched, milliseconds) catch 0) != 0;
}

const Input = union(enum) { byte: u8, resize, interrupt, closed };

/// One byte at a time, so that what follows an entry stays in the terminal
/// for the entry itself to read.
fn readByte() Input {
    while (true) {
        if (resized.swap(false, .monotonic)) return .resize;
        if (interrupted.swap(false, .monotonic)) return .interrupt;
        var byte: [1]u8 = undefined;
        // The timeout covers a signal that lands before the wait.
        if (!pending(100)) continue;
        const count = std.c.read(0, &byte, 1);
        if (count == 1) return .{ .byte = byte[0] };
        if (count == 0 or (posix.errno(count) != .INTR and posix.errno(count) != .AGAIN)) return .closed;
    }
}

fn readEscape(buffer: *[16]u8) []const u8 {
    var length: usize = 0;
    while (length < buffer.len and pending(if (length == 0) 50 else 200)) {
        const byte = switch (readByte()) {
            .byte => |b| b,
            else => break,
        };
        buffer[length] = byte;
        length += 1;
        if (length == 1) {
            if (byte != '[' and byte != 'O') break;
        } else if (byte >= 0x40 and byte <= 0x7e) break;
    }
    return buffer[0..length];
}

// ---- History ----

pub const History = struct {
    a: Allocator,
    entries: std.ArrayList([]const u8) = .empty,
    /// Null when there is nowhere to keep it.
    path: ?[:0]const u8 = null,

    const limit = 1000;

    /// One entry per line: newlines and backslashes are escaped.
    pub fn encode(a: Allocator, out: *Bytes, entry: []const u8) !void {
        for (entry) |byte| switch (byte) {
            '\n' => try out.appendSlice(a, "\\n"),
            '\\' => try out.appendSlice(a, "\\\\"),
            else => try out.append(a, byte),
        };
        try out.append(a, '\n');
    }

    pub fn decode(a: Allocator, line: []const u8) ![]u8 {
        var out: Bytes = .empty;
        var i: usize = 0;
        while (i < line.len) : (i += 1) {
            if (line[i] == '\\' and i + 1 < line.len) {
                i += 1;
                try out.append(a, if (line[i] == 'n') '\n' else line[i]);
            } else try out.append(a, line[i]);
        }
        return out.toOwnedSlice(a);
    }

    pub fn open(a: Allocator) History {
        var history: History = .{ .a = a };
        const state = std.c.getenv("XDG_STATE_HOME");
        const directory = if (state != null and std.mem.span(state.?).len != 0)
            std.fmt.allocPrint(a, "{s}/grappa", .{std.mem.span(state.?)}) catch return history
        else if (std.c.getenv("HOME")) |home|
            std.fmt.allocPrint(a, "{s}/.local/state/grappa", .{std.mem.span(home)}) catch return history
        else
            return history;
        // A folder that cannot be made shows when the file cannot be opened.
        var end: usize = 1;
        while (end <= directory.len) : (end += 1) {
            if (end != directory.len and directory[end] != '/') continue;
            const part = a.dupeSentinel(u8, directory[0..end], 0) catch return history;
            _ = std.c.mkdir(part.ptr, 0o700);
        }
        history.path = std.fmt.allocPrintSentinel(a, "{s}/history", .{directory}, 0) catch return history;
        history.load() catch {};
        return history;
    }

    fn readAll(a: Allocator, path: [:0]const u8) !Bytes {
        var data: Bytes = .empty;
        const fd = std.c.open(path.ptr, .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, @as(c_uint, 0));
        if (fd < 0) return data;
        defer _ = std.c.close(fd);
        var chunk: [4096]u8 = undefined;
        while (true) {
            const count = std.c.read(fd, &chunk, chunk.len);
            if (count <= 0) return data;
            try data.appendSlice(a, chunk[0..@intCast(count)]);
        }
    }

    fn load(history: *History) !void {
        var data = try readAll(history.a, history.path.?);
        defer data.deinit(history.a);
        var lines = std.mem.tokenizeScalar(u8, data.items, '\n');
        while (lines.next()) |line| try history.entries.append(history.a, try decode(history.a, line));
        if (history.entries.items.len > limit)
            try history.entries.replaceRange(history.a, 0, history.entries.items.len - limit, &.{});
    }

    fn writeFile(path: [:0]const u8, flags: std.c.O, bytes: []const u8) void {
        const fd = std.c.open(path.ptr, flags, @as(c_uint, 0o600));
        if (fd < 0) return;
        defer _ = std.c.close(fd);
        _ = std.c.fchmod(fd, 0o600);
        _ = std.c.write(fd, bytes.ptr, bytes.len);
    }

    /// Append under a lock, and cut the file back to the last `limit` lines,
    /// so that sessions running side by side keep each other's entries.
    pub fn add(history: *History, entry: []const u8) !void {
        if (entry.len == 0 or entry[0] == ' ') return;
        const last = history.entries.getLastOrNull();
        if (last != null and std.mem.eql(u8, last.?, entry)) return;
        try history.entries.append(history.a, try history.a.dupe(u8, entry));
        const path = history.path orelse return;
        const a = history.a;
        const lock_path = try std.fmt.allocPrintSentinel(a, "{s}.lock", .{path}, 0);
        defer a.free(lock_path);
        const lock = std.c.open(lock_path.ptr, .{ .ACCMODE = .RDWR, .CREAT = true, .CLOEXEC = true }, @as(c_uint, 0o600));
        if (lock < 0) return;
        defer _ = std.c.close(lock);
        _ = flock(lock, 2);
        var line: Bytes = .empty;
        defer line.deinit(a);
        try encode(a, &line, entry);
        writeFile(path, .{ .ACCMODE = .WRONLY, .CREAT = true, .APPEND = true, .CLOEXEC = true }, line.items);
        var data = try readAll(a, path);
        defer data.deinit(a);
        var count = std.mem.count(u8, data.items, "\n");
        if (count <= limit) return;
        var start: usize = 0;
        while (count > limit) : (count -= 1) start = std.mem.indexOfScalarPos(u8, data.items, start, '\n').? + 1;
        const temporary = try std.fmt.allocPrintSentinel(a, "{s}.new", .{path}, 0);
        defer a.free(temporary);
        writeFile(temporary, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true, .CLOEXEC = true }, data.items[start..]);
        _ = std.c.rename(temporary.ptr, path.ptr);
    }
};

// ---- The editor ----

pub const Result = enum { submit, cancelled, eof };

pub const Editor = struct {
    a: Allocator,
    history: *History,
    color: bool,
    text: Bytes = .empty,
    cursor: usize = 0,
    /// Screen row of the cursor, from the first drawn row.
    cursor_row: usize = 0,
    /// Width of each drawn row, to follow the terminal's reflow on a resize.
    drawn: std.ArrayList(usize) = .empty,
    top: usize = 0,
    listing: []const []const u8 = &.{},

    /// Edit one entry into `editor.text`. `host` answers `incomplete(text)`,
    /// `highlight(text, classes)` and `complete(start_of_name)`.
    pub fn read(editor: *Editor, host: anytype) !Result {
        const a = editor.a;
        editor.text.clearRetainingCapacity();
        editor.cursor = 0;
        editor.cursor_row = 0;
        editor.top = 0;
        editor.listing = &.{};
        editor.drawn.clearRetainingCapacity();
        var at = editor.history.entries.items.len;
        var typed: []u8 = try a.alloc(u8, 0);
        defer a.free(typed);
        interrupted.store(false, .monotonic);
        raw();
        defer cooked();
        try editor.draw(host, false);
        while (true) {
            const key: Key = switch (readByte()) {
                .closed => return .eof,
                .resize => {
                    editor.reflow();
                    try editor.draw(host, false);
                    continue;
                },
                .interrupt => .cancel,
                .byte => |byte| if (byte == 27) blk: {
                    var buffer: [16]u8 = undefined;
                    break :blk escape(readEscape(&buffer));
                } else control(byte),
            };
            editor.listing = &.{};
            const text = editor.text.items;
            const cursor = editor.cursor;
            switch (key) {
                .text => |byte| {
                    if (byte == '.') editor.dedent();
                    try editor.insert(&.{byte});
                    // The rest of a multibyte character is already on its way.
                    if (byte >= 0x80 and pending(0)) continue;
                },
                .newline => try editor.breakLine(host),
                .enter => {
                    const command = text.len != 0 and text[0] == ':';
                    if (command or !host.incomplete(text)) {
                        try editor.finish(host, "");
                        return .submit;
                    }
                    try editor.breakLine(host);
                },
                .tab => try editor.complete(host),
                .backspace => editor.remove(previous(text, cursor), cursor),
                .delete => editor.remove(cursor, next(text, cursor)),
                .eof => {
                    if (text.len == 0) {
                        try editor.finish(host, "");
                        return .eof;
                    }
                    editor.remove(cursor, next(text, cursor));
                },
                .left => editor.cursor = previous(text, cursor),
                .right => editor.cursor = next(text, cursor),
                .word_left => editor.cursor = wordLeft(text, cursor),
                .word_right => editor.cursor = wordRight(text, cursor),
                .home => editor.cursor = lineStart(text, cursor),
                .end => editor.cursor = lineEnd(text, cursor),
                .kill_word => editor.remove(spaceWordLeft(text, cursor), cursor),
                .kill_word_right => editor.remove(cursor, wordRight(text, cursor)),
                .kill_home => editor.remove(lineStart(text, cursor), cursor),
                .kill_end => editor.remove(cursor, if (lineEnd(text, cursor) == cursor) next(text, cursor) else lineEnd(text, cursor)),
                .up, .down => if (verticalMove(text, cursor, key == .down)) |to| {
                    editor.cursor = to;
                } else {
                    const entries = editor.history.entries.items;
                    if (key == .up and at == 0) continue;
                    if (key == .down and at == entries.len) continue;
                    if (at == entries.len) {
                        a.free(typed);
                        typed = try a.dupe(u8, text);
                    }
                    at = if (key == .up) at - 1 else at + 1;
                    editor.text.clearRetainingCapacity();
                    try editor.text.appendSlice(a, if (at == entries.len) typed else entries[at]);
                    editor.cursor = editor.text.items.len;
                },
                .clear => {
                    write("\x1b[H\x1b[2J");
                    editor.cursor_row = 0;
                    editor.drawn.clearRetainingCapacity();
                },
                .cancel => {
                    try editor.finish(host, "^C");
                    return .cancelled;
                },
                .suspend_ => {
                    cooked();
                    _ = std.c.kill(0, .TSTP);
                    raw();
                    editor.cursor_row = 0;
                    editor.drawn.clearRetainingCapacity();
                },
                .paste_start => try editor.paste(),
                .other => {},
            }
            // A burst of input is drawn once, at its end.
            if (!pending(0)) try editor.draw(host, false);
        }
    }

    fn insert(editor: *Editor, bytes: []const u8) !void {
        try editor.text.insertSlice(editor.a, editor.cursor, bytes);
        editor.cursor += bytes.len;
    }

    fn remove(editor: *Editor, from: usize, to: usize) void {
        editor.text.replaceRange(editor.a, from, to - from, &.{}) catch unreachable;
        editor.cursor = from;
    }

    /// A `.` that starts a line closes a block: move it out one step.
    fn dedent(editor: *Editor) void {
        const start = lineStart(editor.text.items, editor.cursor);
        const before = editor.text.items[start..editor.cursor];
        if (start == 0 or before.len < 2 or std.mem.indexOfNone(u8, before, " ") != null) return;
        editor.remove(editor.cursor - 2, editor.cursor);
    }

    fn breakLine(editor: *Editor, host: anytype) !void {
        const text = editor.text.items;
        const classes = try editor.a.alloc(u8, text.len);
        defer editor.a.free(classes);
        host.highlight(text, classes);
        const start = lineStart(text, editor.cursor);
        const indent = indentAfter(text[start..editor.cursor], classes[start..editor.cursor]);
        try editor.insert("\n");
        for (0..indent) |_| try editor.insert(" ");
    }

    /// A pasted block goes in as it is, to be run as one entry.
    fn paste(editor: *Editor) !void {
        const end = "\x1b[201~";
        var block: Bytes = .empty;
        defer block.deinit(editor.a);
        while (!std.mem.endsWith(u8, block.items, end)) {
            const byte = switch (readByte()) {
                .byte => |b| b,
                .resize, .interrupt => continue,
                .closed => break,
            };
            // Terminals send a carriage return for each line end.
            if (byte == '\n' and block.items.len != 0 and block.items[block.items.len - 1] == '\r') {
                block.items[block.items.len - 1] = '\n';
            } else try block.append(editor.a, byte);
        }
        if (std.mem.endsWith(u8, block.items, end)) block.items.len -= end.len;
        std.mem.replaceScalar(u8, block.items, '\r', '\n');
        while (block.items.len != 0 and block.items[block.items.len - 1] == '\n') block.items.len -= 1;
        try editor.insert(block.items);
    }

    fn complete(editor: *Editor, host: anytype) !void {
        const start = completionStart(editor.text.items, editor.cursor);
        const word = editor.text.items[start..editor.cursor];
        if (word.len == 0) return editor.insert("  ");
        const found: []const []const u8 = try host.complete(word);
        if (found.len == 0) return;
        const prefix = commonPrefix(found);
        if (prefix.len > word.len) {
            try editor.insert(prefix[word.len..]);
        } else if (found.len > 1) editor.listing = found;
    }

    /// After a resize the terminal has rewrapped the old rows.
    fn reflow(editor: *Editor) void {
        const columns = size().columns;
        var row: usize = 0;
        for (editor.drawn.items[0..@min(editor.cursor_row, editor.drawn.items.len)]) |used| row += @max(1, (used + columns - 1) / columns);
        editor.cursor_row = row;
    }

    fn finish(editor: *Editor, host: anytype, note: []const u8) !void {
        editor.cursor = editor.text.items.len;
        editor.listing = &.{};
        try editor.draw(host, true);
        if (note.len != 0) {
            write(if (editor.color) "\x1b[2m" else "");
            write(note);
            write(if (editor.color) "\x1b[0m" else "");
        }
        write("\r\n");
    }

    /// Redraw the entry over its last drawing, in one write. `final` draws all
    /// of it, to stay on the screen.
    fn draw(editor: *Editor, host: anytype, final: bool) !void {
        const a = editor.a;
        const text = editor.text.items;
        const screen = size();
        var layout = try arrange(a, text, editor.cursor, screen.columns);
        defer layout.deinit(a);
        const classes = try a.alloc(u8, text.len);
        defer a.free(classes);
        host.highlight(text, classes);
        if (!final) mark(text, classes, editor.cursor);

        var list: Bytes = .empty;
        defer list.deinit(a);
        var list_rows: usize = 0;
        if (editor.listing.len != 0) list_rows = try editor.drawList(&list, screen);

        // An entry taller than the screen scrolls inside it.
        const height = @max(1, screen.rows -| (list_rows + 1));
        const count = layout.rows.items.len;
        if (layout.cursor_row < editor.top) editor.top = layout.cursor_row;
        if (layout.cursor_row >= editor.top + height) editor.top = layout.cursor_row - height + 1;
        editor.top = @min(editor.top, count -| height);
        const first = if (final) 0 else editor.top;
        const last = if (final) count else @min(count, editor.top + height);

        var out: Bytes = .empty;
        defer out.deinit(a);
        try out.appendSlice(a, "\x1b[?25l\r");
        if (editor.cursor_row != 0) try out.print(a, "\x1b[{d}A", .{editor.cursor_row});
        editor.drawn.clearRetainingCapacity();
        for (layout.rows.items[first..last], first..) |row, index| {
            if (index != first) try out.appendSlice(a, "\r\n");
            const prefix: []const u8 = switch (row.kind) {
                0 => "\u{203a} ",
                1 => "\u{b7} ",
                else => "  ",
            };
            if (editor.color and row.kind != 2) try out.appendSlice(a, if (row.kind == 0) "\x1b[1;35m" else "\x1b[2m");
            try out.appendSlice(a, prefix);
            if (editor.color and row.kind != 2) try out.appendSlice(a, "\x1b[0m");
            var used: usize = 2;
            var class: u8 = 0;
            var i = row.start;
            while (i < row.end) {
                const g = glyph(text[i..]);
                if (editor.color and classes[i] != class) {
                    class = classes[i];
                    try out.appendSlice(a, "\x1b[0m");
                    if (sgr(class).len != 0) try out.print(a, "\x1b[{s}m", .{sgr(class)});
                    if (class & marked != 0) try out.appendSlice(a, "\x1b[1;4m");
                }
                try appendGlyph(a, &out, text[i..], g);
                used += g.width;
                i += g.len;
            }
            if (class != 0) try out.appendSlice(a, "\x1b[0m");
            try out.appendSlice(a, "\x1b[K");
            try editor.drawn.append(a, used);
        }
        try out.appendSlice(a, "\x1b[J");
        try out.appendSlice(a, list.items);
        const cursor_row = layout.cursor_row - first;
        const below = last - first - 1 + list_rows - cursor_row;
        if (below != 0) try out.print(a, "\x1b[{d}A", .{below});
        try out.append(a, '\r');
        if (final) {
            // Leave the cursor at the end of the last row.
            if (below != 0) try out.print(a, "\x1b[{d}B", .{below});
        }
        if (layout.cursor_column != 0) try out.print(a, "\x1b[{d}C", .{layout.cursor_column});
        try out.appendSlice(a, "\x1b[?25h");
        editor.cursor_row = cursor_row;
        write(out.items);
    }

    /// The candidates in dim columns under the entry; answers the rows used.
    fn drawList(editor: *Editor, out: *Bytes, screen: Size) !usize {
        const a = editor.a;
        var widest: usize = 0;
        for (editor.listing) |word| widest = @max(widest, width(word));
        const columns = @max(1, (screen.columns -| 3) / (widest + 2));
        const limit = @max(1, @min(8, screen.rows -| 2));
        var rows: usize = 0;
        var shown: usize = 0;
        while (shown < editor.listing.len and rows < limit) : (rows += 1) {
            try out.appendSlice(a, "\r\n");
            if (editor.color) try out.appendSlice(a, "\x1b[2m");
            try out.appendSlice(a, "  ");
            if (rows + 1 == limit and editor.listing.len - shown > columns) {
                try out.print(a, "\u{2026} {d} more", .{editor.listing.len - shown});
                shown = editor.listing.len;
            } else for (0..columns) |column| {
                if (shown == editor.listing.len) break;
                const word = editor.listing[shown];
                shown += 1;
                try out.appendSlice(a, word);
                if (column + 1 < columns and shown < editor.listing.len)
                    for (0..widest + 2 - width(word)) |_| try out.append(a, ' ');
            }
            if (editor.color) try out.appendSlice(a, "\x1b[0m");
            try out.appendSlice(a, "\x1b[K");
        }
        return rows;
    }
};

/// Mark the bracket under or before the cursor and its partner, if it has one.
pub fn mark(text: []const u8, classes: []u8, cursor: usize) void {
    const here = if (cursor < text.len and bracket(text, classes, cursor) != 0)
        cursor
    else if (cursor != 0 and bracket(text, classes, cursor - 1) != 0)
        cursor - 1
    else
        return;
    const step = bracket(text, classes, here);
    var depth: isize = 0;
    var i = here;
    while (true) {
        depth += bracket(text, classes, i);
        if (depth == 0) break;
        if (step > 0) {
            i += 1;
            if (i == text.len) return;
        } else {
            if (i == 0) return;
            i -= 1;
        }
    }
    classes[here] |= marked;
    classes[i] |= marked;
}

fn bracket(text: []const u8, classes: []const u8, i: usize) isize {
    const class = classes[i] & ~marked;
    if (class == @backingInt(Class.string) or class == @backingInt(Class.comment)) return 0;
    return switch (text[i]) {
        '(', '[' => 1,
        ')', ']' => -1,
        else => 0,
    };
}

const testing = std.testing;

test "editing moves by character, not byte" {
    useUtf8();
    const text = "a\u{e9}b";
    try testing.expectEqual(@as(usize, 3), next(text, 1));
    try testing.expectEqual(@as(usize, 1), previous(text, 3));
    // A combining mark goes with its base.
    const marks = "xe\u{301}y";
    try testing.expectEqual(@as(usize, 4), next(marks, 1));
    try testing.expectEqual(@as(usize, 1), previous(marks, 4));
    try testing.expectEqual(@as(usize, 2), width("\u{4e2d}"));
    try testing.expectEqual(@as(usize, 1), width("e\u{301}"));
}

test "words, lines and columns" {
    const text = "foo(bar, baz)\nqux";
    try testing.expectEqual(@as(usize, 9), wordLeft(text, 12));
    try testing.expectEqual(@as(usize, 7), wordRight(text, 3));
    try testing.expectEqual(@as(usize, 9), spaceWordLeft(text, 13));
    try testing.expectEqual(@as(?usize, 16), verticalMove(text, 2, true));
    try testing.expectEqual(@as(?usize, 2), verticalMove(text, 16, false));
    try testing.expectEqual(@as(?usize, null), verticalMove(text, 2, false));
}

test "rows wrap before the last column" {
    var layout = try arrange(testing.allocator, "abcdefghij\nk", 7, 10);
    defer layout.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 3), layout.rows.items.len);
    try testing.expectEqual(@as(usize, 7), layout.rows.items[0].end);
    try testing.expectEqual(@as(usize, 1), layout.cursor_row);
    try testing.expectEqual(@as(usize, 2), layout.cursor_column);
    try testing.expectEqual(@as(u8, 1), layout.rows.items[2].kind);
}

test "indent, prefix, keys and history lines" {
    const none: [16]u8 = @splat(0);
    try testing.expectEqual(@as(usize, 2), indentAfter("f = (x):", none[0..8]));
    try testing.expectEqual(@as(usize, 2), indentAfter("  x = 1", none[0..7]));
    try testing.expectEqual(@as(usize, 2), indentAfter("t = (a=1,", none[0..9]));
    try testing.expectEqualStrings("pre", commonPrefix(&.{ "prefix", "press", "pre" }));
    try testing.expectEqual(Key.word_right, escape("[1;5C"));
    try testing.expectEqual(Key.delete, escape("[3~"));
    try testing.expectEqual(Key.paste_start, escape("[200~"));
    var line: Bytes = .empty;
    defer line.deinit(testing.allocator);
    try History.encode(testing.allocator, &line, "a\\n\nb");
    try testing.expectEqualStrings("a\\\\n\\nb\n", line.items);
    const back = try History.decode(testing.allocator, line.items[0 .. line.items.len - 1]);
    defer testing.allocator.free(back);
    try testing.expectEqualStrings("a\\n\nb", back);
}

test "brackets are matched outside strings" {
    var classes: [7]u8 = @splat(0);
    classes[2] = @backingInt(Class.string);
    mark("(a)(b))", &classes, 0);
    // The bracket in the string pairs with nothing.
    try testing.expect(classes[0] & marked != 0 and classes[6] & marked != 0 and classes[2] & marked == 0);
    mark("(a)(b))", &classes, 3);
    try testing.expect(classes[3] & marked != 0 and classes[5] & marked != 0);
}
