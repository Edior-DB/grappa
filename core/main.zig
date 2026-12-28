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
const home = @import("home.zig");
const cups_build = @import("cups_build.zig");
const cup_library = runtime.cup_library;

extern "c" fn isatty(fd: c_int) c_int;
const version = "0.1.0";
extern "c" fn mkdtemp(template: [*:0]u8) ?[*:0]u8;
extern "c" fn strerror(number: c_int) [*:0]const u8;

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
    \\       grappa NAME [ARGS...]
    \\
    \\With no arguments at a terminal, and as `repl`, grappa reads and runs
    \\entries one at a time.
    \\
    \\With no file NAME here, `grappa NAME` runs bin/grappa-NAME of Grappa's home.
    \\
    \\For run and run-native, put launcher options before SOURCE.
    \\Arguments after SOURCE are available to the script in ARGV.
    \\
    \\  -I, --inspect  print the returned value
    \\  -e SOURCE      read source from the command line
    \\  -o PATH        output path for build (default: a.out) or build-cup (default: SOURCE.cup)
    \\  --shared       build or build-cup against libgrappa.so; with no SOURCE, build
    \\                 just that library, or build-cup every cup of Grappa's home
    \\                 into its lib/
    \\  --ext SPEC     link a Zig extension (PATH or name=PATH; repeatable; build, run-native, emit)
    \\  --tui          run in the built-in terminal UI
    \\  -c, --compile  compile a standalone native executable
    \\  --check        validate source and bindings
    \\  --emit-zig     print generated Zig
    \\
;

