//! `build --shared` and `build-cup --shared`: a small root that uses
//! `libgrappa.so`, and every cup a library in `grappa-cups` beside it.
const std = @import("std");
const front = @import("frontend.zig");
const emitter = @import("emitter.zig");
const runtime = @import("runtime.zig");
const api = @import("host_api.zig");
const cup_library = runtime.cup_library;
const home = @import("home.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Environ = std.process.Environ.Map;

extern "c" fn mkdtemp(template: [*:0]u8) ?[*:0]u8;
extern "c" fn flock(fd: c_int, operation: c_int) c_int;
extern "c" fn access(path: [*:0]const u8, mode: c_int) c_int;
extern "c" fn getpid() c_int;

/// How many compilers run at once.
pub const jobs = 4;

/// Everything must be compiled as `grappa` was: the layout of values is shared.
const own_mode = switch (@import("builtin").mode) {
    .debug => "Debug",
    .safe => "ReleaseSafe",
    .fast => "ReleaseFast",
    .small => "ReleaseSmall",
};

/// The sources of the runtime, as `libgrappa.so` is built from them and as
/// generated programs read the types.
const runtime_modules = .{ "runtime.zig", "host_api.zig", "host.zig", "cup_library.zig", "terminal.zig", "ncurses.zig", "relalg.zig", "mixin.zig", "pipeline.zig", "directory.zig", "cli.zig", "cli_linux.zig", "git_status.zig", "command_pipeline.zig", "path.zig", "process.zig", "command_pool.zig", "shared_lib.zig" };
const forwarding = .{ "runtime.zig", "cli.zig", "terminal.zig" };

pub const Extension = struct { name: []const u8, source: []const u8, path: []const u8 };

pub const Request = struct {
    cup: bool,
    path: []const u8,
    /// The source of a hand-written cup, for `build-cup --shared X.zig`.
    zig_source: ?[]const u8,
    /// The bytes of `path`; null when the source is not a file.
    text: ?[]const u8,
    tree: *front.Node,
    diagnostic: *front.Diagnostic,
    loader: front.Loader,
    extensions: []const Extension,
    output: ?[]const u8,
};

const Build = struct {
    a: Allocator,
    io: Io,
    environment: *const Environ,
    driver: []const u8,
    /// The temporary folder: the forwarding modules, with the runtime below.
    work: []const u8 = "",

    fn refuse(comptime format: []const u8, args: anytype) error{Refused} {
        std.debug.print("grappa: " ++ format ++ "\n", args);
        return error.Refused;
    }

    fn join(b: *Build, parts: []const []const u8) ![]const u8 {
        return std.fs.path.join(b.a, parts);
    }

    fn print(b: *Build, comptime format: []const u8, args: anytype) ![]const u8 {
        return std.fmt.allocPrint(b.a, format, args);
    }

    fn read(b: *Build, path: []const u8) !?[]const u8 {
        return Io.Dir.cwd().readFileAlloc(b.io, path, b.a, .limited(256 * 1024 * 1024)) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => null,
        };
    }

    fn write(b: *Build, path: []const u8, data: []const u8) !void {
        try Io.Dir.cwd().writeFile(b.io, .{ .sub_path = path, .data = data });
    }

    fn rename(b: *Build, from: []const u8, to: []const u8) !void {
        const cwd = Io.Dir.cwd();
        try cwd.rename(from, cwd, to, b.io);
    }

    fn remove(b: *Build, path: []const u8) void {
        Io.Dir.cwd().deleteFile(b.io, path) catch {};
    }

    /// A name beside `path` that no other build uses, so that renaming over
    /// `path` is atomic and a running process keeps what it has mapped.
    fn fresh(b: *Build, path: []const u8) ![]const u8 {
        const name = try b.print(".{s}.{d}.tmp", .{ std.fs.path.basename(path), getpid() });
        return if (std.fs.path.dirname(path)) |dir| b.join(&.{ dir, name }) else name;
    }

    fn prepare(b: *Build) !void {
        const parent = b.environment.get("TMPDIR") orelse "/tmp";
        const template = try std.fmt.allocPrintSentinel(b.a, "{s}/grappa-scripting.XXXXXX", .{parent}, 0);
        _ = mkdtemp(template.ptr) orelse return error.TempDirectory;
        b.work = template;
        const host = try b.join(&.{ b.work, "host" });
        try Io.Dir.cwd().createDirPath(b.io, host);
        inline for (runtime_modules) |module| try b.write(try b.join(&.{ host, module }), @embedFile(module));
        inline for (forwarding) |module| try b.write(try b.join(&.{ b.work, module }), @embedFile("hosted/" ++ module));
        try b.write(try b.join(&.{ b.work, "token.zig" }), try b.print("pub const value: c_int = {d};\n", .{runtime.abi_token}));
    }

    fn spawn(b: *Build, argv: []const []const u8) !std.process.Child {
        return std.process.spawn(b.io, .{ .argv = argv }) catch |err| {
            return refuse("could not run {s}: {s}", .{ b.driver, @errorName(err) });
        };
    }

    fn wait(b: *Build, child: *std.process.Child) !bool {
        return switch (try child.wait(b.io)) {
            .exited => |code| code == 0,
            else => false,
        };
    }

    fn compileLibrary(b: *Build, root: []const u8, out: []const u8, soname: bool) !std.process.Child {
        var argv: std.ArrayList([]const u8) = .empty;
        try argv.appendSlice(b.a, &.{ b.driver, "build-lib", root, "-lc", "-lncursesw", "-ltinfo", "-O", own_mode, "-fllvm", "-flld", "-dynamic", "--cache-dir", try b.join(&.{ b.work, "cache" }), try b.print("-femit-bin={s}", .{out}) });
        // `grappa` itself is not stripped, so neither is its runtime library.
        try argv.append(b.a, if (soname) "-fsoname=libgrappa.so" else "-fstrip");
        return b.spawn(argv.items);
    }

    /// Append the trailer to a compiled library and move it into place.
    fn seal(b: *Build, built: []const u8, out: []const u8, info: cup_library.Info) !void {
        const image = try b.read(built) orelse return refuse("could not read {s}", .{built});
        try b.write(built, try std.mem.concat(b.a, u8, &.{ image, try cup_library.trailer(b.a, image, info) }));
        try b.rename(built, out);
    }

    fn inspect(b: *Build, path: []const u8) !?cup_library.Info {
        return cup_library.parse(b.a, try b.read(path) orelse return null);
    }

    fn current(info: ?cup_library.Info, digest: u64) bool {
        const found = info orelse return false;
        return found.intact and found.digest == digest and found.layout == api.layout and
            found.abi == @as(u32, @bitCast(runtime.abi_token));
    }

    fn digestOf(parts: []const []const u8) u64 {
        var hash = std.hash.Wyhash.init(0);
        for (parts) |part| {
            hash.update(std.mem.asBytes(&part.len));
            hash.update(part);
        }
        hash.update(own_mode);
        hash.update(@import("builtin").zig_version_string);
        hash.update(std.mem.asBytes(&runtime.abi_token));
        inline for (forwarding) |module| hash.update(@embedFile("hosted/" ++ module));
        return hash.final();
    }

    fn describe(digest: u64, kind: cup_library.Kind, source: []const u8, deps: []const []const u8) cup_library.Info {
        return .{ .abi = @bitCast(runtime.abi_token), .layout = api.layout, .digest = digest, .kind = kind, .source = source, .deps = deps, .intact = true };
    }

    /// The folder holding a current `libgrappa.so`: `lib/` in Grappa's home
    /// folder (see home.zig), else the user's data folder. When neither does,
    /// it is built in `lib/` if that is a writable folder already there, which
    /// is never created, and otherwise in the data folder.
    fn runtimeLibrary(b: *Build) ![]const u8 {
        var parts: [runtime_modules.len][]const u8 = undefined;
        inline for (runtime_modules, 0..) |module, index| parts[index] = @embedFile(module);
        const digest = digestOf(&parts);
        const root = try home.require(b.a, b.io, b.environment) orelse return error.Refused;
        const lib = try b.join(&.{ root, "lib" });
        const fallback = try home.data(b.a, b.environment);
        for ([_]?[]const u8{ lib, fallback }) |candidate| {
            const dir = candidate orelse continue;
            if (current(try b.inspect(try b.join(&.{ dir, "libgrappa.so" })), digest)) return dir;
        }
        // With "/.", only a folder passes.
        const writable = access((try std.fmt.allocPrintSentinel(b.a, "{s}/.", .{lib}, 0)).ptr, 2) == 0;
        const dir = if (writable) lib else fallback orelse return refuse("{s} is not a writable folder, and without XDG_DATA_HOME or HOME there is nowhere else to build libgrappa.so", .{lib});
        try Io.Dir.cwd().createDirPath(b.io, dir);
        const out = try b.join(&.{ dir, "libgrappa.so" });
        std.debug.print("grappa: building {s} (once per Grappa version)\n", .{out});
        const built = try b.fresh(out);
        defer b.remove(built);
        var compiler = try b.compileLibrary(try b.join(&.{ b.work, "host", "shared_lib.zig" }), built, true);
        if (!try b.wait(&compiler)) return refuse("could not build {s}", .{out});
        try b.seal(built, out, describe(digest, .runtime, "", &.{}));
        return dir;
    }
};

