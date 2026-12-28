//! `grappa install`, `list`, `remove` and `update`: the installed cups of a
//! project or of the user, and `cups.lock`, which says where each came from.
//! Everything is prepared and compiled in `cups/.grappa-install` and then
//! moved into place, the lock last.
const std = @import("std");
const front = @import("frontend.zig");
const home = @import("home.zig");
const git = @import("install_git.zig");
const isCommit = git.isCommit;
const cup_library = @import("runtime.zig").cup_library;
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Environ = std.process.Environ.Map;
const Sha256 = std.crypto.hash.sha2.Sha256;

extern "c" fn isatty(fd: c_int) c_int;
extern "c" fn flock(fd: c_int, operation: c_int) c_int;

/// The collection that `install NAME` reads without `--address` and
/// `GRAPPA_CUPS`. TODO: set it when there is a public collection.
const default_address: ?[]const u8 = null;

/// The largest source that is installed.
const source_limit = 16 * 1024 * 1024;

const header = "# Installed cups: NAME FILE SHA256 COMMIT REF ADDRESS. Written by grappa install.\n";
const temporary = ".grappa-install";

pub const Command = enum { install, list, remove, update };

pub const Options = struct {
    command: Command,
    user: bool = false,
    yes: bool = false,
    address: ?[]const u8 = null,
    as: ?[]const u8 = null,
    words: []const []const u8 = &.{},
};

/// A line of `cups.lock`.
const Entry = struct {
    name: []const u8,
    /// The path in the collection.
    file: []const u8,
    sha: []const u8,
    commit: []const u8,
    ref: []const u8,
    address: []const u8,

    fn suffix(entry: Entry) []const u8 {
        return std.fs.path.extension(entry.file);
    }

    fn zig(entry: Entry) bool {
        return std.mem.eql(u8, entry.suffix(), ".zig");
    }

    fn before(_: void, x: Entry, y: Entry) bool {
        return std.mem.lessThan(u8, x.name, y.name);
    }
};

/// A collection of cups at one address and ref.
const Collection = struct {
    /// As `cups.lock` records it.
    address: []const u8,
    /// The folder it names, by which addresses are compared.
    where: []const u8,
    ref: []const u8 = "-",
    commit: []const u8 = "-",
    /// What was fetched, for a Git address.
    repository: ?*const git.Repository = null,
};

/// What an install, an update or a restore changes about one cup.
const Item = struct {
    entry: Entry,
    where: []const u8,
    /// The lock has this line already and the files are as it says.
    unchanged: bool = false,
    /// The bytes of the source, when it has to be written.
    write: ?[]const u8 = null,
    /// The bytes to compile, when the cup has to be.
    compile: ?[]const u8 = null,
    note: []const u8 = "",
};

/// A file to move into place, or with no `from` to remove.
const Move = struct {
    from: ?[]const u8,
    to: []const u8,
    backup: []const u8,
    saved: bool = false,
    moved: bool = false,
};

/// Set by an interrupt, a termination or a hang-up from `hold` on, so that the
/// run ends by its own way out and leaves nothing behind.
var interrupted = std.atomic.Value(bool).init(false);

fn interrupt(_: std.posix.SIG) callconv(.c) void {
    interrupted.store(true, .monotonic);
}

/// Without SA_RESTART, so that a wait for an answer or a lock ends. A child
/// program gets the default action back.
fn catchSignals() void {
    const action: std.posix.Sigaction = .{ .handler = .{ .handler = interrupt }, .mask = std.posix.sigemptyset(), .flags = 0 };
    for ([_]std.posix.SIG{ .INT, .TERM, .HUP }) |signal| std.posix.sigaction(signal, &action, null);
}

fn say(comptime format: []const u8, args: anytype) void {
    std.debug.print("grappa: " ++ format ++ "\n", args);
}

fn refuse(comptime format: []const u8, args: anytype) error{Refused} {
    say(format, args);
    return error.Refused;
}

fn validName(name: []const u8) bool {
    if (name.len == 0 or (!std.ascii.isAlphabetic(name[0]) and name[0] != '_')) return false;
    for (name) |byte| if (!std.ascii.isAlphanumeric(byte) and byte != '_' and byte != '-') return false;
    return true;
}

fn isHex(word: []const u8) bool {
    for (word) |byte| switch (byte) {
        '0'...'9', 'a'...'f' => {},
        else => return false,
    };
    return word.len != 0;
}

fn isGit(address: []const u8) bool {
    return std.mem.indexOf(u8, address, "://") != null or git.isRemote(address) or std.mem.endsWith(u8, address, ".git");
}

/// Why `address` may not be used, if it may not. The text never holds the
/// address: it may have a password.
fn badAddress(address: []const u8) ?[]const u8 {
    if (address.len == 0) return "an address is empty";
    for (address) |byte| if (byte < 0x20 or byte == 0x7f) return "an address has a control character";
    if (address[0] == '-') return "an address may not begin with '-'";
    if (!isGit(address)) return null;
    var authority = address;
    if (std.mem.indexOf(u8, address, "://")) |at| authority = address[at + 3 ..];
    authority = authority[0 .. std.mem.indexOfScalar(u8, authority, '/') orelse authority.len];
    const user = std.mem.lastIndexOfScalar(u8, authority, '@') orelse return null;
    if (std.mem.indexOfScalar(u8, authority[0..user], ':') == null) return null;
    return "an address has a password in it, and cups.lock is committed; leave the password to Git";
}

const Split = struct { rest: []const u8, ref: ?[]const u8 };

/// The `@REF` at the end: an `@` after the last `/` or `:`.
fn splitRef(word: []const u8) Split {
    const at = std.mem.lastIndexOfScalar(u8, word, '@') orelse return .{ .rest = word, .ref = null };
    if (std.mem.indexOfAny(u8, word[at..], "/:") != null) return .{ .rest = word, .ref = null };
    return .{ .rest = word[0..at], .ref = word[at + 1 ..] };
}

/// What a WHAT of the command line asks for.
const What = struct {
    /// Null when the collection is the one of `--address`.
    address: ?[]const u8 = null,
    ref: ?[]const u8 = null,
    /// Null for the only cup of the collection.
    name: ?[]const u8 = null,
    file: ?[]const u8 = null,
};

