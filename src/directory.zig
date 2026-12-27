const std = @import("std");
const rt = @import("runtime.zig");
const linux = std.os.linux;

extern "c" fn dirfd(directory: *std.c.DIR) c_int;

pub const Entries = struct {
    path: rt.Value,
    handle: ?*std.c.DIR = null,

    pub fn next(entries: *Entries, ctx: *rt.Context) rt.Failure!?rt.Value {
        const path = rt.text(entries.path).?;
        const handle = entries.handle orelse opened: {
            const terminated = try ctx.a.dupeSentinel(u8, path, 0);
            defer ctx.a.free(terminated);
            const handle = std.c.opendir(terminated.ptr) orelse return ctx.fail("could not open directory");
            entries.handle = handle;
            break :opened handle;
        };
        while (true) {
            std.c._errno().* = 0;
            const entry = std.c.readdir(handle) orelse {
                if (std.c._errno().* != 0) return ctx.fail("could not read directory");
                return null;
            };
            const name = std.mem.span(@as([*:0]const u8, @ptrCast(&entry.name)));
            if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) continue;
            var info: linux.Statx = undefined;
            const valid = std.posix.errno(linux.statx(
                dirfd(handle),
                name.ptr,
                linux.AT.SYMLINK_NOFOLLOW,
                .{ .TYPE = true, .SIZE = true, .MTIME = true },
                &info,
            )) == .SUCCESS;
            const kind = if (valid and info.mask.TYPE) modeKind(info.mode) else entryKind(entry.type);
            return try rt.fileInfo(
                ctx,
                path,
                name,
                kind,
                if (valid and info.mask.SIZE and std.mem.eql(u8, kind orelse "", "file"))
                    std.math.cast(i64, info.size)
                else
                    null,
                if (valid and info.mask.MTIME) info.mtime.sec else null,
            );
        }
    }

    pub fn close(entries: *Entries) void {
        if (entries.handle) |handle| {
            _ = std.c.closedir(handle);
            entries.handle = null;
        }
    }
};

/// Handle-relative `Directory stat(name)` (shell-objects.md §5.3): opens the
/// directory transiently, stats the entry against that handle without
/// following the final symlink, closes the handle, and returns the same
/// `FileInfo` record shape enumeration emits. Nothing is retained.
pub fn statEntry(ctx: *rt.Context, directory_path: []const u8, name: []const u8) rt.Failure!rt.Value {
    const dir = try ctx.a.dupeSentinel(u8, directory_path, 0);
    defer ctx.a.free(dir);
    const handle = std.c.opendir(dir.ptr) orelse return ctx.fail("could not open directory");
    defer _ = std.c.closedir(handle);
    const entry = try ctx.a.dupeSentinel(u8, name, 0);
    defer ctx.a.free(entry);
    var info: linux.Statx = undefined;
    const valid = std.posix.errno(linux.statx(
        dirfd(handle),
        entry.ptr,
        linux.AT.SYMLINK_NOFOLLOW,
        .{ .TYPE = true, .SIZE = true, .MTIME = true },
        &info,
    )) == .SUCCESS;
    if (!valid or !info.mask.TYPE) return ctx.fail("could not stat directory entry");
    const kind: []const u8 = modeKind(info.mode);
    return try rt.fileInfo(
        ctx,
        directory_path,
        name,
        kind,
        if (info.mask.SIZE and std.mem.eql(u8, kind, "file")) std.math.cast(i64, info.size) else null,
        if (info.mask.MTIME) info.mtime.sec else null,
    );
}

/// Handle-relative `Directory open(name, mode)` (shell-objects.md §5.4):
/// opens the entry against a transient directory handle and returns the
/// descriptor; the caller owns the fd and builds the `File`.
pub fn openEntry(ctx: *rt.Context, directory_path: []const u8, name: []const u8, flags: std.c.O) rt.Failure!std.posix.fd_t {
    const dir = try ctx.a.dupeSentinel(u8, directory_path, 0);
    defer ctx.a.free(dir);
    const handle = std.c.opendir(dir.ptr) orelse return ctx.fail("could not open directory");
    defer _ = std.c.closedir(handle);
    const entry = try ctx.a.dupeSentinel(u8, name, 0);
    defer ctx.a.free(entry);
    const fd = std.c.openat(dirfd(handle), entry.ptr, flags, @as(c_uint, 0o755));
    if (fd < 0) return ctx.fail("could not open file");
    return fd;
}

fn modeKind(mode: u16) []const u8 {
    return switch (mode & linux.S.IFMT) {
        linux.S.IFREG => "file",
        linux.S.IFDIR => "directory",
        linux.S.IFLNK => "symlink",
        else => "other",
    };
}

fn entryKind(kind: u8) ?[]const u8 {
    return switch (kind) {
        linux.DT.REG => "file",
        linux.DT.DIR => "directory",
        linux.DT.LNK => "symlink",
        linux.DT.UNKNOWN => null,
        else => "other",
    };
}