/// A library the build wants in `grappa-cups`.
const Item = struct {
    file: []const u8,
    /// The real path of what it is made from.
    source: []const u8,
    kind: cup_library.Kind,
    digest: u64 = 0,
    deps: []const []const u8 = &.{},
    /// The root to compile, or the bytes of a cup to copy.
    root: []const u8 = "",
    copy: ?[]const u8 = null,
    built: []const u8 = "",

    fn class(kind: cup_library.Kind) cup_library.Kind {
        return if (kind == .bare) .cup else kind;
    }
};

fn realPath(b: *Build, path: []const u8) ![]const u8 {
    return Io.Dir.cwd().realPathFileAlloc(b.io, path, b.a) catch try b.a.dupe(u8, path);
}

/// What a `build-cup` cup is made from: the root source, the source cups
/// compiled with it, and the compiled cups it loads by name.
fn inputsOf(b: *Build, request: Request, shared: *const emitter.Shared) ![]const cup_library.Input {
    var inputs: std.ArrayList(cup_library.Input) = .empty;
    const base = try realPath(b, std.fs.path.dirname(request.path) orelse ".");
    if (request.text) |text| try addInput(b, &inputs, base, request.path, std.hash.Wyhash.hash(0, text));
    for (shared.units.items) |unit| try addInput(b, &inputs, base, unit.source, unit.hash);
    for (shared.prebuilt.items) |path| {
        const bytes = try b.read(path) orelse return Build.refuse("could not read {s}", .{path});
        try addInput(b, &inputs, base, path, std.hash.Wyhash.hash(0, bytes));
        // What it was made from, so that an edit there makes this cup old too.
        const info = try cup_library.parse(b.a, bytes) orelse continue;
        const made_in = try sourceFolder(b, path, info.source);
        for (info.inputs) |input|
            try addInput(b, &inputs, base, try std.fs.path.resolve(b.a, &.{ made_in, input.path }), input.hash);
    }
    return inputs.items;
}

