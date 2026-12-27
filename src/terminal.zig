//! Terminal backend for the built-in TUI.
//!
//! The UI (main) thread owns ncurses from `newterm` through `endwin` and
//! `delscreen`; the data thread only exchanges copied snapshots, styled model
//! records, and wide-character key strings through `Session`. See
//! `plans/tui.md` for the ownership rules and `plans/tui-views.md` for the
//! styled and table views.

const std = @import("std");
const posix = std.posix;
const nc = @import("ncurses.zig");

extern "c" fn write(fd: c_int, buffer: [*]const u8, length: usize) isize;
extern "c" fn isatty(fd: c_int) c_int;
extern "c" fn usleep(microseconds: c_uint) c_int;
extern "c" fn ioctl(fd: c_int, request: c_ulong, ...) c_int;
extern "c" fn wcwidth(character: u32) c_int;

pub fn writeAll(fd: c_int, bytes: []const u8) error{Io}!void {
    var remaining = bytes;
    while (remaining.len != 0) {
        const rc = write(fd, remaining.ptr, remaining.len);
        switch (posix.errno(rc)) {
            .SUCCESS => {
                if (rc == 0) return error.Io;
                remaining = remaining[@intCast(rc)..];
            },
            .INTR => continue,
            else => return error.Io,
        }
    }
}

pub fn readLine(a: std.mem.Allocator) (std.mem.Allocator.Error || error{Io})!?[]u8 {
    var buffer: std.ArrayList(u8) = .empty;
    defer buffer.deinit(a);
    var byte: [1]u8 = undefined;
    while (true) {
        const count = posix.read(0, &byte) catch return error.Io;
        if (count == 0) return if (buffer.items.len == 0) null else try buffer.toOwnedSlice(a);
        try buffer.append(a, byte[0]);
        if (byte[0] == '\n') return try buffer.toOwnedSlice(a);
    }
}

const Atomic = std.atomic.Value;
const Capacity = 64;
/// One key event is a short UTF-8 string: at most one encoded wide character.
const KeyBytes = 8;
const ScreenBytes = 16384;
/// One rendered row of wide characters. Screen widths above this are clipped.
const WideCapacity = 2048;

/// A by-value copy of one key event, safe to return outside the session lock.
pub const Key = struct {
    bytes: [KeyBytes]u8 = undefined,
    len: u8 = 0,

    pub fn slice(key: *const Key) []const u8 {
        return key.bytes[0..key.len];
    }
};

/// One queued UI event: a key string, a table selection, or a table
/// activation. A pending selection is superseded by a newer one before the
/// data thread takes it; activations are never coalesced.
pub const Event = union(enum) {
    key: Key,
    select: usize,
    activate: usize,
};

var interrupted: Atomic(bool) = .init(false);

fn onInterrupt(_: posix.SIG) callconv(.c) void {
    interrupted.store(true, .monotonic);
}

