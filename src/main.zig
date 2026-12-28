const std = @import("std");
const frontend = @import("frontend.zig");
const emitter = @import("emitter.zig");
const interpreter = @import("interpreter.zig");
const runtime = @import("runtime.zig");
const terminal = @import("terminal.zig");
const host = @import("host.zig");
const host_api = @import("host_api.zig");
const repl = @import("repl.zig");
const shared_build = @import("shared_build.zig");

extern "c" fn isatty(fd: c_int) c_int;
const version = "0.1.0";
extern "c" fn mkdtemp(template: [*:0]u8) ?[*:0]u8;

/// The optimize mode `grappa` was built in: a program it loads must share it,
/// or the two would not agree on the layout of values.
const own_mode = switch (@import("builtin").mode) {
    .debug => "Debug",
    .safe => "ReleaseSafe",
    .fast => "ReleaseFast",
    .small => "ReleaseSmall",
};

const Command = enum {
    run,
    @"run-native",
    build,
    @"build-cup",
    emit,
    check,

    fn runsScript(mode: Command) bool {
        return mode == .run or mode == .@"run-native";
    }
};
const usage =
    \\usage: grappa [run|run-native|build|build-cup|emit|check] [options] SOURCE [-- SCRIPT_ARGS...]
    \\       grappa [options] -e SOURCE [-- SCRIPT_ARGS...]
    \\       grappa [repl]
    \\
    \\With no arguments at a terminal, and as `repl`, grappa reads and runs
    \\entries one at a time.
    \\
    \\For run and run-native, put launcher options before SOURCE.
    \\Arguments after SOURCE are available to the script in ARGV.
    \\
    \\  -I, --inspect  print the returned value
    \\  -e SOURCE      read source from the command line
    \\  -o PATH        output path for build (default: a.out) or build-cup (default: SOURCE.cup)
    \\  --shared       build or build-cup against libgrappa.so (no SOURCE: build just that)
    \\  --ext SPEC     link a Zig extension (PATH or name=PATH; repeatable; build, run-native, emit)
    \\  --tui          run in the built-in terminal UI
    \\  -c, --compile  compile a standalone native executable
    \\  --check        validate source and bindings
    \\  --emit-zig     print generated Zig
    \\
;

const ExtensionSpec = struct { name: []const u8, path: []const u8 };
const Extension = struct { name: []const u8, source: []const u8 };

fn extSpec(value: []const u8) ?ExtensionSpec {
    if (std.mem.indexOfScalar(u8, value, '=')) |at| {
        if (at == 0 or at + 1 >= value.len) return null;
        return .{ .name = value[0..at], .path = value[at + 1 ..] };
    }
    const stem = std.fs.path.stem(value);
    if (stem.len == 0) return null;
    return .{ .name = stem, .path = value };
}

pub fn main(init: std.process.Init) u8 {
    return run(init) catch |err| {
        std.debug.print("grappa: {s}\n", .{@errorName(err)});
        return 1;
    };
}

fn invalid(message: []const u8) u8 {
    std.debug.print("grappa: {s}\n{s}", .{ message, usage });
    return 2;
}