const ExtensionSpec = struct { name: []const u8, path: []const u8 };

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
    if (args.len > 1 and commandName(args[1]) and !namesScript(io, args[1]))
        return external(a, io, init, args[1]);
    const asked = args.len > 1 and std.mem.eql(u8, args[1], "repl");
    if (asked or (args.len == 1 and isatty(0) != 0 and isatty(1) != 0)) {
        if (args.len > 2) return invalid("repl takes no arguments");
        return interact(a, io, init.minimal.environ, init.environ_map);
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
        if (shared and mode == .@"build-cup") {
            if (output != null or ext_specs.items.len != 0) return invalid("build-cup --shared without a source takes no -o or --ext");
            return homeCups(a, io, init.environ_map);
        }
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
    const home_folder = try home.require(a, io, init.environ_map) orelse return 1;
    const path = file orelse "<command line>";
    const cwd = std.Io.Dir.cwd();
    const source = input orelse (cwd.readFileAlloc(io, path, a, .limited(16 * 1024 * 1024)) catch |err| {
        std.debug.print("grappa: {s}: {s}\n", .{ path, @errorName(err) });
        return 1;
    });
    var extensions: std.ArrayList(emitter.Extension) = .empty;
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
    var source_loader = try SourceLoader.init(a, io, home_folder);
    source_loader.standalone = mode == .check or (!shared and (mode == .build or mode == .emit));
    const loader = source_loader.loader();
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
            .text = if (input == null) source else null,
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

    var linked: std.ArrayList(emitter.Extension) = .empty;
    const generated = if (mode == .@"run-native")
        emitter.generateHosted(a, tree, path, &diagnostic, loader, ext_names.items) catch |err| return report(path, err, diagnostic)
    else if (mode == .@"build-cup")
        emitter.generateCup(a, tree, path, &diagnostic, loader) catch |err| return report(path, err, diagnostic)
    else
        emitter.generate(a, tree, path, &diagnostic, loader, ext_names.items, &linked) catch |err| return report(path, err, diagnostic);
    try extensions.appendSlice(a, linked.items);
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

/// Whether `word`, given first, may name a command `grappa-NAME`: not a path,
/// an option or a built-in command.
fn commandName(word: []const u8) bool {
    if (word.len == 0 or word[0] == '-') return false;
    for (word) |byte| if (!std.ascii.isAlphanumeric(byte) and byte != '_' and byte != '-') return false;
    return std.meta.stringToEnum(Command, word) == null and !std.mem.eql(u8, word, "repl");
}

/// Whether something other than a folder is called `name` in the current
/// folder, a link that leads nowhere included.
fn namesScript(io: std.Io, name: []const u8) bool {
    const cwd = std.Io.Dir.cwd();
    const found = cwd.statFile(io, name, .{}) catch |err| {
        if (err != error.FileNotFound) return true;
        _ = cwd.statFile(io, name, .{ .follow_symlinks = false }) catch return false;
        return true;
    };
    return found.kind != .directory;
}

/// Become `bin/grappa-NAME` of the home, with the arguments after NAME and the
/// environment as they are. Returns only when that is not possible.
fn external(a: std.mem.Allocator, io: std.Io, init: std.process.Init, name: []const u8) !u8 {
    const home_folder = try home.require(a, io, init.environ_map) orelse return 1;
    const path = try std.fmt.allocPrintSentinel(a, "{s}/bin/grappa-{s}", .{ home_folder, name }, 0);
    _ = std.Io.Dir.cwd().statFile(io, path, .{}) catch |err| if (err == error.FileNotFound or err == error.NotDir) {
        std.debug.print("grappa: '{s}' is neither a script nor a command (there is no {s})\n", .{ name, path });
        return 1;
    };
    const rest = init.minimal.args.vector[2..];
    const argv = try a.allocSentinel(?[*:0]const u8, rest.len + 1, null);
    argv[0] = path.ptr;
    for (rest, argv[1..]) |from, *to| to.* = from;
    defaultSignals();
    _ = std.c.execve(path.ptr, argv.ptr, init.minimal.environ.block.slice.ptr);
    std.debug.print("grappa: {s}: {s}\n", .{ path, std.mem.span(strerror(std.c._errno().*)) });
    return 126;
}

/// The signal dispositions of a program as it is started, in place of the
/// handlers `grappa`'s own I/O installed: a closed pipe ends it.
fn defaultSignals() void {
    const default: std.posix.Sigaction = .{ .handler = .{ .handler = std.posix.SIG.DFL }, .mask = std.posix.sigemptyset(), .flags = 0 };
    std.posix.sigaction(.PIPE, &default, null);
    std.posix.sigaction(.IO, &default, null);
}

fn homeCups(a: std.mem.Allocator, io: std.Io, variables: *const std.process.Environ.Map) !u8 {
    const home_folder = try home.require(a, io, variables) orelse return 1;
    var source_loader = try SourceLoader.init(a, io, home_folder);
    source_loader.root = home_folder;
    var loaded: std.ArrayList([]const u8) = .empty;
    source_loader.loaded = &loaded;
    return cups_build.run(a, io, variables, home_folder, source_loader.loader(), &loaded);
}

fn interact(a: std.mem.Allocator, io: std.Io, environment: std.process.Environ, variables: *const std.process.Environ.Map) !u8 {
    const home_folder = try home.require(a, io, variables) orelse return 1;
    var source_loader = try SourceLoader.init(a, io, home_folder);
    const loader = source_loader.loader();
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
    // The script sees the signal dispositions of a compiled executable.
    defaultSignals();
    const get: *const fn () callconv(.c) *const host_api.Program = @ptrCast(@alignCast(symbol));
    const program = get();
    const cups = try host.attach(a, program) orelse return 1;
    return runtime.runStatic(.{ .external = program.body }, program.source[0..program.source_len], args, environment, inspect, tui, null, cups);
}

fn report(path: []const u8, err: frontend.Error, diagnostic: frontend.Diagnostic) u8 {
    std.debug.print("{s}:{d}:{d}: {s}\n", .{ diagnostic.source orelse path, diagnostic.loc.line, diagnostic.loc.column, if (diagnostic.message.len != 0) diagnostic.message else @errorName(err) });
    return 1;
}

/// Finds what `load` names: by a search upward from the loading file, then in
/// the start folder, and for a plain name that neither has, in Grappa's home.
const SourceLoader = struct {
    a: std.mem.Allocator,
    io: std.Io,
    root: []const u8,
    home: []const u8,
    /// `cups/` in the home.
    cups: []const u8,
    /// `build` and `emit`, whose program must not depend on the home's `lib/`,
    /// and `check`, which reads sources.
    standalone: bool = false,
    /// The compiled cups already reported as older than their source.
    warned: std.StringHashMapUnmanaged(void) = .empty,
    /// Set to order the builds of the home's cups: the name of each home cup
    /// asked for is added here, and its load is left to the library.
    loaded: ?*std.ArrayList([]const u8) = null,

    /// The home's source of a cup.
    const HomeSource = struct { path: []const u8, zig: bool };

    fn init(a: std.mem.Allocator, io: std.Io, home_folder: []const u8) !SourceLoader {
        return .{ .a = a, .io = io, .root = try std.process.currentPathAlloc(io, a), .home = home_folder, .cups = try std.fs.path.join(a, &.{ home_folder, "cups" }) };
    }

    fn loader(source: *SourceLoader) frontend.Loader {
        return .{ .context = source, .load = load, .cup = resolveCup, .ext = extensionSource, .missing = missing };
    }

    fn valid(name: []const u8) bool {
        return name.len != 0 and std.mem.indexOfScalar(u8, name, 0) == null;
    }

    /// Whether the home may be asked for `name`.
    fn plain(name: []const u8) bool {
        return valid(name) and std.mem.indexOfScalar(u8, name, '/') == null;
    }

    fn load(context: *anyopaque, a: std.mem.Allocator, origin: []const u8, name: []const u8) frontend.Error!?frontend.Source {
        const source: *SourceLoader = @ptrCast(@alignCast(context));
        if (!valid(name)) return null;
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
        if (try source.read(a, try std.fs.path.resolve(a, &.{ source.root, filename }))) |found| return found;
        if (!plain(name)) return null;
        return source.read(a, try std.fs.path.join(a, &.{ source.cups, filename }));
    }

    /// Resolve a compiled cup: extensionless names prefer a sibling
    /// `<name>.cup` in the same upward search as `load`; an explicit `.cup`
    /// name or an absolute path loads exactly that file. The home's `lib/`
    /// answers only when that search finds no source outside the home.
    fn resolveCup(context: *anyopaque, a: std.mem.Allocator, origin: []const u8, name: []const u8) frontend.Error!?[]const u8 {
        const source: *SourceLoader = @ptrCast(@alignCast(context));
        if (!valid(name)) return null;
        const extension = std.fs.path.extension(name);
        const explicit = std.mem.eql(u8, extension, ".cup");
        if (!explicit and extension.len != 0) return null;
        if (source.loaded) |loaded| if (try source.homeName(a, origin, name)) |found| {
            try loaded.append(a, found);
            return try std.fmt.allocPrint(a, "{s}/lib/{s}.cup", .{ source.home, found });
        };
        const filename = if (explicit) name else try std.mem.concat(a, u8, &.{ name, ".cup" });
        if (std.fs.path.isAbsolute(filename)) {
            const path = try std.fs.path.resolve(a, &.{filename});
            return if (source.exists(path)) path else null;
        }
        if (try source.search(a, origin, filename)) |path| return path;
        if (!plain(name)) return null;
        if (explicit) {
            const path = try std.fs.path.join(a, &.{ source.home, "lib", filename });
            return if (source.exists(path)) source.real(a, path) else null;
        }
        // A `.pn` of the home's `cups/` is the home's, however it is found.
        if (try source.search(a, origin, try std.mem.concat(a, u8, &.{ name, ".pn" }))) |found|
            if (!std.mem.eql(u8, std.fs.path.dirname(found) orelse "", source.cups)) return null;
        return if (try source.homeCup(a, name)) |path| source.real(a, path) else null;
    }

    /// The cup of the home that `load name` in `origin` takes, if it takes
    /// one: `name` is extensionless or ends in `.cup`.
    fn homeName(source: *SourceLoader, a: std.mem.Allocator, origin: []const u8, name: []const u8) frontend.Error!?[]const u8 {
        if (!plain(name)) return null;
        const explicit = std.mem.eql(u8, std.fs.path.extension(name), ".cup");
        const stem = if (explicit) name[0 .. name.len - ".cup".len] else name;
        if (try source.search(a, origin, try std.mem.concat(a, u8, &.{ stem, ".cup" })) != null) return null;
        if (!explicit) if (try source.search(a, origin, try std.mem.concat(a, u8, &.{ stem, ".pn" }))) |found|
            if (!std.mem.eql(u8, std.fs.path.dirname(found) orelse "", source.cups)) return null;
        return if (try source.homeSource(a, stem) != null) try a.dupe(u8, stem) else null;
    }

    /// The first file called `filename` upward from `origin`, or in the start
    /// folder.
    fn search(source: *SourceLoader, a: std.mem.Allocator, origin: []const u8, filename: []const u8) frontend.Error!?[]const u8 {
        const current = try std.fs.path.resolve(a, &.{ source.root, origin });
        var directory = std.fs.path.dirname(current);
        while (directory) |dir| : (directory = std.fs.path.dirname(dir)) {
            const path = try std.fs.path.resolve(a, &.{ dir, filename });
            if (source.exists(path)) return path;
        }
        const fallback = try std.fs.path.resolve(a, &.{ source.root, filename });
        return if (source.exists(fallback)) fallback else null;
    }

    fn homeSource(source: *SourceLoader, a: std.mem.Allocator, name: []const u8) frontend.Error!?HomeSource {
        const path = home.source(a, source.io, source.home, name) catch return error.OutOfMemory;
        const found = path orelse return null;
        return .{ .path = found, .zig = std.mem.endsWith(u8, found, ".zig") };
    }

    /// The real path of a cup of `lib/`: the runtime knows a compiled cup by
    /// its path, and a cup of `lib/` names its neighbours by theirs.
    fn real(source: *SourceLoader, a: std.mem.Allocator, path: []const u8) []const u8 {
        return std.Io.Dir.cwd().realPathFileAlloc(source.io, path, a) catch path;
    }

    /// `lib/NAME.cup` when it is to be loaded: when it is current or has no
    /// source, and for a Zig source, which cannot be interpreted, whenever it
    /// exists.
    fn homeCup(source: *SourceLoader, a: std.mem.Allocator, name: []const u8) frontend.Error!?[]const u8 {
        const path = try std.fs.path.join(a, &.{ source.home, "lib", try std.mem.concat(a, u8, &.{ name, ".cup" }) });
        const made_from = try source.homeSource(a, name) orelse return if (source.exists(path)) path else null;
        if (source.standalone) return null;
        const bytes = try source.bytesOf(a, path, 256 * 1024 * 1024) orelse return null;
        const info = try cup_library.parse(a, bytes);
        const sound = if (info) |found| found.intact and found.kind == .compiled and
            found.abi == @as(u32, @bitCast(runtime.abi_token)) and found.layout == host_api.layout else false;
        const up_to_date = sound and try source.unchanged(a, made_from.path, info.?.inputs);
        if (up_to_date) return path;
        if (!made_from.zig) return null;
        // What is wrong with an unsound file, loading it says.
        if (sound and !source.warned.contains(path)) {
            try source.warned.put(source.a, try source.a.dupe(u8, path), {});
            std.debug.print("grappa: warning: {s} is older than {s}; run make in {s}\n", .{ path, made_from.path, source.home });
        }
        return path;
    }

    /// Whether every input of a cup built from `root_source` is as it was.
    fn unchanged(source: *SourceLoader, a: std.mem.Allocator, root_source: []const u8, inputs: []const cup_library.Input) frontend.Error!bool {
        const cwd = std.Io.Dir.cwd();
        const folder = std.fs.path.dirname(root_source).?;
        const base: []const u8 = cwd.realPathFileAlloc(source.io, folder, a) catch folder;
        for (inputs) |input| {
            const path = try std.fs.path.resolve(a, &.{ base, input.path });
            const bytes = try source.bytesOf(a, path, 256 * 1024 * 1024) orelse return false;
            if (std.hash.Wyhash.hash(0, bytes) != input.hash) return false;
        }
        return true;
    }

    fn extensionSource(context: *anyopaque, a: std.mem.Allocator, name: []const u8) frontend.Error!?frontend.Source {
        const source: *SourceLoader = @ptrCast(@alignCast(context));
        if (!source.standalone or !plain(name) or std.fs.path.extension(name).len != 0) return null;
        const found = try source.homeSource(a, name) orelse return null;
        return if (found.zig) source.read(a, found.path) else null;
    }

    fn missing(context: *anyopaque, a: std.mem.Allocator, name: []const u8) frontend.Error!?[]const u8 {
        const source: *SourceLoader = @ptrCast(@alignCast(context));
        if (source.standalone or !plain(name) or std.fs.path.extension(name).len != 0) return null;
        const found = try source.homeSource(a, name) orelse return null;
        if (!found.zig) return null;
        return try std.fmt.allocPrint(a, "cup '{s}' is not compiled: {s}; run make in {s}", .{ name, found.path, source.home });
    }

    /// Check that a file exists without reading it.
    fn exists(source: *SourceLoader, path: []const u8) bool {
        const file = std.Io.Dir.cwd().openFile(source.io, path, .{}) catch return false;
        file.close(source.io);
        return true;
    }

    fn bytesOf(source: *SourceLoader, a: std.mem.Allocator, path: []const u8, limit: usize) frontend.Error!?[]const u8 {
        return std.Io.Dir.cwd().readFileAlloc(source.io, path, a, .limited(limit)) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return null,
        };
    }

    fn read(source: *SourceLoader, a: std.mem.Allocator, path: []const u8) frontend.Error!?frontend.Source {
        const data = try source.bytesOf(a, path, 16 * 1024 * 1024) orelse return null;
        const folder = std.fs.path.dirname(path) orelse "";
        return .{ .path = path, .text = data, .home = std.mem.eql(u8, folder, source.cups) };
    }
};

fn exitStatus(term: std.process.Child.Term) u8 {
    return switch (term) {
        .exited => |code| code,
        .signal => |signal| 128 +| @as(u8, @truncate(@backingInt(signal))),
        else => 1,
    };
}
