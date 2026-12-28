//! The cups of `--shared`: libraries that use the runtime of whatever loads
//! them. Each carries a trailer after the ELF image, which the dynamic loader
//! ignores, so that a build or a load can judge a file without running it.
const std = @import("std");
const core = @import("runtime.zig");
const host = @import("host.zig");
const api = @import("host_api.zig");

extern "c" fn dladdr(address: *const anyopaque, info: *DlInfo) c_int;
extern "c" fn realpath(path: [*:0]const u8, resolved: [*]u8) ?[*:0]u8;
extern "c" fn readlink(path: [*:0]const u8, buffer: [*]u8, size: usize) isize;
const DlInfo = extern struct { fname: ?[*:0]const u8, fbase: ?*anyopaque, sname: ?[*:0]const u8, saddr: ?*anyopaque };

pub const folder = "grappa-cups";
const magic = "GRAPPA-CUP-2";

/// How a program asks for a library: a source unit loaded bare or `as`, a
/// cup made by `build-cup`, or an `--ext` extension.
pub const How = enum(u8) { bare, cup, compiled, extension };

/// What a library says about itself. `runtime` is `libgrappa.so`.
pub const Kind = enum(u8) { bare, cup, compiled, extension, runtime };

/// The export `grappa_library`.
pub const Library = extern struct {
    abi: c_int,
    compiler: [*:0]const u8,
    layout: u64,
    bind: *const fn (*const api.Table) callconv(.c) void,
    body: ?core.ExternBody = null,
    meta: ?*const core.UnitMeta = null,
    register: ?*const fn (*core.Context) callconv(.c) c_int = null,
};

/// A file a `build-cup` cup was made from.
pub const Input = struct {
    /// Relative to the folder of the cup's root source.
    path: []const u8,
    /// The Wyhash, seed 0, of its bytes.
    hash: u64,
};

pub const Info = struct {
    abi: u32,
    layout: u64,
    digest: u64,
    kind: Kind,
    /// The real path of what the library was made from.
    source: []const u8,
    /// The files of the cups it loads by name; a leading `/`, which no file
    /// name has, marks a compiled cup.
    deps: []const []const u8,
    /// Whether the bytes are still those the build wrote.
    intact: bool,
    inputs: []const Input = &.{},
};

/// The bytes to append to a library's image.
pub fn trailer(a: std.mem.Allocator, image: []const u8, info: Info) ![]const u8 {
    var body: std.ArrayList(u8) = .empty;
    var number: [32]u8 = undefined;
    for ([_]u64{ info.abi, info.layout, info.digest, @backingInt(info.kind), info.inputs.len }) |value| {
        try body.appendSlice(a, try std.fmt.bufPrint(&number, "{x}", .{value}));
        try body.append(a, 0);
    }
    try body.appendSlice(a, info.source);
    for (info.inputs) |input| {
        try body.append(a, 0);
        try body.appendSlice(a, try std.fmt.bufPrint(&number, "{x}", .{input.hash}));
        try body.append(a, 0);
        try body.appendSlice(a, input.path);
    }
    for (info.deps) |dep| {
        try body.append(a, 0);
        try body.appendSlice(a, dep);
    }
    var hash = std.hash.Wyhash.init(0);
    hash.update(image);
    hash.update(body.items);
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(a, try std.fmt.bufPrint(&number, "{x:0>16}", .{hash.final()}));
    try out.appendSlice(a, body.items);
    var size: [4]u8 = undefined;
    std.mem.writeInt(u32, &size, @intCast(out.items.len), .little);
    try out.appendSlice(a, &size);
    try out.appendSlice(a, magic);
    return out.items;
}