fn run(init: std.process.Init) !u8 {
    const a = init.arena.allocator();
    const io = init.io;
    const args = try init.minimal.args.toSlice(a);
    var mode: Command = .run;
    var inspect_result = false;
    var tui = false;
    var shared = false;
    var input: ?[]const u8 = null;
    var file: ?[]const u8 = null;
    var output: ?[]const u8 = null;
    var ext_specs: std.ArrayList(ExtensionSpec) = .empty;
    var cursor: usize = 1;
    const asked = args.len > 1 and std.mem.eql(u8, args[1], "repl");
    if (asked or (args.len == 1 and isatty(0) != 0 and isatty(1) != 0)) {
        if (args.len > 2) return invalid("repl takes no arguments");
        return interact(a, io, init.minimal.environ);
    }
    if (cursor < args.len) {
        if (std.meta.stringToEnum(Command, args[cursor])) |command| {
            mode = command;
            cursor += 1;
        }
    }
    while (cursor < args.len) : (cursor += 1) {
        if (mode.runsScript() and (file != null or input != null)) break;
        const word = args[cursor];
        const same = std.mem.eql;
        if (same(u8, word, "--")) {
            cursor += 1;
            if (file == null and input == null and cursor < args.len) {
                file = args[cursor];
                cursor += 1;
            }
            break;
        } else if (same(u8, word, "-h") or same(u8, word, "--help")) {
            try terminal.writeAll(1, usage);
            return 0;
        } else if (same(u8, word, "-v") or same(u8, word, "--version")) {
            try terminal.writeAll(1, "Grappa " ++ version ++ "\n");
            return 0;
        } else if (same(u8, word, "-c") or same(u8, word, "--compile")) {
            mode = .build;
        } else if (same(u8, word, "--check")) {
            mode = .check;
        } else if (same(u8, word, "--emit-zig")) {
            mode = .emit;
        } else if (same(u8, word, "-I") or same(u8, word, "--inspect")) {
            inspect_result = true;
        } else if (same(u8, word, "--shared")) {
            shared = true;
        } else if (same(u8, word, "--tui")) {
            tui = true;
        } else if (same(u8, word, "-e") or same(u8, word, "-o")) {
            cursor += 1;
            if (cursor >= args.len) return invalid("missing option argument");
            if (same(u8, word, "-e")) {
                if (file != null or input != null) return invalid("multiple source inputs");
                input = args[cursor];
            } else output = args[cursor];
        } else if (same(u8, word, "--ext")) {
            cursor += 1;
            if (cursor >= args.len) return invalid("missing option argument");
            try ext_specs.append(a, extSpec(args[cursor]) orelse return invalid("expected --ext PATH or name=PATH"));
        } else if (input == null and file == null and (word.len == 0 or word[0] != '-')) {
            file = word;
        } else if (file != null or input != null) {
            break;
        } else return invalid("unknown option");
    }

    if (shared and mode != .build and mode != .@"build-cup") return invalid("--shared is only valid for build and build-cup");
    if (file == null and input == null) {
        if (shared and mode == .build) return shared_build.runtimeOnly(a, io, init.environ_map);
        return invalid("missing source file");
    }
    var script_args: []const [:0]const u8 = undefined;
    if (mode == .@"run-native" and cursor < args.len and !std.mem.eql(u8, args[cursor], "--")) {
        // run-native also accepts --ext after SOURCE; other words stay script
        // arguments (a leading `--` keeps everything after it as script args).
        var filtered: std.ArrayList([:0]const u8) = .empty;
        var index = cursor;
        while (index < args.len) : (index += 1) {
            if (std.mem.eql(u8, args[index], "--ext")) {
                index += 1;
                if (index >= args.len) return invalid("missing option argument");
                try ext_specs.append(a, extSpec(args[index]) orelse return invalid("expected --ext PATH or name=PATH"));
            } else try filtered.append(a, args[index]);
        }
        script_args = filtered.items;
    } else {
        if (mode.runsScript() and cursor < args.len and std.mem.eql(u8, args[cursor], "--")) cursor += 1;
        script_args = args[cursor..];
    }
    if (ext_specs.items.len != 0 and mode != .build and mode != .@"run-native" and mode != .emit)
        return invalid("--ext is only valid for build, run-native, and emit");
    const path = file orelse "<command line>";
    const cwd = std.Io.Dir.cwd();
    const source = input orelse (cwd.readFileAlloc(io, path, a, .limited(16 * 1024 * 1024)) catch |err| {
        std.debug.print("grappa: {s}: {s}\n", .{ path, @errorName(err) });
        return 1;
    });
    var extensions: std.ArrayList(Extension) = .empty;
    var ext_names: std.ArrayList([]const u8) = .empty;
    for (ext_specs.items) |spec| {
        const ext_source = cwd.readFileAlloc(io, spec.path, a, .limited(16 * 1024 * 1024)) catch |err| {
            std.debug.print("grappa: {s}: {s}\n", .{ spec.path, @errorName(err) });
            return 1;
        };
        try extensions.append(a, .{ .name = spec.name, .source = ext_source });
        try ext_names.append(a, spec.name);
    }
    // A hand-written cup has no Grappa source to parse.
    const zig_cup = shared and mode == .@"build-cup" and std.mem.eql(u8, std.fs.path.extension(path), ".zig");
    var diagnostic: frontend.Diagnostic = .{};
    const tree = frontend.parse(a, if (zig_cup) "" else source, &diagnostic) catch |err| {
        return report(path, err, diagnostic);
    };
    var source_loader: SourceLoader = .{ .io = io, .root = try std.process.currentPathAlloc(io, a) };
    const loader: frontend.Loader = .{ .context = &source_loader, .load = SourceLoader.load, .cup = SourceLoader.resolveCup };
    if (mode == .run or mode == .check) {
        var interpreter_arena = std.heap.ArenaAllocator.init(std.heap.c_allocator);
        defer interpreter_arena.deinit();
        var state: interpreter.State = .{ .a = interpreter_arena.allocator(), .loader = loader, .check_literals = mode == .check };
        const code = state.prepare(path, tree, &diagnostic) catch |err| return report(path, err, diagnostic);
        if (mode == .check) {
            for (state.warnings) |warning| std.debug.print("{s}:{d}:{d}: warning: '{s}' is a local variable; did you mean {s}({s})?\n", .{ warning.path, warning.loc.line, warning.loc.column, warning.name, warning.message, warning.name });
            return 0;
        }
        return runtime.run(code, path, script_args, init.minimal.environ, inspect_result, tui, state.actions());
    }

    if (shared) {
        var parts: std.ArrayList(shared_build.Extension) = .empty;
        for (extensions.items, ext_specs.items) |extension, spec|
            try parts.append(a, .{ .name = extension.name, .source = extension.source, .path = spec.path });
        return shared_build.build(a, io, init.environ_map, .{
            .cup = mode == .@"build-cup",
            .path = path,
            .zig_source = if (zig_cup) source else null,
            .tree = tree,
            .diagnostic = &diagnostic,
            .loader = loader,
            .extensions = parts.items,
            .output = output,
        }) catch |err| switch (err) {
            error.Syntax => return report(path, error.Syntax, diagnostic),
            error.Refused => 1,
            else => |other| return other,
        };
    }

    const generated = if (mode == .@"run-native")
        emitter.generateHosted(a, tree, path, &diagnostic, loader, ext_names.items) catch |err| return report(path, err, diagnostic)
    else if (mode == .@"build-cup")
        emitter.generateCup(a, tree, path, &diagnostic, loader) catch |err| return report(path, err, diagnostic)
    else
        emitter.generate(a, tree, path, &diagnostic, loader, ext_names.items) catch |err| return report(path, err, diagnostic);
    if (mode == .emit) {
        try terminal.writeAll(1, generated);
        return 0;
    }
    // `build` with no `-o` writes into the current directory, not into the
    // temporary tree it compiles in.
    const destination: ?[]const u8 = if (output) |given| given else if (mode == .build) "a.out" else null;

    const tmp_parent = init.environ_map.get("TMPDIR") orelse "/tmp";
    const template = try std.fmt.allocPrintSentinel(a, "{s}/grappa-scripting.XXXXXX", .{tmp_parent}, 0);
    _ = mkdtemp(template.ptr) orelse return error.TempDirectory;
    defer cwd.deleteTree(io, template) catch {};
    const root = try std.fs.path.join(a, &.{ template, "program.zig" });
    const cache = try std.fs.path.join(a, &.{ template, "cache" });
    try cwd.writeFile(io, .{ .sub_path = root, .data = generated });
    // Under `run-native` the sources go one folder down, and the modules the
    // program imports by name forward to the runtime in this process.
    var sources: []const u8 = template;
    if (mode == .@"run-native") {
        sources = try std.fs.path.join(a, &.{ template, "host" });
        try cwd.createDirPath(io, sources);
        const token = try std.fmt.allocPrint(a, "pub const value: c_int = {d};\n", .{runtime.abi_token});
        try cwd.writeFile(io, .{ .sub_path = try std.fs.path.join(a, &.{ template, "token.zig" }), .data = token });
        inline for (.{ "runtime.zig", "cli.zig", "terminal.zig" }) |module| {
            const module_path = try std.fs.path.join(a, &.{ template, module });
            try cwd.writeFile(io, .{ .sub_path = module_path, .data = @embedFile("hosted/" ++ module) });
        }
    }
    inline for (.{ "runtime.zig", "host_api.zig", "host.zig", "cup_library.zig", "terminal.zig", "ncurses.zig", "relalg.zig", "mixin.zig", "pipeline.zig", "directory.zig", "cli.zig", "cli_linux.zig", "git_status.zig", "command_pipeline.zig", "path.zig", "process.zig", "command_pool.zig" }) |module| {
        const module_path = try std.fs.path.join(a, &.{ sources, module });
        try cwd.writeFile(io, .{ .sub_path = module_path, .data = @embedFile(module) });
    }
    for (extensions.items, 0..) |extension, index| {
        const ext_path = try std.fs.path.join(a, &.{ template, try std.fmt.allocPrint(a, "ext_{d}.zig", .{index}) });
        try cwd.writeFile(io, .{ .sub_path = ext_path, .data = extension.source });
    }
    const executable = switch (mode) {
        .build => destination orelse "a.out",
        .@"build-cup" => destination orelse try std.fmt.allocPrint(a, "{s}.cup", .{std.fs.path.stem(path)}),
        else => try std.fs.path.join(a, &.{ template, "program.so" }),
    };
    const emit_flag = try std.fmt.allocPrint(a, "-femit-bin={s}", .{executable});
    const driver = init.environ_map.get("GRAPPA_ZIG") orelse "zig";
    const argv: []const []const u8 = if (mode == .@"run-native")
        // Never stripped: `grappa` is not, and the two must be compiled alike.
        // The system linker: Zig's own, used for Debug, cannot read the script
        // that stands for libncursesw.so on some systems.
        &.{ driver, "build-lib", root, "-lc", "-lncursesw", "-ltinfo", "-O", own_mode, "-fllvm", "-flld", "-dynamic", "--cache-dir", cache, emit_flag }
    else if (mode == .@"build-cup")
        &.{ driver, "build-lib", root, "-lc", "-lncursesw", "-ltinfo", "-O", "ReleaseSafe", "-dynamic", "--cache-dir", cache, emit_flag }
    else
        &.{ driver, "build-exe", root, "-lc", "-lncursesw", "-ltinfo", "-O", "ReleaseSafe", "--cache-dir", cache, emit_flag };
    var compiler = std.process.spawn(io, .{ .argv = argv }) catch |err| {
        std.debug.print("grappa: could not run {s}: {s}\n", .{ driver, @errorName(err) });
        return 1;
    };
    const status = exitStatus(try compiler.wait(io));
    if (status != 0 or mode != .@"run-native") return status;
    return runLoaded(a, io, template, executable, script_args, init.minimal.environ, inspect_result, tui);
}

