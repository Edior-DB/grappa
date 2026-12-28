//! Grappa's home folder, under which `lib/` lives. Only `grappa` itself asks
//! for it: what it finds is not put in the environment of child programs.
const std = @import("std");
const Allocator = std.mem.Allocator;

/// The real path of `GRAPPA_HOME` when it is set and not empty, which must be
/// a folder (`error.NotAFolder`). Otherwise the folder of the running
/// executable, or its parent when that folder is named `bin`.
pub fn find(a: Allocator, io: std.Io, environment: *const std.process.Environ.Map) ![]const u8 {
    if (environment.get("GRAPPA_HOME")) |given| if (given.len != 0) {
        const cwd = std.Io.Dir.cwd();
        const real = cwd.realPathFileAlloc(io, given, a) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.NotAFolder,
        };
        const found = cwd.statFile(io, real, .{}) catch return error.NotAFolder;
        return if (found.kind == .directory) real else error.NotAFolder;
    };
    const dir = try std.process.executableDirPathAlloc(io, a);
    if (!std.mem.eql(u8, std.fs.path.basename(dir), "bin")) return dir;
    return std.fs.path.dirname(dir) orelse dir;
}

/// `find` for a mode that compiles or runs: a `GRAPPA_HOME` that is not a
/// folder is reported, and null returned.
pub fn require(a: Allocator, io: std.Io, environment: *const std.process.Environ.Map) !?[]const u8 {
    return find(a, io, environment) catch |err| switch (err) {
        error.NotAFolder => {
            std.debug.print("grappa: GRAPPA_HOME is not a folder: {s}\n", .{environment.get("GRAPPA_HOME").?});
            return null;
        },
        else => |other| return other,
    };
}

/// The folders of the home's cups, and the sources each holds.
pub const places = .{ .{ "cups", ".pn" }, .{ "ext", ".zig" }, .{ "core/cups", ".zig" } };

/// The source of the cup `name` in the home folder `root`.
pub fn source(a: Allocator, io: std.Io, root: []const u8, name: []const u8) !?[]const u8 {
    inline for (places) |place| {
        const path = try std.fs.path.join(a, &.{ root, place[0], try std.mem.concat(a, u8, &.{ name, place[1] }) });
        if (std.Io.Dir.cwd().access(io, path, .{})) |_| return path else |_| {}
    }
    return null;
}
