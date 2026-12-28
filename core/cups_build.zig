//! `build-cup --shared` with no SOURCE: every cup of Grappa's home, compiled
//! into its `lib/` by a `grappa build-cup --shared` each.
const std = @import("std");
const front = @import("frontend.zig");
const emitter = @import("emitter.zig");
const home = @import("home.zig");
const jobs = @import("shared_build.zig").jobs;
const Allocator = std.mem.Allocator;
const Io = std.Io;

extern "c" fn access(path: [*:0]const u8, mode: c_int) c_int;

const Cup = struct {
    name: []const u8,
    /// Its source, relative to the home.
    source: []const u8,
    zig: bool,
    /// The cups of the home that it loads.
    deps: []const usize = &.{},
    state: enum { pending, running, done, failed } = .pending,
    child: std.process.Child = undefined,
    /// `lib/NAME.cup` as it was before the child started.
    before: ?Stamp = null,

    /// The order builds start in: Zig cups first, then by name.
    fn startsFirst(_: void, a: Cup, b: Cup) bool {
        if (a.zig != b.zig) return a.zig;
        return std.mem.lessThan(u8, a.name, b.name);
    }
};

/// What changes when a build replaces a file.
const Stamp = struct { inode: Io.File.INode, mtime: i96 };

fn stamp(io: Io, path: []const u8) ?Stamp {
    const found = Io.Dir.cwd().statFile(io, path, .{}) catch return null;
    return .{ .inode = found.inode, .mtime = found.mtime.nanoseconds };
}

fn find(cups: []const Cup, name: []const u8) ?usize {
    for (cups, 0..) |cup, index| if (std.mem.eql(u8, cup.name, name)) return index;
    return null;
}

/// The names of the files of `folder` that end in `suffix`, without it,
/// sorted. A missing folder has none.
fn names(a: Allocator, io: Io, folder: []const u8, suffix: []const u8) ![]const []const u8 {
    var found: std.ArrayList([]const u8) = .empty;
    var dir = Io.Dir.cwd().openDir(io, folder, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => return found.items,
        else => |other| return other,
    };
    defer dir.close(io);
    var entries = dir.iterate();
    while (try entries.next(io)) |entry| {
        if (entry.kind != .file or !std.mem.endsWith(u8, entry.name, suffix) or entry.name.len == suffix.len) continue;
        try found.append(a, try a.dupe(u8, entry.name[0 .. entry.name.len - suffix.len]));
    }
    const lessThan = struct {
        fn lessThan(_: void, x: []const u8, y: []const u8) bool {
            return std.mem.lessThan(u8, x, y);
        }
    }.lessThan;
    std.mem.sort([]const u8, found.items, {}, lessThan);
    return found.items;
}

/// The home cups that the cup at `path` loads, as `loader` collects them in
/// `loaded` while the code is generated. A source that does not compile gives
/// what was found: its own build reports why.
fn loadsOf(a: Allocator, io: Io, loader: front.Loader, loaded: *std.ArrayList([]const u8), path: []const u8) ![]const []const u8 {
    loaded.clearRetainingCapacity();
    const text = Io.Dir.cwd().readFileAlloc(io, path, a, .limited(16 * 1024 * 1024)) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return &.{},
    };
    var diagnostic: front.Diagnostic = .{};
    var shared: emitter.Shared = .{};
    if (front.parse(a, text, &diagnostic)) |tree| {
        _ = emitter.generateShared(a, tree, path, &diagnostic, loader, &.{}, true, &shared) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {},
        };
    } else |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {},
    }
    return a.dupe([]const u8, loaded.items);
}

/// A cup on a cycle of loads, found from one that waits while nothing runs.
fn onCycle(a: Allocator, cups: []const Cup) !usize {
    const seen = try a.alloc(bool, cups.len);
    @memset(seen, false);
    var at: usize = 0;
    while (cups[at].state != .pending) at += 1;
    while (!seen[at]) {
        seen[at] = true;
        for (cups[at].deps) |dep| if (cups[dep].state == .pending) {
            at = dep;
            break;
        };
    }
    return at;
}