pub const Session = struct {
    stopped: Atomic(bool) = .init(false),
    done: Atomic(bool) = .init(false),
    lock: std.atomic.Mutex = .unlocked,
    data: *anyopaque,
    callback: *const fn (*anyopaque, ?*Session) void,
    updates: [ScreenBytes]u8 = undefined,
    generation: usize = 0,
    size: usize = 0,
    /// The frame renders styled (`publishModel`) until the next plain
    /// `publish`; the table geometry and cursor are UI-only view state.
    /// All guarded by the lock like `size` and `generation`.
    styled: bool = false,
    table: bool = false,
    table_rows: usize = 0,
    table_header: usize = 0,
    cursor: usize = 0,
    events: [Capacity]Event = undefined,
    head: usize = 0,
    count: usize = 0,
    busy: bool = false,
    rows: Atomic(u16) = .init(0),
    columns: Atomic(u16) = .init(0),

    fn acquire(s: *Session) void {
        while (!s.lock.tryLock()) std.atomic.spinLoopHint();
    }

    pub fn publish(s: *Session, bytes: []const u8) void {
        s.acquire();
        defer s.lock.unlock();
        s.size = @min(bytes.len, s.updates.len);
        @memcpy(s.updates[0..s.size], bytes[0..s.size]);
        s.generation +%= 1;
        s.styled = false;
        s.table = false;
    }

    /// Publishes a styled model record: the same copy-and-bump semantics as
    /// `publish`, but the frame renders with attributes and a kind-2 record
    /// makes the table view active. The record header is decoded here so the
    /// view is navigable even before the next draw; the spans are decoded on
    /// the UI thread in `draw`.
    pub fn publishModel(s: *Session, model: []const u8) void {
        s.acquire();
        defer s.lock.unlock();
        s.size = @min(model.len, s.updates.len);
        @memcpy(s.updates[0..s.size], model[0..s.size]);
        s.generation +%= 1;
        s.styled = true;
        if (decodeHeader(s.updates[0..s.size])) |header| {
            if (header.kind == 2) {
                s.table = true;
                s.table_rows = header.line_count - header.header_count;
                s.table_header = header.header_count;
                s.cursor = cursorIndex(header.selected, s.table_rows);
            } else s.table = false;
        } else s.table = false;
    }

    pub fn hasFrame(s: *Session) bool {
        s.acquire();
        defer s.lock.unlock();
        return s.generation != 0;
    }

    pub fn stop(s: *Session) void {
        s.stopped.store(true, .release);
    }
    pub fn cancelled(s: *Session) bool {
        return s.stopped.load(.acquire);
    }

    fn post(s: *Session, key: []const u8) void {
        const length = @min(key.len, KeyBytes);
        var event_key: Key = .{ .len = @intCast(length) };
        @memcpy(event_key.bytes[0..length], key[0..length]);
        s.postEvent(.{ .key = event_key });
    }

    /// Queues one event. The full queue drops the event and raises the busy
    /// status (preserved policy), except that a newer selection supersedes
    /// an older pending one in place instead of appending.
    fn postEvent(s: *Session, event: Event) void {
        s.acquire();
        defer s.lock.unlock();
        if (s.count == Capacity) {
            s.busy = true;
            return;
        }
        if (event == .select and s.count != 0) {
            const newest = (s.head + s.count - 1) % Capacity;
            if (s.events[newest] == .select) {
                s.events[newest] = event;
                return;
            }
        }
        const slot = (s.head + s.count) % Capacity;
        s.events[slot] = event;
        s.count += 1;
    }

    /// Returns the next event by value, copied while the lock is held so a
    /// concurrent `postEvent()` into the same slot cannot race the reader.
    fn take(s: *Session) ?Event {
        s.acquire();
        defer s.lock.unlock();
        if (s.count == 0) return null;
        const slot = s.head;
        const event = s.events[slot];
        s.head = (s.head + 1) % Capacity;
        s.count -= 1;
        s.busy = false;
        return event;
    }

    pub fn wait(s: *Session) ?Event {
        while (!s.cancelled()) {
            if (s.take()) |event| return event;
            _ = usleep(8_000);
        }
        return null;
    }

    /// Handles one key code against the active table view, moving the UI
    /// thread's cursor in place. Returns the event to post; null when no
    /// table is active or the code does not drive the view (post the name).
    fn tableKey(s: *Session, code: c_int) ?Event {
        s.acquire();
        defer s.lock.unlock();
        if (!s.table) return null;
        if (code == nc.KEY_ENTER) return .{ .activate = s.cursor };
        const rows = s.table_rows;
        if (rows == 0) return null;
        const target: usize = switch (code) {
            nc.KEY_UP => s.cursor -| 1,
            nc.KEY_DOWN => s.cursor +| 1,
            nc.KEY_HOME => 0,
            nc.KEY_END => std.math.maxInt(usize),
            nc.KEY_PPAGE, nc.KEY_NPAGE => blk: {
                const visible = @as(isize, nc.LINES) - 1 - @as(isize, @intCast(s.table_header));
                const page: usize = @intCast(@max(visible - 1, 1));
                break :blk if (code == nc.KEY_PPAGE) s.cursor -| page else s.cursor +| page;
            },
            else => return null,
        };
        const next = @min(target, rows - 1);
        if (next == s.cursor) return null;
        s.cursor = next;
        return .{ .select = next };
    }

    /// Enter on the active table activates the cursor row instead of being
    /// posted as a character; null when no table is active.
    fn tableEnter(s: *Session) ?Event {
        s.acquire();
        defer s.lock.unlock();
        if (!s.table) return null;
        return .{ .activate = s.cursor };
    }

    fn evaluate(s: *Session) void {
        s.callback(s.data, s);
        s.done.store(true, .release);
    }

    /// Reads the terminal size. Prefers the tty winsize so a resize is visible
    /// even when no SIGWINCH reached curses; falls back to the dimensions
    /// curses negotiated when the pty reports none.
    fn resize(s: *Session) bool {
        var rows: u16 = 0;
        var columns: u16 = 0;
        var dim: posix.winsize = undefined;
        if (ioctl(0, @as(c_ulong, posix.T.IOCGWINSZ), &dim) == 0 and dim.row != 0 and dim.col != 0) {
            rows = dim.row;
            columns = dim.col;
        } else if (nc.LINES > 0 and nc.COLS > 0) {
            rows = @intCast(@min(nc.LINES, @as(c_int, std.math.maxInt(u16))));
            columns = @intCast(@min(nc.COLS, @as(c_int, std.math.maxInt(u16))));
        } else return false;
        const old_rows = s.rows.swap(rows, .monotonic);
        const old_columns = s.columns.swap(columns, .monotonic);
        return old_rows != rows or old_columns != columns;
    }

    fn draw(s: *Session, seen: *usize, was_busy: *bool, colors: bool) void {
        var frame: [ScreenBytes]u8 = undefined;
        s.acquire();
        const size = s.size;
        const busy = s.busy;
        const generation = s.generation;
        const styled = s.styled;
        const table_header = s.table_header;
        const cursor = s.cursor;
        if (generation == seen.* and busy == was_busy.*) {
            s.lock.unlock();
            return;
        }
        @memcpy(frame[0..size], s.updates[0..size]);
        s.lock.unlock();
        seen.* = generation;
        was_busy.* = busy;
        const lines = @max(nc.LINES, 1);
        // Repaint the whole screen on every changed frame, matching the escape
        // backend: it keeps the output textual and the tests' markers whole.
        _ = nc.clear();
        var row: c_int = 0;
        if (styled) {
            row = drawStyled(frame[0..size], lines, colors, table_header, cursor);
            // A malformed styled record falls back to the plain-text frame.
            if (row < 0) row = drawPlain(frame[0..size], lines);
        } else {
            row = drawPlain(frame[0..size], lines);
        }
        // Keep the status line on the last free row; it follows short content.
        const status = if (busy) "[Busy · q to close]" else "[q to close]";
        _ = nc.mvwaddnstr(nc.stdscr, row, 0, status.ptr, @intCast(status.len));
        _ = nc.refresh();
    }
};

