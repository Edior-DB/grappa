//! Grappa's home folder, under which `lib/` lives, and the folders that hold
//! cups. Only `grappa` itself asks for the home: what it finds is not put in
//! the environment of child programs.
const std = @import("std");
const runtime = @import("runtime.zig");
const host_api = @import("host_api.zig");
const cup_library = runtime.cup_library;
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

/// A folder with cup sources and the folder with their libraries.
pub const Cups = struct {
    /// What the other two are under.
    root: []const u8,
    /// Where the sources are, the first that has a name winning.
    places: []const Place,
    /// The folder of the libraries, `NAME.cup`.
    lib: []const u8,
    /// What makes a library that is missing or old.
    advice: []const u8,

    pub const Place = struct { folder: []const u8, suffix: []const u8 };

    /// The source of the cup `name`.
    pub fn source(set: Cups, a: Allocator, io: std.Io, name: []const u8) !?[]const u8 {
        for (set.places) |place| {
            const path = try std.fs.path.join(a, &.{ set.root, place.folder, try std.mem.concat(a, u8, &.{ name, place.suffix }) });
            if (exists(io, path)) return path;
        }
        return null;
    }

    /// The library of the cup `name`, whether or not it is there.
    pub fn library(set: Cups, a: Allocator, name: []const u8) ![]const u8 {
        return std.fs.path.join(a, &.{ set.root, set.lib, try std.mem.concat(a, u8, &.{ name, ".cup" }) });
    }
};

/// The folders of the home's cups.
pub const places: []const Cups.Place = &.{
    .{ .folder = "cups", .suffix = ".pn" },
    .{ .folder = "ext", .suffix = ".zig" },
    .{ .folder = "core/cups", .suffix = ".zig" },
};

/// The cups of the home folder `root`.
pub fn ofHome(a: Allocator, root: []const u8) !Cups {
    return .{ .root = root, .places = places, .lib = "lib", .advice = try std.fmt.allocPrint(a, "run make in {s}", .{root}) };
}

/// The user's data folder for Grappa: `grappa` in `XDG_DATA_HOME`, else
/// `.local/share/grappa` in `HOME`; null when neither names one.
pub fn data(a: Allocator, environment: *const std.process.Environ.Map) !?[]const u8 {
    if (environment.get("XDG_DATA_HOME")) |given|
        if (given.len != 0) return try std.fs.path.join(a, &.{ given, "grappa" });
    const user = environment.get("HOME") orelse return null;
    return try std.fs.path.join(a, &.{ user, ".local/share/grappa" });
}

/// The cups of `folder` when it is one of installed cups: a `cups` with a
/// `cups.lock` beside it, or the `cups` of the user's data folder. The home's
/// `cups/` is never one: ask for that first.
pub fn installed(a: Allocator, io: std.Io, folder: []const u8, user_data: ?[]const u8) !?Cups {
    if (!std.mem.eql(u8, std.fs.path.basename(folder), "cups")) return null;
    const above = std.fs.path.dirname(folder) orelse return null;
    const users = if (user_data) |given| std.mem.eql(u8, above, given) else false;
    if (!users and !exists(io, try std.fs.path.join(a, &.{ above, "cups.lock" }))) return null;
    return .{
        .root = folder,
        .places = &.{ .{ .folder = "", .suffix = ".pn" }, .{ .folder = "", .suffix = ".zig" } },
        .lib = "",
        .advice = if (users) "run grappa install --user" else "run grappa install",
    };
}

pub fn exists(io: std.Io, path: []const u8) bool {
    std.Io.Dir.cwd().access(io, path, .{}) catch return false;
    return true;
}

/// A compiled cup beside its source, as `load` judges it: `unsound` is not a
/// whole library of this Grappa, `old` was built from other sources.
pub const Built = enum { missing, unsound, old, current };

/// The state of the library at `path`, whose root source is `root_source`.
pub fn built(a: Allocator, io: std.Io, path: []const u8, root_source: []const u8) !Built {
    const bytes = try bytesOf(a, io, path) orelse return .missing;
    const info = try cup_library.parse(a, bytes) orelse return .unsound;
    if (!info.intact or info.kind != .compiled or info.abi != @as(u32, @bitCast(runtime.abi_token)) or info.layout != host_api.layout)
        return .unsound;
    const cwd = std.Io.Dir.cwd();
    const folder = std.fs.path.dirname(root_source).?;
    const base: []const u8 = cwd.realPathFileAlloc(io, folder, a) catch folder;
    for (info.inputs) |input| {
        const made_from = try std.fs.path.resolve(a, &.{ base, input.path });
        const now = try bytesOf(a, io, made_from) orelse return .old;
        if (std.hash.Wyhash.hash(0, now) != input.hash) return .old;
    }
    return .current;
}

fn bytesOf(a: Allocator, io: std.Io, path: []const u8) !?[]const u8 {
    return std.Io.Dir.cwd().readFileAlloc(io, path, a, .limited(256 * 1024 * 1024)) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => null,
    };
}