/// The trailer of a file's bytes; null for a file that has none.
pub fn parse(a: std.mem.Allocator, bytes: []const u8) !?Info {
    if (bytes.len < magic.len + 4 or !std.mem.endsWith(u8, bytes, magic)) return null;
    const end = bytes.len - magic.len - 4;
    const size = std.mem.readInt(u32, bytes[end..][0..4], .little);
    if (size < 16 or size > end) return null;
    const meta = bytes[end - size .. end];
    const stored = std.fmt.parseInt(u64, meta[0..16], 16) catch return null;
    var hash = std.hash.Wyhash.init(0);
    hash.update(bytes[0 .. end - size]);
    hash.update(meta[16..]);
    var fields = std.mem.splitScalar(u8, meta[16..], 0);
    var numbers: [5]u64 = undefined;
    for (&numbers) |*value| value.* = std.fmt.parseInt(u64, fields.next() orelse return null, 16) catch return null;
    if (numbers[3] > @backingInt(Kind.runtime)) return null;
    const source = fields.next() orelse return null;
    var inputs: std.ArrayList(Input) = .empty;
    for (0..numbers[4]) |_| {
        const value = std.fmt.parseInt(u64, fields.next() orelse return null, 16) catch return null;
        try inputs.append(a, .{ .path = try a.dupe(u8, fields.next() orelse return null), .hash = value });
    }
    var deps: std.ArrayList([]const u8) = .empty;
    while (fields.next()) |dep| try deps.append(a, try a.dupe(u8, dep));
    return .{
        .abi = @truncate(numbers[0]),
        .layout = numbers[1],
        .digest = numbers[2],
        .kind = @enumFromInt(@as(u8, @intCast(numbers[3]))),
        .source = try a.dupe(u8, source),
        .deps = deps.items,
        .intact = hash.final() == stored,
        .inputs = inputs.items,
    };
}

/// A file's bytes, or null when it cannot be read.
fn contents(a: std.mem.Allocator, path: [*:0]const u8) !?[]u8 {
    const fd = std.c.open(path, .{ .CLOEXEC = true, .NONBLOCK = true });
    if (fd < 0) return null;
    defer _ = std.c.close(fd);
    var bytes: std.ArrayList(u8) = .empty;
    errdefer bytes.deinit(a);
    while (bytes.items.len < 256 * 1024 * 1024) {
        try bytes.ensureUnusedCapacity(a, 64 * 1024);
        const room = bytes.unusedCapacitySlice();
        const count = std.c.read(fd, room.ptr, room.len);
        if (count < 0) break;
        if (count == 0) return try bytes.toOwnedSlice(a);
        bytes.items.len += @intCast(count);
    }
    bytes.deinit(a);
    return null;
}