/// The folder of the root source of the compiled cup at `path`. For a cup of
/// the home's `lib/` or of an installed-cups folder it is that of the source
/// there: the trailer's path is of where that was when the cup was built.
fn sourceFolder(b: *Build, path: []const u8, recorded: []const u8) ![]const u8 {
    const root = try home.require(b.a, b.io, b.environment) orelse return error.Refused;
    const folder = try realPath(b, std.fs.path.dirname(path) orelse ".");
    const set: ?home.Cups = if (std.mem.eql(u8, folder, try realPath(b, try b.join(&.{ root, "lib" }))))
        try home.ofHome(b.a, root)
    else if (std.mem.eql(u8, folder, try realPath(b, try b.join(&.{ root, "cups" }))))
        null
    else
        try home.installed(b.a, b.io, folder, if (try home.data(b.a, b.environment)) |data| try realPath(b, data) else null);
    if (set) |cups| if (try cups.source(b.a, b.io, std.fs.path.stem(path))) |found|
        return realPath(b, std.fs.path.dirname(found).?);
    return std.fs.path.dirname(recorded) orelse ".";
}

/// The folder is resolved and the file name kept: a loader looks for the
/// input by its name, though it be a link.
fn addInput(b: *Build, inputs: *std.ArrayList(cup_library.Input), base: []const u8, path: []const u8, hash: u64) !void {
    const full = try b.join(&.{ try realPath(b, std.fs.path.dirname(path) orelse "."), std.fs.path.basename(path) });
    const relative = try std.fs.path.relativePosix(b.a, "/", base, full);
    // Two hashes for one path are kept: such a cup is never current.
    for (inputs.items) |other| if (other.hash == hash and std.mem.eql(u8, other.path, relative)) return;
    try inputs.append(b.a, .{ .path = relative, .hash = hash });
}

