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