fn parseWhat(word: []const u8) What {
    if (std.mem.lastIndexOfScalar(u8, word, '#')) |at| if (validName(word[at + 1 ..])) {
        const split = splitRef(word[0..at]);
        return .{ .address = split.rest, .ref = split.ref, .name = word[at + 1 ..] };
    };
    const split = splitRef(word);
    if (!isGit(split.rest)) {
        const extension = std.fs.path.extension(split.rest);
        if (std.mem.eql(u8, extension, ".pn") or std.mem.eql(u8, extension, ".zig"))
            return .{ .address = std.fs.path.dirname(split.rest) orelse ".", .ref = split.ref, .file = std.fs.path.basename(split.rest) };
        if (validName(split.rest)) return .{ .ref = split.ref, .name = split.rest };
    }
    return .{ .address = split.rest, .ref = split.ref };
}

fn hexDigest(a: Allocator, data: []const u8) ![]const u8 {
    var digest: [Sha256.digest_length]u8 = undefined;
    Sha256.hash(data, &digest, .{});
    return a.dupe(u8, &std.fmt.bytesToHex(digest, .lower));
}

const Session = struct {
    a: Allocator,
    io: Io,
    environment: *const Environ,
    options: Options,
    home: []const u8,
    /// The folder of `cups.lock`.
    root: []const u8 = "",
    cups: []const u8 = "",
    lock_path: []const u8 = "",
    /// `cups/.grappa-install`.
    work: []const u8 = "",
    /// Whether there was a `cups.lock`.
    had_lock: bool = false,
    entries: std.ArrayList(Entry) = .empty,
    items: std.ArrayList(Item) = .empty,
    /// The flock on `cups/`.
    held: c_int = -1,
    /// The folders this run made, to remove if it installs nothing.
    made: std.ArrayList([]const u8) = .empty,
    keep: bool = false,
    git: git.Git,

    fn join(s: *Session, parts: []const []const u8) ![]const u8 {
        return std.fs.path.join(s.a, parts);
    }

    fn print(s: *Session, comptime format: []const u8, args: anytype) ![]const u8 {
        return std.fmt.allocPrint(s.a, format, args);
    }

    /// The kind of what is at `path`, itself and not what it links to.
    fn kindOf(s: *Session, path: []const u8) !?Io.File.Kind {
        const found = Io.Dir.cwd().statFile(s.io, path, .{ .follow_symlinks = false }) catch |err| switch (err) {
            error.FileNotFound, error.NotDir => return null,
            else => return refuse("{s}: {s}", .{ path, @errorName(err) }),
        };
        return found.kind;
    }

    fn contents(s: *Session, path: []const u8, limit: usize) !?[]const u8 {
        return Io.Dir.cwd().readFileAlloc(s.io, path, s.a, .limited(limit)) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.FileNotFound => null,
            else => return refuse("{s}: {s}", .{ path, @errorName(err) }),
        };
    }

    fn real(s: *Session, path: []const u8) []const u8 {
        return Io.Dir.cwd().realPathFileAlloc(s.io, path, s.a) catch path;
    }

    // Where.

    fn locate(s: *Session) !void {
        const current = try std.process.currentPathAlloc(s.io, s.a);
        if (s.options.user) {
            const data = try home.data(s.a, s.environment) orelse
                return refuse("--user: neither XDG_DATA_HOME nor HOME says where the user's cups are", .{});
            s.root = s.real(try std.fs.path.resolve(s.a, &.{ current, data }));
        } else {
            var dir: ?[]const u8 = current;
            s.root = while (dir) |folder| : (dir = std.fs.path.dirname(folder)) {
                if (home.exists(s.io, try s.join(&.{ folder, "cups.lock" }))) break folder;
            } else current;
        }
        s.cups = try s.join(&.{ s.root, "cups" });
        const own = s.real(s.home);
        if (std.mem.eql(u8, s.root, own) or std.mem.eql(u8, s.real(s.cups), try s.join(&.{ own, "cups" })))
            return refuse("{s} is Grappa's own folder; use --user, or another folder", .{s.root});
        s.lock_path = try s.join(&.{ s.root, "cups.lock" });
        s.work = try s.join(&.{ s.cups, temporary });
    }

    /// Make `cups/` if need be, and keep other runs out of it.
    fn hold(s: *Session) !void {
        const cwd = Io.Dir.cwd();
        catchSignals();
        while (true) {
            var missing: std.ArrayList([]const u8) = .empty;
            var dir = s.cups;
            while (!home.exists(s.io, dir)) {
                try missing.append(s.a, dir);
                dir = std.fs.path.dirname(dir) orelse break;
            }
            cwd.createDirPath(s.io, s.cups) catch |err| return refuse("{s}: {s}", .{ s.cups, @errorName(err) });
            const fd = std.c.open((try s.a.dupeSentinel(u8, s.cups, 0)).ptr, .{ .CLOEXEC = true, .DIRECTORY = true });
            if (fd < 0) return refuse("{s} is not a folder that can be opened", .{s.cups});
            if (flock(fd, 2 | 4) != 0) {
                say("waiting for another grappa in {s}", .{s.cups});
                if (flock(fd, 2) != 0) {
                    _ = std.c.close(fd);
                    return refuse("could not lock {s}", .{s.cups});
                }
            }
            // The run waited for may have removed the folder it had made.
            const held = (Io.Dir{ .handle = fd }).stat(s.io);
            const there = cwd.statFile(s.io, s.cups, .{});
            const same = if (held) |x| if (there) |y| x.inode == y.inode else |_| false else |_| false;
            if (same) {
                s.held = fd;
                s.made = missing;
                break;
            }
            _ = std.c.close(fd);
        }
        // Left by a run that was interrupted.
        try cwd.deleteTree(s.io, s.work);
    }

    fn release(s: *Session) void {
        if (s.held < 0) return;
        const cwd = Io.Dir.cwd();
        cwd.deleteTree(s.io, s.work) catch {};
        // The deepest first; only an empty folder goes.
        if (!s.keep) for (s.made.items) |folder| cwd.deleteDir(s.io, folder) catch {};
        _ = std.c.close(s.held);
    }

    // cups.lock.

    fn readLock(s: *Session) !void {
        const text = try s.contents(s.lock_path, source_limit) orelse return;
        s.had_lock = true;
        var lines = std.mem.splitScalar(u8, text, '\n');
        var number: usize = 0;
        while (lines.next()) |line| {
            number += 1;
            if (line.len == 0 and lines.peek() == null) break;
            if (line.len != 0 and line[0] == '#') continue;
            var fields: [6][]const u8 = undefined;
            var rest = line;
            for (fields[0..5]) |*field| {
                const space = std.mem.indexOfScalar(u8, rest, ' ') orelse return s.badLine(number, "expected NAME FILE SHA256 COMMIT REF ADDRESS");
                field.* = rest[0..space];
                rest = rest[space + 1 ..];
            }
            fields[5] = rest;
            const entry: Entry = .{ .name = fields[0], .file = fields[1], .sha = fields[2], .commit = fields[3], .ref = fields[4], .address = fields[5] };
            if (!validName(entry.name)) return s.badLine(number, "not a cup name");
            if (s.find(entry.name) != null) return s.badLine(number, "the name is listed twice");
            if (!validFile(entry.file)) return s.badLine(number, "not a .pn or .zig path inside a collection");
            if (entry.sha.len != 64 or !isHex(entry.sha)) return s.badLine(number, "not a SHA256");
            if (!std.mem.eql(u8, entry.commit, "-") and !isCommit(entry.commit)) return s.badLine(number, "not a commit id");
            for (entry.ref) |byte| if (byte < 0x20 or byte == 0x7f) return s.badLine(number, "not a ref");
            if (entry.ref.len == 0 or (entry.ref[0] == '-' and entry.ref.len != 1)) return s.badLine(number, "not a ref");
            if (badAddress(entry.address)) |why| return s.badLine(number, why);
            try s.entries.append(s.a, entry);
        }
    }

    fn badLine(s: *Session, number: usize, why: []const u8) error{Refused} {
        return refuse("{s}:{d}: {s}", .{ s.lock_path, number, why });
    }

    fn validFile(file: []const u8) bool {
        const extension = std.fs.path.extension(file);
        if (!std.mem.eql(u8, extension, ".pn") and !std.mem.eql(u8, extension, ".zig")) return false;
        for (file) |byte| if (byte < 0x20 or byte == 0x7f) return false;
        var parts = std.mem.splitScalar(u8, file, '/');
        while (parts.next()) |part| {
            if (part.len == 0 or std.mem.eql(u8, part, ".") or std.mem.eql(u8, part, "..")) return false;
        }
        return true;
    }

    /// The text of the lock with `entries`.
    fn lockText(s: *Session, entries: []Entry) ![]const u8 {
        std.mem.sort(Entry, entries, {}, Entry.before);
        var text: std.ArrayList(u8) = .empty;
        try text.appendSlice(s.a, header);
        for (entries) |e|
            try text.appendSlice(s.a, try s.print("{s} {s} {s} {s} {s} {s}\n", .{ e.name, e.file, e.sha, e.commit, e.ref, e.address }));
        return text.items;
    }

    fn find(s: *Session, name: []const u8) ?Entry {
        for (s.entries.items) |entry| if (std.mem.eql(u8, entry.name, name)) return entry;
        return null;
    }

    /// The folder a recorded address names.
    fn whereOf(s: *Session, address: []const u8) ![]const u8 {
        if (git.isUrl(address)) return address;
        return s.real(try std.fs.path.resolve(s.a, &.{ s.root, address }));
    }

    // Collections.

    /// The collection at an address as given on the command line.
    fn open(s: *Session, given: []const u8, ref: ?[]const u8) !Collection {
        if (badAddress(given)) |why| return refuse("{s}", .{why});
        const fetched = isGit(given);
        if (!fetched and ref != null) return refuse("{s} is a local folder, whose files are taken as they are: @{s} is for Git addresses", .{ given, ref.? });
        var address = given;
        var where = given;
        if (!git.isUrl(given)) {
            const current = try std.process.currentPathAlloc(s.io, s.a);
            const full = try std.fs.path.resolve(s.a, &.{ current, given });
            where = s.real(full);
            if (try s.kindOf(where) != .directory) return refuse("{s} is not a folder", .{given});
            // A Git address is recorded by the name that says it is one.
            address = if (fetched) full else where;
            if (!std.fs.path.isAbsolute(given)) {
                address = try std.fs.path.relativePosix(s.a, "/", s.root, address);
                if (address.len == 0) address = ".";
                // It must read as a local folder, not as an option or a host.
                if (address[0] == '-' or git.isRemote(address)) address = try s.print("./{s}", .{address});
            }
            if (badAddress(address)) |why| return refuse("{s}", .{why});
        }
        if (!fetched) return .{ .address = address, .where = where };
        const repository = try s.fetchGit(where, ref, null);
        return .{ .address = address, .where = where, .ref = ref orelse "-", .commit = repository.commit, .repository = repository };
    }

    /// The collection a lock line names: at its commit, or with `newest` as its
    /// ref is now.
    fn reopen(s: *Session, entry: Entry, newest: bool) !Collection {
        var from: Collection = .{ .address = entry.address, .where = try s.whereOf(entry.address), .ref = entry.ref };
        if (!isGit(entry.address)) return from;
        const ref: ?[]const u8 = if (std.mem.eql(u8, entry.ref, "-")) null else entry.ref;
        if (!newest and !isCommit(entry.commit)) return refuse("cups.lock has no commit for {s}", .{entry.name});
        const repository = try s.fetchGit(from.where, ref, if (newest) null else entry.commit);
        from.commit = repository.commit;
        from.repository = repository;
        return from;
    }

    fn fetchGit(s: *Session, where: []const u8, ref: ?[]const u8, commit: ?[]const u8) !*const git.Repository {
        return s.git.open(where, ref, commit, s.work, s.options.yes) catch |err| {
            if (interrupted.load(.monotonic)) return refuse("interrupted; nothing was changed", .{});
            return err;
        };
    }

    /// The source at `file` of a collection, null when there is none.
    fn fetch(s: *Session, from: Collection, file: []const u8) !?[]const u8 {
        if (from.repository) |repository| return s.fetchBlob(from, repository, file);
        var path = from.where;
        var parts = std.mem.splitScalar(u8, file, '/');
        var kind: Io.File.Kind = .directory;
        while (parts.next()) |part| {
            if (kind != .directory) return null;
            path = try s.join(&.{ path, part });
            kind = try s.kindOf(path) orelse return null;
            if (kind == .sym_link) return refuse("{s} is a symbolic link; a collection may not have any", .{path});
        }
        if (kind != .file) return refuse("{s} is not a file", .{path});
        return Io.Dir.cwd().readFileAlloc(s.io, path, s.a, .limited(source_limit + 1)) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.StreamTooLong => return refuse("{s} is larger than 16 MB", .{path}),
            else => return refuse("{s}: {s}", .{ path, @errorName(err) }),
        };
    }

    fn fetchBlob(s: *Session, from: Collection, repository: *const git.Repository, file: []const u8) !?[]const u8 {
        var at: usize = 0;
        while (true) {
            const end = std.mem.indexOfScalarPos(u8, file, at, '/') orelse file.len;
            const path = file[0..end];
            const node = repository.tree.get(path) orelse return null;
            if (std.mem.eql(u8, node.mode, "120000")) return refuse("{s} of {s} is a symbolic link; a collection may not have any", .{ path, from.address });
            if (std.mem.eql(u8, node.kind, "commit")) return refuse("{s} of {s} is a submodule, which is not fetched", .{ path, from.address });
            if (end == file.len) {
                if (!std.mem.eql(u8, node.kind, "blob")) return refuse("{s} of {s} is not a file", .{ path, from.address });
                if (node.size > source_limit) return refuse("{s} of {s} is larger than 16 MB", .{ path, from.address });
                return try s.git.blob(repository, node, source_limit);
            }
            if (!std.mem.eql(u8, node.kind, "tree")) return null;
            at = end + 1;
        }
    }

    /// The file that holds the cup `name`, null when the collection has none.
    fn lookUp(s: *Session, from: Collection, name: []const u8) !?[]const u8 {
        var found: ?[]const u8 = null;
        const files = [_][]const u8{
            try s.print("{s}/{s}.pn", .{ name, name }),
            try s.print("{s}/{s}.zig", .{ name, name }),
            try s.print("{s}.pn", .{name}),
            try s.print("{s}.zig", .{name}),
        };
        for (files) |file| {
            if (try s.fetch(from, file) == null) continue;
            if (found) |other| return refuse("{s} holds {s} twice: {s} and {s}", .{ from.address, name, other, file });
            found = file;
        }
        return found;
    }

    /// The names of the cups of a collection, sorted.
    fn namesIn(s: *Session, from: Collection) ![]const []const u8 {
        var names: std.ArrayList([]const u8) = .empty;
        if (from.repository) |repository| {
            for (repository.tree.keys(), repository.tree.values()) |path, node| {
                if (std.mem.indexOfScalar(u8, path, '/') != null or std.mem.eql(u8, node.kind, "commit")) continue;
                if (std.mem.eql(u8, node.kind, "tree")) {
                    const pn = try s.print("{s}/{s}.pn", .{ path, path });
                    const zig = try s.print("{s}/{s}.zig", .{ path, path });
                    if (validName(path) and (repository.tree.contains(pn) or repository.tree.contains(zig))) try addName(s.a, &names, path);
                } else {
                    const extension = std.fs.path.extension(path);
                    if (!std.mem.eql(u8, extension, ".pn") and !std.mem.eql(u8, extension, ".zig")) continue;
                    if (validName(std.fs.path.stem(path))) try addName(s.a, &names, std.fs.path.stem(path));
                }
            }
            return sorted(names.items);
        }
        var dir = Io.Dir.cwd().openDir(s.io, from.where, .{ .iterate = true }) catch |err|
            return refuse("{s}: {s}", .{ from.where, @errorName(err) });
        defer dir.close(s.io);
        var entries = dir.iterate();
        while (try entries.next(s.io)) |entry| {
            const extension = std.fs.path.extension(entry.name);
            const source = std.mem.eql(u8, extension, ".pn") or std.mem.eql(u8, extension, ".zig");
            const name = if (entry.kind == .directory) entry.name else if (source) std.fs.path.stem(entry.name) else continue;
            if (!validName(name)) continue;
            if (entry.kind == .directory) {
                const folder = try s.join(&.{ from.where, name });
                const pn = try s.join(&.{ folder, try s.print("{s}.pn", .{name}) });
                const zig = try s.join(&.{ folder, try s.print("{s}.zig", .{name}) });
                if (try s.kindOf(pn) == null and try s.kindOf(zig) == null) continue;
            }
            try addName(s.a, &names, try s.a.dupe(u8, name));
        }
        return sorted(names.items);
    }

    fn addName(a: Allocator, names: *std.ArrayList([]const u8), name: []const u8) !void {
        for (names.items) |other| if (std.mem.eql(u8, other, name)) return;
        try names.append(a, name);
    }

    fn sorted(names: [][]const u8) []const []const u8 {
        const lessThan = struct {
            fn lessThan(_: void, x: []const u8, y: []const u8) bool {
                return std.mem.lessThan(u8, x, y);
            }
        }.lessThan;
        std.mem.sort([]const u8, names, {}, lessThan);
        return names;
    }

    // Planning.

    fn sourcePath(s: *Session, entry: Entry) ![]const u8 {
        return s.join(&.{ s.cups, try s.print("{s}{s}", .{ entry.name, entry.suffix() }) });
    }

    fn cupPath(s: *Session, name: []const u8) ![]const u8 {
        return s.join(&.{ s.cups, try s.print("{s}.cup", .{name}) });
    }

    /// The installed source of a lock line, null when it is not there. One
    /// that was edited is refused: nothing may overwrite or remove it.
    fn installedSource(s: *Session, entry: Entry) !?[]const u8 {
        const path = try s.sourcePath(entry);
        const kind = try s.kindOf(path) orelse return null;
        if (kind == .file) if (try s.contents(path, source_limit + 1)) |data| {
            if (std.mem.eql(u8, try hexDigest(s.a, data), entry.sha)) return data;
        };
        return refuse("{s} was edited (it is not what cups.lock records); move your version elsewhere", .{path});
    }

    fn compiled(s: *Session, entry: Entry) !home.Built {
        return home.built(s.a, s.io, try s.cupPath(entry.name), try s.sourcePath(entry));
    }

    fn planned(s: *Session, name: []const u8) ?*Item {
        for (s.items.items) |*item| if (std.mem.eql(u8, item.entry.name, name)) return item;
        return null;
    }

    /// Plan to have the cup `name` from `file` of a collection, with what it
    /// loads.
    fn add(s: *Session, from: Collection, file: []const u8, name: []const u8) error{ Refused, OutOfMemory, Failed }!void {
        if (s.planned(name)) |other| {
            if (std.mem.eql(u8, other.where, from.where) and std.mem.eql(u8, other.entry.file, file)) return;
            return refuse("two cups would be named {s}: {s} of {s} and {s} of {s}", .{ name, other.entry.file, other.entry.address, file, from.address });
        }
        const old = s.find(name);
        if (old) |entry| if (!std.mem.eql(u8, try s.whereOf(entry.address), from.where) or !std.mem.eql(u8, entry.file, file))
            return refuse("{s} is installed from {s} ({s}), and this one is {s} of {s}; --as NAME installs it under another name", .{ name, entry.address, entry.file, file, from.address });
        const data = try s.fetch(from, file) orelse return refuse("there is no {s} in {s}", .{ file, from.address });
        var item: Item = .{
            .entry = .{ .name = name, .file = file, .sha = try hexDigest(s.a, data), .commit = from.commit, .ref = from.ref, .address = from.address },
            .where = from.where,
        };
        const path = try s.sourcePath(item.entry);
        var present: ?[]const u8 = null;
        if (old) |entry| {
            present = try s.installedSource(entry);
            item.note = "replaces the installed one";
        } else {
            item.note = "new";
            // No lock line covers these: only the same bytes may stay.
            for ([_][]const u8{ ".pn", ".zig", ".cup" }) |suffix| {
                const other = try s.join(&.{ s.cups, try s.print("{s}{s}", .{ name, suffix }) });
                const kind = try s.kindOf(other) orelse continue;
                if (kind == .file and std.mem.eql(u8, suffix, item.entry.suffix())) {
                    present = try s.contents(other, source_limit + 1);
                    if (present != null and std.mem.eql(u8, present.?, data)) {
                        item.note = "new; the file is there already";
                        continue;
                    }
                }
                return refuse("{s} is there and cups.lock does not list it; move it away", .{other});
            }
        }
        if (present == null or !std.mem.eql(u8, present.?, data)) item.write = data;
        if (item.entry.zig() and (item.write != null or try s.compiled(item.entry) != .current)) item.compile = data;
        if (old) |entry| {
            if (item.write == null and item.compile == null and std.mem.eql(u8, entry.ref, from.ref) and std.mem.eql(u8, entry.sha, item.entry.sha)) {
                item.entry = entry;
                item.unchanged = true;
            } else if (std.mem.eql(u8, entry.sha, item.entry.sha) and (item.write != null or item.compile != null)) {
                item.note = "is put back";
            }
        }
        try s.items.append(s.a, item);
        if (item.entry.zig()) return;
        for (try s.loadsOf(path, data)) |wanted| try s.addLoaded(from, name, wanted);
    }

    /// What `load wanted` in the cup `name` of `from` needs.
    fn addLoaded(s: *Session, from: Collection, name: []const u8, wanted: []const u8) !void {
        const exact = std.mem.endsWith(u8, wanted, ".pn");
        const stem = if (exact) wanted[0 .. wanted.len - ".pn".len] else wanted;
        if (!validName(stem)) return refuse("{s} loads \"{s}\", which an installed cup cannot: it names a path, a .cup or no cup", .{ name, wanted });
        const own = try home.ofHome(s.a, s.home);
        const at_home = if (exact)
            home.exists(s.io, try s.join(&.{ s.home, "cups", wanted }))
        else
            try own.source(s.a, s.io, stem) != null or home.exists(s.io, try own.library(s.a, stem));
        if (at_home) return;
        var file: ?[]const u8 = null;
        if (s.planned(stem)) |other| {
            if (std.mem.eql(u8, other.where, from.where)) file = other.entry.file;
        } else if (s.find(stem)) |entry| {
            if (std.mem.eql(u8, try s.whereOf(entry.address), from.where)) file = entry.file;
        }
        const installed = file != null;
        if (!installed) file = try s.lookUp(from, stem);
        const found = file orelse return refuse("{s} loads \"{s}\", which is neither part of Grappa nor in {s}", .{ name, wanted, from.address });
        if (exact and !std.mem.endsWith(u8, found, ".pn")) return refuse("{s} loads \"{s}\", but {s} holds {s}", .{ name, wanted, from.address, found });
        if (!installed) try s.add(from, found, stem);
    }

    /// The names that the source at `path` loads by a literal.
    fn loadsOf(s: *Session, path: []const u8, text: []const u8) ![]const []const u8 {
        var diagnostic: front.Diagnostic = .{};
        const tree = front.parse(s.a, text, &diagnostic) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return refuse("{s}:{d}:{d}: {s}", .{ std.fs.path.basename(path), diagnostic.loc.line, diagnostic.loc.column, diagnostic.message }),
        };
        var names: std.ArrayList([]const u8) = .empty;
        try visit(s.a, &names, tree);
        return names.items;
    }

    /// Walk every node of a tree.
    fn visit(a: Allocator, names: *std.ArrayList([]const u8), value: anytype) Allocator.Error!void {
        const T = @TypeOf(value);
        if (T == *front.Node) {
            switch (value.data) {
                .load_as => |item| if (item.path.data == .string) try names.append(a, item.path.data.string),
                .name => |msg| if (msg.receiver == null and !msg.path and !msg.query and std.mem.eql(u8, msg.name, "load")) {
                    if (msg.args) |args| if (args.len == 1 and args[0].data == .string) try names.append(a, args[0].data.string);
                },
                else => {},
            }
            return visit(a, names, value.data);
        }
        switch (@typeInfo(T)) {
            .optional => if (value) |inner| try visit(a, names, inner),
            .pointer => |pointer| if (pointer.size == .slice and pointer.child != u8) {
                for (value) |element| try visit(a, names, element);
            },
            .@"struct" => |info| inline for (info.field_names) |field| try visit(a, names, @field(value, field)),
            .@"union" => switch (value) {
                inline else => |payload| try visit(a, names, payload),
            },
            else => {},
        }
    }

    // Asking and doing.

    fn describe(item: Item) void {
        const e = item.entry;
        const commit = if (std.mem.eql(u8, e.commit, "-")) "none" else e.commit;
        say("  {s}: {s}", .{ e.name, item.note });
        say("    address {s}{s}{s}", .{ e.address, if (std.mem.eql(u8, e.ref, "-")) "" else " at ", if (std.mem.eql(u8, e.ref, "-")) "" else e.ref });
        say("    commit  {s}", .{commit});
        say("    file    {s}", .{e.file});
        if (e.zig()) say("    native code, {s}", .{if (item.compile != null) "which will be compiled" else "compiled already"});
    }

    /// What making `cups.lock` does to the cups that are in `cups/` already.
    fn warnLoose(s: *Session) !void {
        if (s.had_lock or s.options.user) return;
        var loose: std.ArrayList(u8) = .empty;
        var dir = Io.Dir.cwd().openDir(s.io, s.cups, .{ .iterate = true }) catch return;
        defer dir.close(s.io);
        var entries = dir.iterate();
        while (try entries.next(s.io)) |entry| {
            const extension = std.fs.path.extension(entry.name);
            if (!std.mem.eql(u8, extension, ".pn") and !std.mem.eql(u8, extension, ".zig") and !std.mem.eql(u8, extension, ".cup")) continue;
            if (s.planned(std.fs.path.stem(entry.name)) != null) continue;
            try loose.appendSlice(s.a, " ");
            try loose.appendSlice(s.a, entry.name);
        }
        if (loose.items.len != 0) say("with a new cups.lock, a bare load of what {s} holds already will run it as a cup:{s}", .{ s.cups, loose.items });
    }

    fn ask(s: *Session) !void {
        if (s.options.yes) return;
        if (isatty(0) == 0) return refuse("standard input is not a terminal: add --yes to go ahead without being asked", .{});
        std.debug.print("grappa: Install? [y/N] ", .{});
        var answer: [16]u8 = undefined;
        var length: usize = 0;
        while (true) {
            var byte: [1]u8 = undefined;
            if (std.c.read(0, &byte, 1) != 1) {
                std.debug.print("\n", .{});
                length = 0;
                break;
            }
            if (byte[0] == '\n') break;
            if (length < answer.len) {
                answer[length] = byte[0];
                length += 1;
            }
        }
        const word = std.mem.trim(u8, answer[0..length], " \t\r");
        if (!std.ascii.eqlIgnoreCase(word, "y") and !std.ascii.eqlIgnoreCase(word, "yes"))
            return refuse("nothing was changed", .{});
    }

    /// Compile `NAME.zig` of the work folder, as `build-cup --shared` does, and
    /// record the place the source will have.
    fn compile(s: *Session, entry: Entry) !void {
        const source = try s.join(&.{ s.work, try s.print("{s}.zig", .{entry.name}) });
        const out = try s.join(&.{ s.work, try s.print("{s}.cup", .{entry.name}) });
        var environment = try s.environment.clone(s.a);
        try environment.put("GRAPPA_HOME", s.home);
        say("compiling {s}", .{entry.name});
        var child = try std.process.spawn(s.io, .{
            .argv = &.{ "/proc/self/exe", "build-cup", "--shared", source, "-o", out },
            .environ_map = &environment,
            .cwd = .{ .path = s.work },
        });
        const ok = switch (try child.wait(s.io)) {
            .exited => |code| code == 0,
            else => false,
        };
        if (!ok) return refuse("could not compile {s}; nothing was changed", .{entry.name});
        const bytes = try s.contents(out, 256 * 1024 * 1024) orelse return refuse("could not compile {s}", .{entry.name});
        var info = try cup_library.parse(s.a, bytes) orelse return refuse("could not compile {s}", .{entry.name});
        // The image ends where the trailer it was written with begins.
        const image = bytes[0 .. bytes.len - (try cup_library.trailer(s.a, "", info)).len];
        info.source = try s.join(&.{ s.real(s.cups), try s.print("{s}.zig", .{entry.name}) });
        const sealed = try std.mem.concat(s.a, u8, &.{ image, try cup_library.trailer(s.a, image, info) });
        try Io.Dir.cwd().writeFile(s.io, .{ .sub_path = out, .data = sealed });
    }

    fn rename(s: *Session, from: []const u8, to: []const u8) !void {
        const cwd = Io.Dir.cwd();
        try cwd.rename(from, cwd, to, s.io);
    }

    fn move(s: *Session, moves: []Move, lock_from: ?[]const u8) !void {
        for (moves) |*m| {
            if (try s.kindOf(m.to)) |kind| {
                // Never a folder: what is moved aside is deleted.
                if (kind == .directory) return error.IsDir;
                try s.rename(m.to, m.backup);
                m.saved = true;
            }
            if (m.from) |from| {
                try s.rename(from, m.to);
                m.moved = true;
            }
        }
        if (lock_from) |from| try s.rename(from, s.lock_path);
    }

    /// Do what is planned: `entries`, when given, becomes the lock. A failure
    /// leaves the files and the lock as they were.
    fn apply(s: *Session, removed: []const Entry, entries: ?[]Entry) !void {
        const cwd = Io.Dir.cwd();
        try cwd.createDirPath(s.io, try s.join(&.{ s.work, "old" }));
        var moves: std.ArrayList(Move) = .empty;
        const Add = struct {
            fn move(session: *Session, all: *std.ArrayList(Move), from: ?[]const u8, to: []const u8) !void {
                const backup = try session.join(&.{ session.work, "old", std.fs.path.basename(to) });
                try all.append(session.a, .{ .from = from, .to = to, .backup = backup });
            }
        };
        for (s.items.items) |item| {
            if (item.write == null and item.compile == null) continue;
            const file = try s.print("{s}{s}", .{ item.entry.name, item.entry.suffix() });
            const prepared = try s.join(&.{ s.work, file });
            try cwd.writeFile(s.io, .{ .sub_path = prepared, .data = item.write orelse item.compile.? });
            if (item.write != null) try Add.move(s, &moves, prepared, try s.sourcePath(item.entry));
        }
        for (s.items.items) |item| {
            if (item.compile == null) continue;
            try s.compile(item.entry);
            try Add.move(s, &moves, try s.join(&.{ s.work, try s.print("{s}.cup", .{item.entry.name}) }), try s.cupPath(item.entry.name));
        }
        for (removed) |entry| {
            try Add.move(s, &moves, null, try s.sourcePath(entry));
            try Add.move(s, &moves, null, try s.cupPath(entry.name));
        }
        const made_cups = for (s.made.items) |folder| {
            if (std.mem.eql(u8, folder, s.cups)) break true;
        } else false;
        const ignore = try s.join(&.{ s.cups, ".gitignore" });
        if (made_cups and !s.options.user and s.options.command != .remove) {
            const prepared = try s.join(&.{ s.work, ".gitignore" });
            try cwd.writeFile(s.io, .{ .sub_path = prepared, .data = "*.cup\n" });
            try Add.move(s, &moves, prepared, ignore);
        }
        // Beside the lock, so that the rename over it is atomic.
        const lock_new = try s.join(&.{ s.root, ".cups.lock.tmp" });
        defer cwd.deleteFile(s.io, lock_new) catch {};
        if (entries) |new| cwd.writeFile(s.io, .{ .sub_path = lock_new, .data = try s.lockText(new) }) catch |err|
            return refuse("{s}: {s}; nothing was changed", .{ lock_new, @errorName(err) });
        if (interrupted.load(.monotonic)) return refuse("interrupted; nothing was changed", .{});
        // An interrupt waits until the files and the lock agree.
        var blocked = std.posix.sigemptyset();
        for ([_]std.posix.SIG{ .INT, .TERM, .HUP, .QUIT }) |signal| std.posix.sigaddset(&blocked, signal);
        var before: std.posix.sigset_t = undefined;
        std.posix.sigprocmask(std.posix.SIG.BLOCK, &blocked, &before);
        defer std.posix.sigprocmask(std.posix.SIG.SETMASK, &before, null);
        s.move(moves.items, if (entries != null) lock_new else null) catch |err| {
            var at = moves.items.len;
            while (at != 0) {
                at -= 1;
                const m = moves.items[at];
                if (m.moved) s.rename(m.to, m.from.?) catch say("could not move {s} back", .{m.to});
                if (m.saved) s.rename(m.backup, m.to) catch say("could not restore {s} from {s}", .{ m.to, m.backup });
            }
            return refuse("could not move the files into {s} ({s}); nothing was changed", .{ s.cups, @errorName(err) });
        };
        s.keep = s.options.command != .remove;
    }

    /// The lock's lines with those of the items.
    fn merged(s: *Session) ![]Entry {
        var lines: std.ArrayList(Entry) = .empty;
        for (s.entries.items) |entry| if (s.planned(entry.name) == null) try lines.append(s.a, entry);
        for (s.items.items) |item| try lines.append(s.a, item.entry);
        return lines.items;
    }

    /// Show what `add` planned, ask, and do it.
    fn finish(s: *Session, idle: []const u8) !void {
        var changes: usize = 0;
        for (s.items.items) |item| {
            if (!item.unchanged) changes += 1;
        }
        if (changes == 0) {
            if (idle.len != 0) say("{s}", .{idle});
            return;
        }
        say("into {s}:", .{s.cups});
        for (s.items.items) |item| if (!item.unchanged) describe(item);
        try s.warnLoose();
        try s.ask();
        try s.apply(&.{}, try s.merged());
        for (s.items.items) |item| if (!item.unchanged) say("installed {s}", .{item.entry.name});
    }

    // The commands.

    fn install(s: *Session) !void {
        if (s.options.words.len == 0) return s.restore();
        if (s.options.as) |name| if (!validName(name)) return refuse("--as: '{s}' is not a cup name", .{name});
        try s.locate();
        try s.readLock();
        var wanted: std.ArrayList(What) = .empty;
        var named = false;
        for (s.options.words) |word| {
            var what = parseWhat(word);
            if (what.ref) |ref| if (ref.len == 0) return refuse("{s}: nothing follows the @", .{word});
            if (what.address == null) {
                named = true;
                const name = what.name.?;
                if (s.options.address == null) {
                    const own = try home.ofHome(s.a, s.home);
                    if (s.find(name) == null and (try own.source(s.a, s.io, name) != null or home.exists(s.io, try own.library(s.a, name)))) {
                        say("{s} comes with Grappa and needs no install", .{name});
                        continue;
                    }
                }
                const variable = s.environment.get("GRAPPA_CUPS") orelse "";
                what.address = s.options.address orelse if (variable.len != 0) variable else default_address orelse
                    return refuse("{s}: where from? give --address ADDRESS or set GRAPPA_CUPS", .{name});
            }
            try wanted.append(s.a, what);
        }
        if (s.options.address != null and !named) return refuse("--address is for a cup given by its name", .{});
        if (wanted.items.len == 0) return;
        try s.hold();
        // Another run may have written it while this one waited.
        s.entries.clearRetainingCapacity();
        try s.readLock();
        for (wanted.items) |what| {
            const from = try s.open(what.address.?, what.ref);
            var file = what.file;
            var name = what.name;
            if (file) |given| {
                const stem = std.fs.path.stem(given);
                if (!validName(stem)) return refuse("{s}: '{s}' is not a cup name", .{ given, stem });
                name = stem;
            } else {
                if (name == null) {
                    const names = try s.namesIn(from);
                    if (names.len == 0) return refuse("{s} holds no cup", .{from.address});
                    if (names.len != 1) return refuse("{s} holds {d} cups; name one as ADDRESS#NAME: {s}", .{ from.address, names.len, try std.mem.join(s.a, " ", names) });
                    name = names[0];
                }
                file = try s.lookUp(from, name.?) orelse return refuse("there is no cup {s} in {s}", .{ name.?, from.address });
            }
            try s.add(from, file.?, s.options.as orelse name.?);
        }
        try s.finish("what you asked for is installed already, unchanged");
    }

    fn restore(s: *Session) !void {
        try s.locate();
        try s.readLock();
        if (!s.had_lock) return refuse("there is no cups.lock in {s} or above; name a cup to install", .{s.root});
        try s.hold();
        s.entries.clearRetainingCapacity();
        try s.readLock();
        for (s.entries.items) |entry| {
            var item: Item = .{ .entry = entry, .where = "", .note = "" };
            const present = try s.installedSource(entry);
            if (present == null) {
                const data = try s.fetch(try s.reopen(entry, false), entry.file) orelse
                    return refuse("{s}: there is no {s} in {s}", .{ entry.name, entry.file, entry.address });
                if (!std.mem.eql(u8, try hexDigest(s.a, data), entry.sha))
                    return refuse("{s}: {s} of {s} is not what cups.lock records (grappa update takes what is there now)", .{ entry.name, entry.file, entry.address });
                item.write = data;
                item.note = "is fetched";
            }
            if (entry.zig() and (item.write != null or try s.compiled(entry) != .current)) {
                item.compile = item.write orelse present.?;
                if (item.write == null) item.note = "is compiled again";
            }
            if (item.write != null or item.compile != null) try s.items.append(s.a, item);
        }
        if (s.items.items.len == 0) return say("everything in {s} is installed", .{s.lock_path});
        say("into {s}:", .{s.cups});
        for (s.items.items) |item| describe(item);
        try s.apply(&.{}, null);
        for (s.items.items) |item| say("installed {s}", .{item.entry.name});
    }

    fn update(s: *Session) !void {
        try s.locate();
        try s.readLock();
        for (s.options.words) |name| if (s.find(name) == null) return refuse("{s} is not installed in {s}", .{ name, s.cups });
        if (s.entries.items.len == 0) return say("there is nothing to update in {s}", .{s.cups});
        try s.hold();
        s.entries.clearRetainingCapacity();
        try s.readLock();
        for (s.entries.items) |entry| {
            if (s.options.words.len != 0) {
                for (s.options.words) |name| {
                    if (std.mem.eql(u8, name, entry.name)) break;
                } else continue;
            }
            if (isCommit(entry.ref)) {
                say("{s} is at a fixed commit and stays", .{entry.name});
                continue;
            }
            // Loaded by an updated cup already.
            if (s.planned(entry.name) != null) continue;
            _ = try s.installedSource(entry);
            try s.add(try s.reopen(entry, true), entry.file, entry.name);
        }
        try s.finish("everything is up to date");
    }

    fn remove(s: *Session) !void {
        try s.locate();
        try s.readLock();
        for (s.options.words) |name| if (s.find(name) == null) return refuse("{s} is not installed in {s}", .{ name, s.cups });
        try s.hold();
        s.entries.clearRetainingCapacity();
        try s.readLock();
        var removed: std.ArrayList(Entry) = .empty;
        var left: std.ArrayList(Entry) = .empty;
        for (s.entries.items) |entry| {
            for (s.options.words) |name| {
                if (std.mem.eql(u8, name, entry.name)) break;
            } else {
                try left.append(s.a, entry);
                continue;
            }
            _ = try s.installedSource(entry);
            try removed.append(s.a, entry);
        }
        for (left.items) |entry| {
            if (entry.zig()) continue;
            const path = try s.sourcePath(entry);
            const text = try s.contents(path, source_limit + 1) orelse continue;
            var diagnostic: front.Diagnostic = .{};
            // An edited source that does not parse says nothing.
            const tree = front.parse(s.a, text, &diagnostic) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => continue,
            };
            var loads: std.ArrayList([]const u8) = .empty;
            try visit(s.a, &loads, tree);
            for (loads.items) |wanted| {
                const stem = if (std.mem.endsWith(u8, wanted, ".pn")) wanted[0 .. wanted.len - 3] else wanted;
                for (removed.items) |gone| if (std.mem.eql(u8, gone.name, stem))
                    return refuse("{s} loads {s}; remove both, or neither", .{ entry.name, stem });
            }
        }
        try s.apply(removed.items, left.items);
        for (removed.items) |entry| say("removed {s}", .{entry.name});
    }

    fn list(s: *Session) !void {
        try s.locate();
        try s.readLock();
        std.mem.sort(Entry, s.entries.items, {}, Entry.before);
        for (s.entries.items) |entry| {
            const path = try s.sourcePath(entry);
            var state: []const u8 = "";
            if (try s.kindOf(path) == null) {
                state = "  missing";
            } else if (try s.kindOf(path) != .file or !std.mem.eql(u8, try hexDigest(s.a, (try s.contents(path, source_limit + 1)).?), entry.sha)) {
                state = "  edited";
            } else if (entry.zig()) switch (try s.compiled(entry)) {
                .missing => state = "  not compiled",
                .unsound, .old => state = "  old",
                .current => {},
            };
            const pinned = !std.mem.eql(u8, entry.ref, "-");
            const line = try s.print("{s}  {s}  {s}{s}{s}  {s}{s}\n", .{
                entry.name,                        entry.suffix()[1..],
                entry.address,                     if (pinned) "@" else "",
                if (pinned) entry.ref else "",     entry.commit[0..@min(entry.commit.len, 7)],
                state,
            });
            var written: usize = 0;
            while (written < line.len) {
                const count = std.c.write(1, line.ptr + written, line.len - written);
                if (count <= 0) return error.Failed;
                written += @intCast(count);
            }
        }
    }
};

pub fn run(a: Allocator, io: Io, environment: *const Environ, home_folder: []const u8, options: Options) !u8 {
    var s: Session = .{ .a = a, .io = io, .environment = environment, .options = options, .home = home_folder, .git = .{ .a = a, .io = io, .environment = environment } };
    defer s.release();
    const done = switch (options.command) {
        .install => s.install(),
        .list => s.list(),
        .remove => s.remove(),
        .update => s.update(),
    };
    done catch |err| switch (err) {
        error.Refused => return 1,
        else => |other| return other,
    };
    return 0;
}