/// Two sources may not share a file name.
fn addItem(b: *Build, items: *std.ArrayList(Item), item: Item) !bool {
    if (std.mem.indexOfScalar(u8, item.file, '/') != null) return Build.refuse("'{s}' cannot name a cup library", .{item.file});
    for (items.items) |other| {
        if (!std.mem.eql(u8, other.file, item.file)) continue;
        if (std.mem.eql(u8, other.source, item.source) and Item.class(other.kind) == Item.class(item.kind)) return false;
        return Build.refuse("this build has two cups named {s}: from {s} and from {s}; rename one of them", .{ item.file, other.source, item.source });
    }
    try items.append(b.a, item);
    return true;
}

/// A cup found on disk goes beside the program with the cups it loads. One
/// that was loaded by name is from `build-cup`; what it loads may also be a
/// source unit.
fn addPrebuilt(b: *Build, items: *std.ArrayList(Item), path: []const u8, dependency: bool, stays: ?[]const u8) !void {
    const bytes = try b.read(path) orelse return Build.refuse("could not read {s}; rebuild the cup that loads it", .{path});
    const info = try cup_library.parse(b.a, bytes) orelse
        return Build.refuse("{s} carries its own runtime (or is damaged), which a --shared build cannot use; rebuild it with `grappa build-cup --shared`", .{path});
    const unit = info.kind == .bare or info.kind == .cup;
    if (info.kind != .compiled and !(dependency and unit)) return Build.refuse("{s} was not made by `grappa build-cup --shared`", .{path});
    if (info.abi != @as(u32, @bitCast(runtime.abi_token)) or info.layout != api.layout)
        return Build.refuse("{s} was built by another Grappa version; rebuild it", .{path});
    if (!info.intact) return Build.refuse("{s} is damaged; rebuild it", .{path});
    const dir = std.fs.path.dirname(path) orelse ".";
    // A cup of the folder being built into is loaded where it lies.
    if (stays) |folder| if (info.kind == .compiled and std.mem.eql(u8, folder, try realPath(b, dir))) return;
    if (!try addItem(b, items, .{ .file = std.fs.path.basename(path), .source = info.source, .kind = info.kind, .digest = info.digest, .deps = info.deps, .copy = bytes })) return;
    for (info.deps) |dep| {
        const compiled = dep.len != 0 and dep[0] == '/';
        try addPrebuilt(b, items, try cup_library.neighbour(b.a, dir, if (compiled) dep[1..] else dep, compiled), true, stays);
    }
}

pub fn runtimeOnly(a: Allocator, io: Io, environment: *const Environ) !u8 {
    var b: Build = .{ .a = a, .io = io, .environment = environment, .driver = environment.get("GRAPPA_ZIG") orelse "zig" };
    try b.prepare();
    defer Io.Dir.cwd().deleteTree(io, b.work) catch {};
    _ = b.runtimeLibrary() catch |err| switch (err) {
        error.Refused => return 1,
        else => |other| return other,
    };
    return 0;
}