/// Refuse, before any of its code runs, a library that is not what a build of
/// this version wrote. A file without a trailer passes unless `required`: it
/// may be an ordinary compiled cup.
pub fn check(ctx: *core.Context, path: []const u8, kind: ?Kind) core.Failure!void {
    var arena = std.heap.ArenaAllocator.init(std.heap.c_allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const bytes = try contents(a, (try a.dupeSentinel(u8, path, 0)).ptr) orelse {
        if (kind == null) return;
        return ctx.failFmt("cup '{s}' is missing; rebuild with grappa build --shared", .{path});
    };
    const info = try parse(a, bytes) orelse {
        if (kind == null) return;
        return ctx.failFmt("cup '{s}' is damaged or was not made by --shared; delete it and rebuild", .{path});
    };
    if (info.abi != @as(u32, @bitCast(core.abi_token)) or info.layout != api.layout)
        return ctx.failFmt("cup '{s}' was built by another Grappa version; rebuild it with this one", .{path});
    // A source unit serves both kinds of load: the first load's kind holds.
    const unit = info.kind == .bare or info.kind == .cup;
    const fits = if (kind) |wanted| info.kind == wanted or (unit and (wanted == .bare or wanted == .cup)) else true;
    if (!info.intact or !fits)
        return ctx.failFmt("cup '{s}' is damaged or was replaced by another build; delete it and rebuild", .{path});
}

/// Where the cup of folder `directory` finds `file`: in the `grappa-cups` that
/// it is in or has beside it. A compiled cup that its build left where it lay,
/// in the folder above that one, is taken there when `grappa-cups` has no
/// compiled library of the name (a source unit of an earlier build may remain).
pub fn neighbour(a: std.mem.Allocator, directory: []const u8, file: []const u8, compiled: bool) ![]const u8 {
    const inside = std.mem.eql(u8, std.fs.path.basename(directory), folder);
    const above = if (inside) std.fs.path.dirname(directory) orelse "." else directory;
    const held = try std.fs.path.join(a, &.{ above, folder, file });
    if (!compiled) return held;
    if (try contents(a, (try a.dupeSentinel(u8, held, 0)).ptr)) |bytes| {
        const info = try parse(a, bytes) orelse return held;
        if (info.kind != .bare and info.kind != .cup) return held;
    }
    const left = try std.fs.path.join(a, &.{ above, file });
    return if (std.c.access((try a.dupeSentinel(u8, left, 0)).ptr, 0) == 0) left else held;
}

/// Where `file` is for code in the image holding `anchor`; null stands for the
/// executable, whose cups are in the folder beside its real location.
fn locate(ctx: *core.Context, anchor: ?*const anyopaque, file: []const u8, compiled: bool) core.Failure![]const u8 {
    var buffer: [std.posix.PATH_MAX]u8 = undefined;
    var image: []const u8 = "";
    if (anchor) |address| {
        var info: DlInfo = undefined;
        if (dladdr(address, &info) != 0) if (info.fname) |name| if (realpath(name, &buffer)) |real| {
            image = std.mem.span(real);
        };
    } else {
        const count = readlink("/proc/self/exe", &buffer, buffer.len);
        if (count > 0) image = buffer[0..@intCast(count)];
    }
    const directory = std.fs.path.dirname(image) orelse return ctx.failFmt("cannot find where '{s}' is loaded from", .{file});
    if (anchor == null) return std.fs.path.join(ctx.a, &.{ directory, folder, file });
    var arena = std.heap.ArenaAllocator.init(std.heap.c_allocator);
    defer arena.deinit();
    return ctx.a.dupe(u8, try neighbour(arena.allocator(), directory, file, compiled));
}

fn cupOf(ctx: *core.Context, key: []const u8) bool {
    if (ctx.cups.contains(key)) return true;
    const record = ctx.records.get(key) orelse return false;
    return record.cup != null;
}

fn never(_: *core.Context, _: ?*core.Env, _: *const core.Value, _: [*]const core.Value, _: usize, _: *core.Value) callconv(.c) c_int {
    unreachable;
}

/// Load the cup `file` for a `--shared` program or cup. `key` is what the
/// runtime knows it by in the other routes: the source's path, or the name of
/// an extension; a compiled cup goes by the library's own path.
pub fn load(ctx: *core.Context, anchor: ?*const anyopaque, file: []const u8, key: []const u8, how: How) core.Failure!core.Value {
    // The first-load rule first: what is loaded needs no library.
    if (how != .compiled) try ctx.awaitLoad(key);
    switch (how) {
        .bare => if (ctx.records.contains(key) or ctx.modules.contains(key)) return core.runBare(ctx, .{ .external = never }, key, .{}),
        .cup => if (cupOf(ctx, key)) return core.runCup(ctx, .{ .external = never }, key, .{}),
        .extension => if (cupOf(ctx, key)) return core.loadStaticCup(ctx, key),
        .compiled => {},
    }
    const path = try locate(ctx, anchor, file, how == .compiled);
    defer ctx.a.free(path);
    if (how == .compiled) {
        try ctx.awaitLoad(path);
        if (!cupOf(ctx, path)) try check(ctx, path, .compiled);
        return core.loadCompiledCup(ctx, path);
    }
    try check(ctx, path, @enumFromInt(@backingInt(how)));
    const terminated = try ctx.a.dupeSentinel(u8, path, 0);
    defer ctx.a.free(terminated);
    // Never closed: closures hold its code.
    const handle = std.c.dlopen(terminated.ptr, .{ .NOW = true }) orelse {
        const detail = std.c.dlerror();
        return ctx.failFmt("could not load compiled cup '{s}': {s}", .{ path, if (detail) |message| std.mem.span(message) else "unknown dynamic loader error" });
    };
    const library = bind(handle) orelse return ctx.failFmt("cup '{s}' does not export grappa_library", .{path});
    switch (how) {
        .bare => return core.runBare(ctx, .{ .external = library.body.? }, key, library.meta.?.*),
        .cup => return core.runCup(ctx, .{ .external = library.body.? }, key, library.meta.?.*),
        .extension => {
            const old = ctx.static_cups orelse &.{};
            const cups = try ctx.a.alloc(core.StaticCup, old.len + 1);
            @memcpy(cups[0..old.len], old);
            cups[old.len] = .{ .name = key, .external = library.register.? };
            ctx.static_cups = cups;
            return core.loadStaticCup(ctx, key);
        },
        .compiled => unreachable,
    }
}

/// Give a freshly opened library this runtime's table; null for one that
/// carries its own runtime.
pub fn bind(handle: *anyopaque) ?*const Library {
    const symbol = std.c.dlsym(handle, "grappa_library") orelse return null;
    const get: *const fn () callconv(.c) *const Library = @ptrCast(@alignCast(symbol));
    const library = get();
    library.bind(&host.table);
    return library;
}