fn interact(a: std.mem.Allocator, io: std.Io, environment: std.process.Environ) !u8 {
    var source_loader: SourceLoader = .{ .io = io, .root = try std.process.currentPathAlloc(io, a) };
    const loader: frontend.Loader = .{ .context = &source_loader, .load = SourceLoader.load, .cup = SourceLoader.resolveCup };
    var interpreter_arena = std.heap.ArenaAllocator.init(std.heap.c_allocator);
    defer interpreter_arena.deinit();
    var state: interpreter.State = .{ .a = interpreter_arena.allocator(), .loader = loader };
    return repl.run(state.a, &state, version, environment);
}

/// Run a program compiled as a library, with this process as its runtime. The
/// library is never closed: closures hold its code until the process exits.
fn runLoaded(a: std.mem.Allocator, io: std.Io, temporary: []const u8, library: []const u8, args: []const [:0]const u8, environment: std.process.Environ, inspect: bool, tui: bool) !u8 {
    const handle = std.c.dlopen((try a.dupeSentinel(u8, library, 0)).ptr, .{ .NOW = true }) orelse {
        const detail = std.c.dlerror();
        std.debug.print("grappa: could not load the compiled program: {s}\n", .{if (detail) |message| std.mem.span(message) else "unknown dynamic loader error"});
        return 1;
    };
    const symbol = std.c.dlsym(handle, "grappa_program") orelse {
        std.debug.print("grappa: the compiled program exports no grappa_program\n", .{});
        return 1;
    };
    // The mapping outlives the files, so a script that dies leaves nothing.
    std.Io.Dir.cwd().deleteTree(io, temporary) catch {};
    // The script sees the signal dispositions of a compiled executable, not the
    // handlers `grappa`'s own I/O installed: a closed pipe ends it.
    const default: std.posix.Sigaction = .{ .handler = .{ .handler = std.posix.SIG.DFL }, .mask = std.posix.sigemptyset(), .flags = 0 };
    std.posix.sigaction(.PIPE, &default, null);
    std.posix.sigaction(.IO, &default, null);
    const get: *const fn () callconv(.c) *const host_api.Program = @ptrCast(@alignCast(symbol));
    const program = get();
    const cups = try host.attach(a, program) orelse return 1;
    return runtime.runStatic(.{ .external = program.body }, program.source[0..program.source_len], args, environment, inspect, tui, null, cups);
}