pub fn build(a: Allocator, io: Io, environment: *const Environ, request: Request) !u8 {
    var b: Build = .{ .a = a, .io = io, .environment = environment, .driver = environment.get("GRAPPA_ZIG") orelse "zig" };
    try b.prepare();
    defer Io.Dir.cwd().deleteTree(io, b.work) catch {};

    const output = request.output orelse if (request.cup) try b.print("{s}.cup", .{std.fs.path.stem(request.path)}) else "a.out";
    const output_dir = std.fs.path.dirname(output) orelse ".";
    const inside = request.cup and std.mem.eql(u8, std.fs.path.basename(try realPath(&b, output_dir)), cup_library.folder);
    const cups = if (inside) output_dir else try b.join(&.{ output_dir, cup_library.folder });

    var items: std.ArrayList(Item) = .empty;
    var root: Item = .{ .file = output, .source = try realPath(&b, request.path), .kind = .compiled };
    var shared: emitter.Shared = .{};
    var root_text: []const u8 = undefined;
    if (request.zig_source) |source| {
        try b.write(try b.join(&.{ b.work, "ext_0.zig" }), source);
        root_text = try emitter.generateExtension(a, 0, "", true);
        root.digest = Build.digestOf(&.{ root_text, source });
    } else {
        var names: std.ArrayList([]const u8) = .empty;
        for (request.extensions) |extension| try names.append(a, extension.name);
        root_text = try emitter.generateShared(a, request.tree, request.path, request.diagnostic, request.loader, names.items, request.cup, &shared);
        root.digest = Build.digestOf(&.{root_text});
        root.deps = shared.deps.items;
    }
    var inputs: []const cup_library.Input = &.{};
    if (request.cup) {
        inputs = try inputsOf(&b, request, &shared);
        // An edit that changes no generated code must still rewrite the trailer.
        for (inputs) |used| root.digest = Build.digestOf(&.{ std.mem.asBytes(&root.digest), std.mem.asBytes(&used.hash) });
    }
    for (request.extensions, 0..) |extension, index| {
        const file = try b.print("{s}.cup", .{extension.name});
        const text = try emitter.generateExtension(a, index, extension.name, false);
        const name = try b.print("unit_ext_{d}.zig", .{index});
        try b.write(try b.join(&.{ b.work, name }), text);
        try b.write(try b.join(&.{ b.work, try b.print("ext_{d}.zig", .{index}) }), extension.source);
        _ = try addItem(&b, &items, .{ .file = file, .source = try realPath(&b, extension.path), .kind = .extension, .digest = Build.digestOf(&.{ text, extension.source }), .root = try b.join(&.{ b.work, name }) });
    }
    for (shared.units.items, 0..) |unit, index| {
        const name = try b.join(&.{ b.work, try b.print("unit_{d}.zig", .{index}) });
        try b.write(name, unit.text);
        _ = try addItem(&b, &items, .{ .file = unit.file, .source = try realPath(&b, unit.source), .kind = if (unit.bare) .bare else .cup, .digest = Build.digestOf(&.{unit.text}), .deps = unit.deps, .root = name });
    }
    // The folder of the cup being built, above its `grappa-cups` if it is there.
    const stays: ?[]const u8 = if (request.cup) try realPath(&b, if (inside) try b.join(&.{ output_dir, ".." }) else output_dir) else null;
    for (shared.prebuilt.items) |path| try addPrebuilt(&b, &items, path, false, stays);

    // One build at a time per folder: the checks below must hold until the
    // libraries are in place.
    var lock: c_int = -1;
    defer if (lock >= 0) {
        _ = std.c.close(lock);
    };
    if (items.items.len != 0) {
        try Io.Dir.cwd().createDirPath(io, cups);
        lock = std.c.open((try a.dupeSentinel(u8, cups, 0)).ptr, .{ .CLOEXEC = true, .DIRECTORY = true });
        if (lock < 0 or flock(lock, 2) != 0) return Build.refuse("could not lock {s}", .{cups});
    }

    // Every clash is found before anything is written.
    var changed: std.ArrayList(*Item) = .empty;
    for (items.items) |*item| {
        const path = try b.join(&.{ cups, item.file });
        const bytes = try b.read(path);
        const found = if (bytes) |data| try cup_library.parse(a, data) else null;
        if (bytes != null and found == null)
            return Build.refuse("{s} was not made by --shared, or is damaged; move or delete it", .{path});
        if (found) |old| {
            if (!std.mem.eql(u8, old.source, item.source) or Item.class(old.kind) != Item.class(item.kind))
                return Build.refuse(
                    "{s} was made from {s}{s}, but this build would make it from {s}{s}; " ++
                        "build into another folder with -o, or, if it is no longer wanted (the source has moved), delete {s}",
                    .{ path, old.source, kindName(old.kind), item.source, kindName(item.kind), path },
                );
        }
        if (item.copy) |data| {
            if (bytes == null or !std.mem.eql(u8, bytes.?, data)) try changed.append(a, item);
        } else if (!Build.current(found, item.digest) or found.?.kind != item.kind) try changed.append(a, item);
    }

    var library: []const u8 = "";
    if (!request.cup) library = try b.runtimeLibrary();

    defer for (changed.items) |item| if (item.built.len != 0) b.remove(item.built);
    var running: [jobs]std.process.Child = undefined;
    var started: usize = 0;
    var finished: usize = 0;
    var failed = false;
    for (changed.items) |item| {
        item.built = try b.fresh(try b.join(&.{ cups, item.file }));
        if (item.copy) |data| {
            try b.write(item.built, data);
            continue;
        }
        if (started - finished == jobs) {
            if (!try b.wait(&running[finished % jobs])) failed = true;
            finished += 1;
        }
        running[started % jobs] = try b.compileLibrary(item.root, item.built, false);
        started += 1;
    }
    while (finished < started) : (finished += 1) {
        if (!try b.wait(&running[finished % jobs])) failed = true;
    }
    if (failed) return 1;

    // The root: compiled before any cup moves, so that a failure changes nothing.
    const root_path = try b.join(&.{ b.work, "program.zig" });
    try b.write(root_path, root_text);
    const built = try b.fresh(output);
    defer b.remove(built);
    var root_needed = true;
    if (request.cup) {
        root_needed = !Build.current(try b.inspect(output), root.digest);
        if (root_needed) {
            var compiler = try b.compileLibrary(root_path, built, false);
            if (!try b.wait(&compiler)) return 1;
        }
    } else {
        const object = try b.join(&.{ b.work, "program.o" });
        var compiler = try b.spawn(&.{ b.driver, "build-obj", root_path, "-lc", "-fPIC", "-fstrip", "-fllvm", "-O", own_mode, "--cache-dir", try b.join(&.{ b.work, "cache" }), try b.print("-femit-bin={s}", .{object}) });
        if (!try b.wait(&compiler)) return 1;
        // The run path: the folder linked against, then the program's own.
        var linker = try b.spawn(&.{ b.driver, "cc", object, try b.join(&.{ library, "libgrappa.so" }), "-o", built, "-s", try b.print("-Wl,-rpath,{s}", .{library}), "-Wl,-rpath,$ORIGIN", "-Wl,-z,stack-size=16777216" });
        if (!try b.wait(&linker)) return 1;
    }

    for (changed.items) |item| {
        const out = try b.join(&.{ cups, item.file });
        if (item.copy != null) {
            try b.rename(item.built, out);
        } else try b.seal(item.built, out, Build.describe(item.digest, item.kind, item.source, item.deps));
    }
    if (!request.cup) {
        try b.rename(built, output);
    } else if (root_needed) {
        var info = Build.describe(root.digest, .compiled, root.source, root.deps);
        info.inputs = inputs;
        try b.seal(built, output, info);
    }
    return 0;
}

fn kindName(kind: cup_library.Kind) []const u8 {
    return switch (kind) {
        .compiled => " (by build-cup)",
        .extension => " (by --ext)",
        else => "",
    };
}