/// Decodes one UTF-8 row into wide characters and writes it at the row start.
/// Invalid sequences become `?` so a corrupt snapshot cannot wedge curses.
fn writeRow(row: c_int, bytes: []const u8) void {
    var wide: [WideCapacity]u32 = undefined;
    var count: usize = 0;
    var index: usize = 0;
    const columns = @max(nc.COLS, 1);
    var cells: c_int = 0;
    while (index < bytes.len and count + 1 < wide.len) {
        const length = std.unicode.utf8ByteSequenceLength(bytes[index]) catch {
            if (cells >= columns) break;
            wide[count] = '?';
            count += 1;
            index += 1;
            cells += 1;
            continue;
        };
        if (index + length > bytes.len) break;
        const codepoint = std.unicode.utf8Decode(bytes[index..][0..length]) catch {
            if (cells >= columns) break;
            wide[count] = '?';
            count += 1;
            index += 1;
            cells += 1;
            continue;
        };
        index += length;
        const width = wcwidth(codepoint);
        if (width > 0 and cells + width > columns) break;
        wide[count] = codepoint;
        count += 1;
        if (width > 0) cells += width;
    }
    wide[count] = 0;
    _ = nc.mvwaddwstr(nc.stdscr, row, 0, @ptrCast(&wide));
}