/// `loader` must add to `loaded`, and not follow, each home cup it is asked
/// for.
pub fn run(a: Allocator, io: Io, environment: *const std.process.Environ.Map, root: []const u8, loader: front.Loader, loaded: *std.ArrayList([]const u8)) !u8 {
    const lib = try std.fs.path.join(a, &.{ root, "lib" });
    // With "/.", only a folder passes.
    if (access((try std.fmt.allocPrintSentinel(a, "{s}/.", .{lib}, 0)).ptr, 2) != 0) {
        std.debug.print("grappa: {s} is not a writable folder\n", .{lib});
        return 1;
    }
    var list: std.ArrayList(Cup) = .empty;
    for (home.places) |place| {
        for (try names(a, io, try std.fs.path.join(a, &.{ root, place.folder }), place.suffix)) |name| {
            const source = try std.fmt.allocPrint(a, "{s}/{s}{s}", .{ place.folder, name, place.suffix });
            if (find(list.items, name)) |other| {
                std.debug.print("grappa: two cups are named {s}: {s}/{s} and {s}/{s}; rename one of them\n", .{ name, root, list.items[other].source, root, source });
                return 1;
            }
            try list.append(a, .{ .name = name, .source = source, .zig = std.mem.eql(u8, place.suffix, ".zig") });
        }
    }
    const cups = list.items;
    std.mem.sort(Cup, cups, {}, Cup.startsFirst);
    for (try names(a, io, lib, ".cup")) |name| {
        if (find(cups, name) == null) std.debug.print("grappa: lib/{s}.cup has no source; left in place\n", .{name});
    }
    for (cups) |*cup| {
        if (cup.zig) continue;
        var deps: std.ArrayList(usize) = .empty;
        for (try loadsOf(a, io, loader, loaded, try std.fs.path.join(a, &.{ root, cup.source }))) |name|
            if (find(cups, name)) |dep| try deps.append(a, dep);
        cup.deps = deps.items;
    }

    var child_environment = try environment.clone(a);
    try child_environment.put("GRAPPA_HOME", root);
    var running: usize = 0;
    var failed = false;
    while (true) {
        // What loads a failed cup fails too, however far up.
        var again = true;
        while (again) {
            again = false;
            for (cups) |*cup| {
                if (cup.state != .pending) continue;
                for (cup.deps) |dep| if (cups[dep].state == .failed) {
                    std.debug.print("grappa: skipped {s}: it loads {s}, which failed\n", .{ cup.source, cups[dep].name });
                    cup.state = .failed;
                    again = true;
                    break;
                };
            }
        }
        var next: ?usize = null;
        var waiting = false;
        for (cups, 0..) |cup, index| {
            if (cup.state != .pending) continue;
            waiting = true;
            for (cup.deps) |dep| {
                if (cups[dep].state != .done) break;
            } else {
                next = index;
                break;
            }
        }
        // Cups that wait for each other: the build of one names the cycle.
        if (next == null and waiting and running == 0) next = try onCycle(a, cups);
        if (next != null and running < jobs) {
            const cup = &cups[next.?];
            const out = try std.fmt.allocPrint(a, "{s}/{s}.cup", .{ lib, cup.name });
            cup.before = stamp(io, out);
            cup.child = try std.process.spawn(io, .{
                .argv = &.{ "/proc/self/exe", "build-cup", "--shared", try std.fs.path.join(a, &.{ root, cup.source }), "-o", out },
                .environ_map = &child_environment,
                // What a cup loads must not depend on where `make` was run.
                .cwd = .{ .path = root },
            });
            cup.state = .running;
            running += 1;
            continue;
        }
        if (running == 0) break;
        var status: c_int = 0;
        const pid = std.c.waitpid(-1, &status, 0);
        if (pid < 0) {
            if (std.c.errno(pid) == .INTR) continue;
            return error.Wait;
        }
        for (cups) |*cup| {
            if (cup.state != .running or cup.child.id.? != pid) continue;
            running -= 1;
            if (status != 0) {
                std.debug.print("grappa: could not compile {s}\n", .{cup.source});
                cup.state = .failed;
                failed = true;
                break;
            }
            cup.state = .done;
            const after = stamp(io, try std.fmt.allocPrint(a, "{s}/{s}.cup", .{ lib, cup.name }));
            if (!std.meta.eql(cup.before, after))
                std.debug.print("grappa: compiled {s} -> lib/{s}.cup\n", .{ cup.source, cup.name });
            break;
        }
    }
    return @intFromBool(failed);
}