fn report(path: []const u8, err: frontend.Error, diagnostic: frontend.Diagnostic) u8 {
    std.debug.print("{s}:{d}:{d}: {s}\n", .{ diagnostic.source orelse path, diagnostic.loc.line, diagnostic.loc.column, if (diagnostic.message.len != 0) diagnostic.message else @errorName(err) });
    return 1;
}

const SourceLoader = struct {
    io: std.Io,
    root: []const u8,

    fn load(context: *anyopaque, a: std.mem.Allocator, origin: []const u8, name: []const u8) frontend.Error!?frontend.Source {
        const source: *SourceLoader = @ptrCast(@alignCast(context));
        if (name.len == 0 or std.mem.indexOfScalar(u8, name, 0) != null) return null;
        const extension = std.fs.path.extension(name);
        if (extension.len != 0 and !std.mem.eql(u8, extension, ".pn")) return null;
        const filename = if (extension.len != 0) name else try std.mem.concat(a, u8, &.{ name, ".pn" });
        if (std.fs.path.isAbsolute(filename)) return source.read(a, try std.fs.path.resolve(a, &.{filename}));
        const current = try std.fs.path.resolve(a, &.{ source.root, origin });
        var directory = std.fs.path.dirname(current);
        while (directory) |dir| : (directory = std.fs.path.dirname(dir)) {
            const path = try std.fs.path.resolve(a, &.{ dir, filename });
            if (try source.read(a, path)) |found| return found;
        }
        return source.read(a, try std.fs.path.resolve(a, &.{ source.root, filename }));
    }

    /// Resolve a compiled cup: extensionless names prefer a sibling
    /// `<name>.cup` in the same upward search as `load`; an explicit `.cup`
    /// name or an absolute path loads exactly that file.
    fn resolveCup(context: *anyopaque, a: std.mem.Allocator, origin: []const u8, name: []const u8) frontend.Error!?[]const u8 {
        const source: *SourceLoader = @ptrCast(@alignCast(context));
        if (name.len == 0 or std.mem.indexOfScalar(u8, name, 0) != null) return null;
        const extension = std.fs.path.extension(name);
        const explicit = std.mem.eql(u8, extension, ".cup");
        if (!explicit and extension.len != 0) return null;
        const filename = if (explicit) name else try std.mem.concat(a, u8, &.{ name, ".cup" });
        if (std.fs.path.isAbsolute(filename)) {
            const path = try std.fs.path.resolve(a, &.{filename});
            return if (source.exists(path)) path else null;
        }
        const current = try std.fs.path.resolve(a, &.{ source.root, origin });
        var directory = std.fs.path.dirname(current);
        while (directory) |dir| : (directory = std.fs.path.dirname(dir)) {
            const path = try std.fs.path.resolve(a, &.{ dir, filename });
            if (source.exists(path)) return path;
        }
        const fallback = try std.fs.path.resolve(a, &.{ source.root, filename });
        return if (source.exists(fallback)) fallback else null;
    }

    /// Check that a file exists without reading it.
    fn exists(source: *SourceLoader, path: []const u8) bool {
        const file = std.Io.Dir.cwd().openFile(source.io, path, .{}) catch return false;
        file.close(source.io);
        return true;
    }

    fn read(source: *SourceLoader, a: std.mem.Allocator, path: []const u8) frontend.Error!?frontend.Source {
        const data = std.Io.Dir.cwd().readFileAlloc(source.io, path, a, .limited(16 * 1024 * 1024)) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return null,
        };
        return .{ .path = path, .text = data };
    }
};

fn exitStatus(term: std.process.Child.Term) u8 {
    return switch (term) {
        .exited => |code| code,
        .signal => |signal| 128 +| @as(u8, @truncate(@backingInt(signal))),
        else => 1,
    };
}