/// Bounds-checked little-endian reader over one copied model record. A read
/// past the end marks the reader truncated and returns null; callers stop
/// rendering or fall back to the plain path instead of crashing.
const Reader = struct {
    bytes: []const u8,
    index: usize = 0,
    truncated: bool = false,

    fn byte(r: *Reader) ?u8 {
        if (r.index >= r.bytes.len) {
            r.truncated = true;
            return null;
        }
        const value = r.bytes[r.index];
        r.index += 1;
        return value;
    }

    fn word(r: *Reader, comptime T: type) ?T {
        if (r.bytes.len - r.index < @sizeOf(T)) {
            r.truncated = true;
            return null;
        }
        var value: T = 0;
        for (0..@sizeOf(T)) |offset| {
            value |= @as(T, r.bytes[r.index + offset]) << @intCast(8 * offset);
        }
        r.index += @sizeOf(T);
        return value;
    }

    fn slice(r: *Reader, length: usize) ?[]const u8 {
        if (r.bytes.len - r.index < length) {
            r.truncated = true;
            return null;
        }
        const value = r.bytes[r.index..][0..length];
        r.index += length;
        return value;
    }
};

/// One styled span: attribute bits, colors, and its UTF-8 text.
const Span = struct {
    attrs: u8,
    fg: u8,
    bg: u8,
    text: []const u8,
};

/// One decoded span of a model record; null when truncated or malformed.
fn readSpan(r: *Reader) ?Span {
    const attrs = r.byte() orelse return null;
    const fg = r.byte() orelse return null;
    const bg = r.byte() orelse return null;
    _ = r.byte() orelse return null; // padding, always zero today
    const length = r.word(u32) orelse return null;
    const text = r.slice(length) orelse return null;
    return .{ .attrs = attrs, .fg = fg, .bg = bg, .text = text };
}

const ModelHeader = struct {
    kind: u8,
    selected: i64,
    header_count: u32,
    line_count: u32,
};

/// Reads the fixed prefix of a model record; null when malformed or
/// truncated, which renders the record as plain text instead.
fn decodeHeader(bytes: []const u8) ?ModelHeader {
    var reader = Reader{ .bytes = bytes };
    const kind = reader.byte() orelse return null;
    var header = ModelHeader{ .kind = kind, .selected = 0, .header_count = 0, .line_count = 0 };
    if (kind == 2) {
        header.selected = @bitCast(reader.word(u64) orelse return null);
        header.header_count = reader.word(u32) orelse return null;
    } else if (kind != 1) return null;
    header.line_count = reader.word(u32) orelse return null;
    if (header.header_count > header.line_count) return null;
    return header;
}

/// Clamps a table's selected row into the row range.
fn cursorIndex(selected: i64, rows: usize) usize {
    if (rows == 0) return 0;
    const last: i64 = @intCast(rows - 1);
    return @intCast(@max(@min(selected, last), 0));
}

/// Maps the model's attribute bits onto curses attributes: 1 bold, 2 dim,
/// 4 underline, 8 reverse, 16 standout.
fn spanAttributes(attrs: u8) nc.chtype {
    var mask: nc.chtype = 0;
    if (attrs & 1 != 0) mask |= nc.A_BOLD;
    if (attrs & 2 != 0) mask |= nc.A_DIM;
    if (attrs & 4 != 0) mask |= nc.A_UNDERLINE;
    if (attrs & 8 != 0) mask |= nc.A_REVERSE;
    if (attrs & 16 != 0) mask |= nc.A_STANDOUT;
    return mask;
}

/// A resolved curses color pair, cached by its wire colors. UI-thread only.
const ColorPair = struct { fg: u8, bg: u8, pair: c_int };
const PairCapacity = 64;
var pair_cache: [PairCapacity]ColorPair = undefined;
var pair_count: usize = 0;

/// Resolves a span's wire colors (0 default, 1..8 black..white) to the
/// `A_COLOR` bits of a curses pair, creating it on first use. Without
/// terminal colors, or for an all-default span, no color bits apply.
fn resolvePair(fg: u8, bg: u8, colors: bool) nc.chtype {
    if (!colors or (fg == 0 and bg == 0)) return 0;
    for (pair_cache[0..pair_count]) |entry| {
        if (entry.fg == fg and entry.bg == bg) return nc.COLOR_PAIR(entry.pair);
    }
    if (pair_count >= PairCapacity) return 0;
    // Pair 0 is the terminal default, so new pairs start at 1; the wire's
    // color 1 (black) is curses color 0, and 0 means the default (-1).
    const pair: c_int = @intCast(pair_count + 1);
    if (pair >= nc.COLOR_PAIRS) return 0;
    const foreground: c_int = if (fg == 0) -1 else @min(@as(c_int, fg) - 1, 7);
    const background: c_int = if (bg == 0) -1 else @min(@as(c_int, bg) - 1, 7);
    _ = nc.init_pair(pair, foreground, background);
    pair_cache[pair_count] = .{ .fg = fg, .bg = bg, .pair = pair };
    pair_count += 1;
    return nc.COLOR_PAIR(pair);
}

/// Writes one styled span at the row's current cell offset, advancing the
/// offset with the same wide-character and clipping rules as `writeRow`.
/// Control bytes (and an embedded newline) render as spaces and invalid
/// bytes as `?`; `reverse` adds the cursor row's reverse attribute.
fn writeSpan(row: c_int, cells: *c_int, span: Span, colors: bool, reverse: bool) void {
    const columns = @max(nc.COLS, 1);
    const start = cells.*;
    var mask = spanAttributes(span.attrs);
    if (reverse) mask |= nc.A_REVERSE;
    var wide: [WideCapacity]u32 = undefined;
    var count: usize = 0;
    var index: usize = 0;
    const bytes = span.text;
    while (index < bytes.len and count + 1 < wide.len) {
        var codepoint: u32 = ' ';
        var advance: usize = 1;
        if (bytes[index] >= 32 and bytes[index] != 127) {
            if (std.unicode.utf8ByteSequenceLength(bytes[index])) |length| {
                if (index + length <= bytes.len) {
                    if (std.unicode.utf8Decode(bytes[index..][0..length])) |decoded| {
                        codepoint = decoded;
                        advance = length;
                    } else |_| {}
                }
            } else |_| {}
        }
        index += advance;
        const width = wcwidth(codepoint);
        if (width > 0 and cells.* + width > columns) break;
        wide[count] = codepoint;
        count += 1;
        if (width > 0) cells.* += width;
    }
    if (count == 0) return;
    wide[count] = 0;
    _ = nc.attron(mask | resolvePair(span.fg, span.bg, colors));
    defer _ = nc.attroff(mask | resolvePair(span.fg, span.bg, colors));
    _ = nc.mvwaddwstr(nc.stdscr, row, @intCast(start), @ptrCast(&wide));
}

/// Renders one styled model record row by row. Returns the row after the
/// last painted line, or -1 when the record is malformed and the plain path
/// must render it instead; a truncated record paints its decoded prefix.
fn drawStyled(frame: []const u8, lines: c_int, colors: bool, header: usize, cursor: usize) c_int {
    var reader = Reader{ .bytes = frame };
    const kind = reader.byte() orelse return -1;
    var is_table = false;
    var header_count: u32 = 0;
    if (kind == 2) {
        is_table = true;
        _ = reader.word(u64) orelse return -1; // the initial selected row
        header_count = reader.word(u32) orelse return -1;
    } else if (kind != 1) return -1;
    const line_count = reader.word(u32) orelse return -1;
    if (header_count > line_count) return -1;
    // The UI thread owns the cursor: the resting row renders reverse. With
    // no rows there is nothing to rest on.
    var highlight: usize = 0;
    if (is_table) {
        const rows = line_count - header_count;
        if (rows != 0 and cursor < rows) highlight = header + cursor;
    }
    var row: c_int = 0;
    var line: u32 = 0;
    while (line < line_count and row < lines - 1) : (line += 1) {
        const span_count = reader.word(u32) orelse return row;
        var cells: c_int = 0;
        var span: u32 = 0;
        while (span < span_count) : (span += 1) {
            const piece = readSpan(&reader) orelse return row;
            writeSpan(row, &cells, piece, colors, is_table and @as(usize, line) == highlight);
        }
        row += 1;
    }
    return row;
}

/// Renders one plain text frame; the preserved path, control bytes mapped
/// to spaces first. Returns the row after the last painted line.
fn drawPlain(frame: []u8, lines: c_int) c_int {
    for (frame) |*byte| {
        if ((byte.* < 32 and byte.* != '\n') or byte.* == 127)
            byte.* = ' ';
    }
    var row: c_int = 0;
    var rows = std.mem.splitScalar(u8, frame, '\n');
    while (rows.next()) |line| {
        if (row >= lines - 1) break;
        writeRow(row, line);
        row += 1;
    }
    return row;
}

/// Maps a curses key code to its posted name; null when the code posts
/// nothing (preserved). Every name fits the 8-byte key slot.
fn keyName(code: c_int, buffer: *[KeyBytes]u8) ?[]const u8 {
    const name: []const u8 = switch (code) {
        nc.KEY_UP => "up",
        nc.KEY_DOWN => "down",
        nc.KEY_LEFT => "left",
        nc.KEY_RIGHT => "right",
        nc.KEY_HOME => "home",
        nc.KEY_END => "end",
        nc.KEY_PPAGE => "pageup",
        nc.KEY_NPAGE => "pagedown",
        nc.KEY_IC => "insert",
        nc.KEY_DC => "delete",
        nc.KEY_ENTER => "\n",
        else => {
            const number = code - nc.KEY_F0;
            if (number < 1 or number > 63) return null;
            return std.fmt.bufPrint(buffer, "f{d}", .{number}) catch null;
        },
    };
    if (name.len > KeyBytes) return null;
    @memcpy(buffer[0..name.len], name);
    return buffer[0..name.len];
}

pub fn run(data: *anyopaque, callback: *const fn (*anyopaque, ?*Session) void) !void {
    if (isatty(0) == 0 or isatty(1) == 0) return error.NotATerminal;
    // The locale must be in place before curses starts and before the data
    // thread inherits the process. An unavailable locale is not fatal: curses
    // still starts, but multi-byte text degrades to `?`.
    _ = nc.setlocale(nc.LC_ALL, "");
    interrupted.store(false, .monotonic);
    const action: posix.Sigaction = .{
        .handler = .{ .handler = onInterrupt },
        .mask = posix.sigemptyset(),
        .flags = 0,
    };
    var old_action: posix.Sigaction = undefined;
    posix.sigaction(.INT, &action, &old_action);
    defer posix.sigaction(.INT, &old_action, null);

    // `newterm` fails cleanly for a terminal whose TERM has no terminfo
    // entry, where `initscr` would abort inside curses.
    const screen = nc.newterm(null, nc.stdout, nc.stdin) orelse return error.NotATerminal;

    var session: Session = .{ .data = data, .callback = callback };
    var thread: ?std.Thread = null;
    // Joining is registered first so it runs after the terminal has been
    // restored: a long native call must not keep the user in raw mode.
    defer if (thread) |task| task.join();
    // Registered before the `endwin` defer so it runs after the terminal has
    // been restored, releasing the screen `newterm` allocated.
    defer nc.delscreen(screen);
    // Everything from here to `endwin` is main-thread-only curses state.
    defer _ = nc.endwin();
    _ = nc.raw();
    _ = nc.noecho();
    _ = nc.keypad(nc.stdscr, true);
    nc.timeout(25);
    _ = nc.curs_set(0);
    // Colors start once; pairs resolve lazily as styled frames need them.
    var colors = false;
    if (nc.has_colors()) {
        _ = nc.start_color();
        _ = nc.use_default_colors();
        colors = true;
    }
    // curses restores its own screen, but the session keeps the private
    // alternate screen the tests and scripts already rely on.
    writeAll(1, "\x1b[?1049h\x1b[?25l") catch {};
    defer writeAll(1, "\x1b[?25h\x1b[?1049l") catch {};

    _ = session.resize();
    thread = try std.Thread.spawn(.{}, Session.evaluate, .{&session});
    // Stop the data thread before the screen is torn down.
    defer session.stop();
    var generation: usize = std.math.maxInt(usize);
    var busy = false;

    while (!session.cancelled() and !interrupted.load(.monotonic)) {
        if (session.resize()) {
            _ = nc.resizeterm(@intCast(session.rows.load(.monotonic)), @intCast(session.columns.load(.monotonic)));
            generation = std.math.maxInt(usize);
        }
        session.draw(&generation, &busy, colors);
        if (session.done.load(.acquire)) break;
        var character: u32 = 0;
        const status = nc.get_wch(&character);
        if (status == nc.ERR) {
            // curses reports both a timeout and a hangup as ERR. Polling the
            // tty tells them apart so a dead pty cannot spin the UI loop.
            var fds = [_]posix.pollfd{.{ .fd = 0, .events = posix.POLL.IN, .revents = 0 }};
            if (posix.poll(&fds, 0) catch 0 > 0 and fds[0].revents & (posix.POLL.HUP | posix.POLL.ERR | posix.POLL.NVAL) != 0) break;
            continue;
        }
        if (status == nc.KEY_CODE_YES) {
            var name: [KeyBytes]u8 = undefined;
            const code: c_int = @intCast(character);
            // Resizes force one prompt redraw so the new geometry is painted;
            // backspace is delivered as a regular editing key either way the
            // terminal spells it.
            if (code == nc.KEY_RESIZE) {
                generation = std.math.maxInt(usize);
            } else if (code == nc.KEY_BACKSPACE) {
                session.post("\x08");
            } else if (session.tableKey(code)) |event| {
                // While a table is active its navigation keys drive the UI
                // thread's cursor instead of being posted; Enter activates.
                if (event == .select) generation = std.math.maxInt(usize);
                session.postEvent(event);
            } else if (keyName(code, &name)) |posted| {
                session.post(posted);
            }
            continue;
        }
        const codepoint = std.math.cast(u21, character) orelse continue;
        if (codepoint == 'q' or codepoint == 3 or codepoint == 4) {
            session.stop();
            break;
        }
        // Enter on an active table activates the cursor row instead of
        // arriving as a character.
        if (session.tableEnter()) |event| {
            session.postEvent(event);
            continue;
        }
        var encoded: [4]u8 = undefined;
        const written = std.unicode.utf8Encode(codepoint, &encoded) catch continue;
        session.post(encoded[0..written]);
    }
    if (interrupted.load(.monotonic)) return error.Interrupted;
}
