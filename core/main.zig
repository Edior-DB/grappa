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
const install = @import("install.zig");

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
    \\       grappa install [--user] [--yes] [--address ADDRESS] [--as NAME] [WHAT...]
    \\       grappa list [--user]
    \\       grappa remove [--user] NAME...
    \\       grappa update [--user] [--yes] [NAME...]
    \\
    \\With no arguments at a terminal, and as `repl`, grappa reads and runs
    \\entries one at a time.
    \\
    \\With no file NAME here, `grappa NAME` runs bin/grappa-NAME of Grappa's home.
    \\
    \\install puts cups in cups/ of the project, the nearest folder upward with a
    \\cups.lock, else this one. WHAT is NAME[@REF] of the collection at --address
    \\or GRAPPA_CUPS, ADDRESS[@REF]#NAME, or a .pn or .zig file; without WHAT,
    \\install restores what cups.lock lists. An installed cup is not sandboxed.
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
    \\  --user         install, list, remove, update: the user's cups, not a project's
    \\  --yes          install, update: do not ask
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
    if (args.len > 1) if (std.meta.stringToEnum(install.Command, args[1])) |command|
        return manage(a, io, init, command, args[2..]);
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
    var source_loader = try SourceLoader.init(a, io, init.environ_map, home_folder);
    source_loader.standalone = mode == .check or (!shared and (mode == .build or mode == .emit));
    const loader = source_loader.loader();
    if (mode == .run or mode == .check) {
        var interpreter_arena = std.heap.ArenaAllocator.init(std.heap.c_allocator);
        defer interpreter_arena.deinit();
        var state: interpreter.State = .{ .a = interpreter_arena.allocator(), .loader = loader, .check_literals = mode == .check };
        const code = state.prepare(path, tree, &diagnostic) catch |err| return report(path, err, diagnostic);
        if (mode == .check) {
            for (state.warnings) |warning| {
                const place = .{ warning.path, warning.loc.line, warning.loc.column, warning.name };
                if (!warning.unanswered) {
                    std.debug.print("{s}:{d}:{d}: warning: '{s}' is a local variable; did you mean {s}({s})?\n", place ++ .{ warning.message, warning.name });
                } else if (warning.near) |near| {
                    std.debug.print("{s}:{d}:{d}: warning: nothing answers '{s}'; did you mean '{s}'?\n", place ++ .{near});
                } else std.debug.print("{s}:{d}:{d}: warning: nothing answers '{s}'\n", place);
            }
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
        inline for (supplied_modules) |module| {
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

/// `install`, `list`, `remove` and `update`: the arguments after the command.
fn manage(a: std.mem.Allocator, io: std.Io, init: std.process.Init, command: install.Command, args: []const [:0]const u8) !u8 {
    var options: install.Options = .{ .command = command };
    var words: std.ArrayList([]const u8) = .empty;
    const same = std.mem.eql;
    var cursor: usize = 0;
    var plain = false;
    while (cursor < args.len) : (cursor += 1) {
        const word: []const u8 = args[cursor];
        if (plain or word.len == 0 or word[0] != '-') {
            try words.append(a, word);
        } else if (same(u8, word, "--")) {
            plain = true;
        } else if (same(u8, word, "-h") or same(u8, word, "--help")) {
            try terminal.writeAll(1, usage);
            return 0;
        } else if (same(u8, word, "--user")) {
            options.user = true;
        } else if (same(u8, word, "--yes") and (command == .install or command == .update)) {
            options.yes = true;
        } else if (command == .install and (same(u8, word, "--address") or same(u8, word, "--as"))) {
            cursor += 1;
            if (cursor >= args.len) return invalid("missing option argument");
            if (same(u8, word, "--as")) options.as = args[cursor] else options.address = args[cursor];
        } else return invalid("unknown option");
    }
    options.words = words.items;
    if (command == .list and words.items.len != 0) return invalid("list takes no names");
    if (command == .remove and words.items.len == 0) return invalid("remove needs a name");
    if (options.as != null and words.items.len != 1) return invalid("--as needs exactly one cup to install");
    if (options.address != null and words.items.len == 0) return invalid("--address needs a cup to install");
    const home_folder = try home.require(a, io, init.environ_map) orelse return 1;
    return install.run(a, io, init.environ_map, home_folder, options);
}

fn homeCups(a: std.mem.Allocator, io: std.Io, variables: *const std.process.Environ.Map) !u8 {
    const home_folder = try home.require(a, io, variables) orelse return 1;
    var source_loader = try SourceLoader.init(a, io, variables, home_folder);
    source_loader.root = home_folder;
    var loaded: std.ArrayList([]const u8) = .empty;
    source_loader.loaded = &loaded;
    return cups_build.run(a, io, variables, home_folder, source_loader.loader(), &loaded);
}

fn interact(a: std.mem.Allocator, io: std.Io, environment: std.process.Environ, variables: *const std.process.Environ.Map) !u8 {
    const home_folder = try home.require(a, io, variables) orelse return 1;
    var source_loader = try SourceLoader.init(a, io, variables, home_folder);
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
/// the start folder; for a plain name that neither has, in the `cups/` of
/// those folders, in Grappa's home and in the user's cups, in that order.
/// The modules of the runtime that a build puts beside a cup's Zig source.
const supplied_modules = [_][]const u8{ "runtime.zig", "cli.zig", "terminal.zig" };

const SourceLoader = struct {
    a: std.mem.Allocator,
    io: std.Io,
    root: []const u8,
    home: []const u8,
    /// `cups/` in the home.
    cups: []const u8,
    /// The user's data folder for Grappa, resolved.
    data: ?[]const u8,
    /// `build` and `emit`, whose program must not depend on a compiled cup
    /// that has a source, and `check`, which reads sources.
    standalone: bool = false,
    /// The compiled cups already reported as older than their source.
    warned: std.StringHashMapUnmanaged(void) = .empty,
    /// Set to order the builds of the home's cups: the name of each home cup
    /// asked for is added here, and its load is left to the library.
    loaded: ?*std.ArrayList([]const u8) = null,

    /// What answers a name.
    const Hit = union(enum) {
        /// A file, by the rules of a project's own.
        file: []const u8,
        /// The cup `name` of the home or of an installed-cups folder.
        cup: struct { set: home.Cups, name: []const u8, at_home: bool = false },
    };

    fn init(a: std.mem.Allocator, io: std.Io, environment: *const std.process.Environ.Map, home_folder: []const u8) !SourceLoader {
        const root = try std.process.currentPathAlloc(io, a);
        const data: ?[]const u8 = if (try home.data(a, environment)) |given| try std.fs.path.resolve(a, &.{ root, given }) else null;
        return .{ .a = a, .io = io, .root = root, .home = home_folder, .cups = try std.fs.path.join(a, &.{ home_folder, "cups" }), .data = data };
    }

    fn loader(source: *SourceLoader) frontend.Loader {
        return .{ .context = source, .load = load, .cup = resolveCup, .ext = extensionSource, .missing = missing, .behind = behind };
    }

    fn valid(name: []const u8) bool {
        return name.len != 0 and std.mem.indexOfScalar(u8, name, 0) == null;
    }

    /// Whether the folders of cups may be asked for `name`.
    fn plain(name: []const u8) bool {
        return valid(name) and std.mem.indexOfScalar(u8, name, '/') == null;
    }

    /// The installed cups that `folder` holds, if it is such a folder.
    fn installed(source: *SourceLoader, a: std.mem.Allocator, folder: []const u8) frontend.Error!?home.Cups {
        if (std.mem.eql(u8, folder, source.cups)) return null;
        return home.installed(a, source.io, folder, source.data) catch return error.OutOfMemory;
    }

    /// What `load name` in `origin` takes. `name` is extensionless, or ends in
    /// `.cup` or `.pn` to ask for exactly such a file.
    fn find(source: *SourceLoader, a: std.mem.Allocator, origin: []const u8, name: []const u8) frontend.Error!?Hit {
        if (!valid(name)) return null;
        const extension = std.fs.path.extension(name);
        const exact = extension.len != 0;
        if (exact and !std.mem.eql(u8, extension, ".cup") and !std.mem.eql(u8, extension, ".pn")) return null;
        const suffixes: []const []const u8 = if (exact) &.{""} else &.{ ".cup", ".pn" };
        if (std.fs.path.isAbsolute(name)) {
            for (suffixes) |suffix| {
                const path = try std.fs.path.resolve(a, &.{try std.mem.concat(a, u8, &.{ name, suffix })});
                if (source.exists(path)) return try source.found(a, path, exact, true);
            }
            return null;
        }
        for (suffixes) |suffix| {
            const filename = try std.mem.concat(a, u8, &.{ name, suffix });
            if (try source.search(a, origin, filename)) |path| return try source.found(a, path, exact, !plain(name));
        }
        if (!plain(name)) return null;
        if (try source.projectCups(a, origin, name, exact)) |hit| return hit;
        const stem = if (exact) std.fs.path.stem(name) else name;
        const own = try home.ofHome(a, source.home);
        if (exact) {
            const path = if (std.mem.eql(u8, extension, ".cup")) try own.library(a, stem) else try std.fs.path.join(a, &.{ source.cups, name });
            if (source.exists(path)) return .{ .file = path };
        } else if (try source.sourceOf(a, own, stem) != null or source.exists(try own.library(a, stem)))
            return .{ .cup = .{ .set = own, .name = stem, .at_home = true } };
        const data = source.data orelse return null;
        const folder = try std.fs.path.join(a, &.{ data, "cups" });
        const users = try source.installed(a, folder) orelse return null;
        if (exact) {
            const path = try std.fs.path.join(a, &.{ folder, name });
            return if (source.exists(path)) .{ .file = path } else null;
        }
        if (try source.sourceOf(a, users, stem) == null and !source.exists(try users.library(a, stem))) return null;
        return .{ .cup = .{ .set = users, .name = stem } };
    }

    /// A file that the search upward found. Inside an installed-cups folder an
    /// extensionless name stands for the cup there; a name with `/` does not.
    fn found(source: *SourceLoader, a: std.mem.Allocator, path: []const u8, exact: bool, slashed: bool) frontend.Error!Hit {
        if (!exact and !slashed) {
            const folder = std.fs.path.dirname(path) orelse "";
            const name = std.fs.path.stem(path);
            if (try source.installed(a, folder)) |set| return .{ .cup = .{ .set = set, .name = name } };
            if (std.mem.eql(u8, folder, source.cups) and std.mem.endsWith(u8, path, ".pn"))
                return .{ .cup = .{ .set = try home.ofHome(a, source.home), .name = name, .at_home = true } };
        }
        return .{ .file = path };
    }

    /// The `cups/` of each folder upward from `origin`, then of the start
    /// folder; the home's is left to the home.
    fn projectCups(source: *SourceLoader, a: std.mem.Allocator, origin: []const u8, name: []const u8, exact: bool) frontend.Error!?Hit {
        const current = try std.fs.path.resolve(a, &.{ source.root, origin });
        var directory = std.fs.path.dirname(current);
        var last = false;
        while (true) {
            const dir = directory orelse blk: {
                last = true;
                break :blk source.root;
            };
            const folder = try std.fs.path.join(a, &.{ dir, "cups" });
            if (!std.mem.eql(u8, folder, source.cups) and home.exists(source.io, folder)) {
                const set = try source.installed(a, folder);
                if (exact) {
                    const path = try std.fs.path.join(a, &.{ folder, name });
                    if (source.exists(path)) return .{ .file = path };
                } else if (set) |cups| {
                    if (try source.sourceOf(a, cups, name) != null or source.exists(try cups.library(a, name)))
                        return .{ .cup = .{ .set = cups, .name = name } };
                } else for ([_][]const u8{ ".cup", ".pn" }) |suffix| {
                    const path = try std.fs.path.join(a, &.{ folder, try std.mem.concat(a, u8, &.{ name, suffix }) });
                    if (source.exists(path)) return .{ .file = path };
                }
            }
            if (last) return null;
            directory = std.fs.path.dirname(dir);
        }
    }

    fn load(context: *anyopaque, a: std.mem.Allocator, origin: []const u8, name: []const u8) frontend.Error!?frontend.Source {
        const source: *SourceLoader = @ptrCast(@alignCast(context));
        const extension = std.fs.path.extension(name);
        if (extension.len != 0 and !std.mem.eql(u8, extension, ".pn")) return null;
        const hit = try source.find(a, origin, name) orelse return null;
        switch (hit) {
            .file => |path| {
                if (!std.mem.endsWith(u8, path, ".pn")) return null;
                var result = try source.read(a, path) orelse return null;
                // `NAME.pn` of an installed cup is that cup.
                if (plain(name) and try source.installed(a, std.fs.path.dirname(path) orelse "") != null) result.cup = true;
                return result;
            },
            .cup => |cup| {
                const path = try source.sourceOf(a, cup.set, cup.name) orelse return null;
                if (!std.mem.endsWith(u8, path, ".pn")) return null;
                var result = try source.read(a, path) orelse return null;
                result.cup = true;
                return result;
            },
        }
    }

    /// Resolve a compiled cup: an explicit `.cup` name (or an extensionless
    /// one that a project's `.cup` answers) loads exactly that file; a cup of
    /// the home or an installed one only when `compiledOf` takes it.
    fn resolveCup(context: *anyopaque, a: std.mem.Allocator, origin: []const u8, name: []const u8) frontend.Error!?[]const u8 {
        const source: *SourceLoader = @ptrCast(@alignCast(context));
        const extension = std.fs.path.extension(name);
        const explicit = std.mem.eql(u8, extension, ".cup");
        if (!explicit and extension.len != 0) return null;
        if (source.loaded) |loaded| if (try source.homeName(a, origin, name)) |found_name| {
            try loaded.append(a, found_name);
            return try (try home.ofHome(a, source.home)).library(a, found_name);
        };
        const hit = try source.find(a, origin, name) orelse return null;
        switch (hit) {
            .file => |path| {
                if (!std.mem.endsWith(u8, path, ".cup")) return null;
                // The runtime knows a compiled cup by its path: one of the
                // home or an installed one has a single path, the real one.
                const folder = std.fs.path.dirname(path) orelse "";
                const lib = try std.fs.path.join(a, &.{ source.home, "lib" });
                const shared_path = std.mem.eql(u8, folder, lib) or try source.installed(a, folder) != null;
                return if (shared_path) source.real(a, path) else path;
            },
            .cup => |cup| return if (try source.compiledOf(a, cup.set, cup.name)) |path| source.real(a, path) else null,
        }
    }

    /// The cup of the home that `load name` in `origin` takes, if it takes
    /// one: `name` is extensionless or ends in `.cup`.
    fn homeName(source: *SourceLoader, a: std.mem.Allocator, origin: []const u8, name: []const u8) frontend.Error!?[]const u8 {
        if (!plain(name)) return null;
        const own = try home.ofHome(a, source.home);
        const explicit = std.mem.eql(u8, std.fs.path.extension(name), ".cup");
        const stem = if (explicit) name[0 .. name.len - ".cup".len] else name;
        if (explicit) {
            if (try source.search(a, origin, name) != null or try source.projectCups(a, origin, name, true) != null) return null;
        } else {
            const hit = try source.find(a, origin, name) orelse return null;
            if (hit != .cup or !hit.cup.at_home) return null;
        }
        return if (try source.sourceOf(a, own, stem) != null) try a.dupe(u8, stem) else null;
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

    fn sourceOf(source: *SourceLoader, a: std.mem.Allocator, set: home.Cups, name: []const u8) frontend.Error!?[]const u8 {
        return set.source(a, source.io, name) catch return error.OutOfMemory;
    }

    /// The real path of a cup: a cup of `lib/` names its neighbours by theirs.
    fn real(source: *SourceLoader, a: std.mem.Allocator, path: []const u8) []const u8 {
        return std.Io.Dir.cwd().realPathFileAlloc(source.io, path, a) catch path;
    }

    /// The library of `name` when it is to be loaded: when it is current or
    /// has no source, and for a Zig source, which cannot be interpreted,
    /// whenever it exists.
    fn compiledOf(source: *SourceLoader, a: std.mem.Allocator, set: home.Cups, name: []const u8) frontend.Error!?[]const u8 {
        const path = try set.library(a, name);
        const made_from = try source.sourceOf(a, set, name) orelse return if (source.exists(path)) path else null;
        if (source.standalone) return null;
        const state = home.built(a, source.io, path, made_from) catch return error.OutOfMemory;
        if (state == .missing) return null;
        if (state == .current) return path;
        if (!std.mem.endsWith(u8, made_from, ".zig")) return null;
        // What is wrong with an unsound file, loading it says.
        if (state == .old and !source.warned.contains(path)) {
            try source.warned.put(source.a, try source.a.dupe(u8, path), {});
            std.debug.print("grappa: warning: {s} is older than {s}; {s}\n", .{ path, made_from, set.advice });
        }
        return path;
    }

    /// The Zig source that answers an extensionless `name`, and its set.
    fn zigCup(source: *SourceLoader, a: std.mem.Allocator, origin: []const u8, name: []const u8) frontend.Error!?struct { path: []const u8, set: home.Cups } {
        if (!plain(name) or std.fs.path.extension(name).len != 0) return null;
        const hit = try source.find(a, origin, name) orelse return null;
        if (hit != .cup) return null;
        const path = try source.sourceOf(a, hit.cup.set, hit.cup.name) orelse return null;
        return if (std.mem.endsWith(u8, path, ".zig")) .{ .path = path, .set = hit.cup.set } else null;
    }

    fn extensionSource(context: *anyopaque, a: std.mem.Allocator, origin: []const u8, name: []const u8) frontend.Error!?frontend.Source {
        const source: *SourceLoader = @ptrCast(@alignCast(context));
        if (!source.standalone) return null;
        const cup = try source.zigCup(a, origin, name) orelse return null;
        return source.read(a, cup.path);
    }

    fn missing(context: *anyopaque, a: std.mem.Allocator, origin: []const u8, name: []const u8) frontend.Error!?[]const u8 {
        const source: *SourceLoader = @ptrCast(@alignCast(context));
        if (source.standalone) return null;
        const cup = try source.zigCup(a, origin, name) orelse return null;
        return try std.fmt.allocPrint(a, "cup '{s}' is not compiled: {s}; {s}", .{ name, cup.path, cup.set.advice });
    }

    /// Beside the compiled cup, or for one of the home's `lib/` in the home,
    /// its Grappa source or its Zig source; without a library, the Zig cup
    /// that `name` takes. The library itself is not opened.
    fn behind(context: *anyopaque, a: std.mem.Allocator, origin: []const u8, name: []const u8, library: ?[]const u8) frontend.Error!frontend.Behind {
        const source: *SourceLoader = @ptrCast(@alignCast(context));
        const path = if (library) |path| try source.madeFrom(a, path) orelse return .unseen else blk: {
            const cup = try source.zigCup(a, origin, name) orelse return .unseen;
            break :blk cup.path;
        };
        if (std.mem.endsWith(u8, path, ".zig")) return source.zigSources(a, path);
        var result = try source.read(a, path) orelse return .unseen;
        result.cup = true;
        return .{ .grappa = result };
    }

    /// The source of the library at `path`.
    fn madeFrom(source: *SourceLoader, a: std.mem.Allocator, path: []const u8) frontend.Error!?[]const u8 {
        const folder = std.fs.path.dirname(path) orelse "";
        const stem = std.fs.path.stem(path);
        for ([_][]const u8{ ".pn", ".zig" }) |suffix| {
            const beside = try std.fs.path.join(a, &.{ folder, try std.mem.concat(a, u8, &.{ stem, suffix }) });
            if (source.exists(beside)) return beside;
        }
        const own = try home.ofHome(a, source.home);
        const lib = source.real(a, try std.fs.path.join(a, &.{ source.home, own.lib }));
        return if (std.mem.eql(u8, folder, lib)) try source.sourceOf(a, own, stem) else null;
    }

    fn isSupplied(module: []const u8) bool {
        for (supplied_modules) |name| if (std.mem.eql(u8, module, name)) return true;
        return false;
    }

    /// The Zig source at `root` and the files it imports by a relative path,
    /// each once, except the modules of the runtime.
    fn zigSources(source: *SourceLoader, a: std.mem.Allocator, root: []const u8) frontend.Error!frontend.Behind {
        var paths: std.ArrayList([]const u8) = .empty;
        var texts: std.ArrayList([]const u8) = .empty;
        try paths.append(a, try std.fs.path.resolve(a, &.{ source.root, root }));
        var next: usize = 0;
        while (next < paths.items.len) : (next += 1) {
            const data = try source.bytesOf(a, paths.items[next], 16 * 1024 * 1024) orelse return .unseen;
            try texts.append(a, data);
            var tokens = std.zig.Tokenizer.init(try a.dupeSentinel(u8, data, 0));
            var token = tokens.next();
            while (token.tag != .eof) : (token = tokens.next()) {
                if (token.tag != .builtin or !std.mem.eql(u8, tokens.buffer[token.loc.start..token.loc.end], "@import")) continue;
                if (tokens.next().tag != .l_paren) continue;
                const literal = tokens.next();
                if (literal.tag != .string_literal) continue;
                const imported = tokens.buffer[literal.loc.start + 1 .. literal.loc.end - 1];
                if (!std.mem.endsWith(u8, imported, ".zig") or isSupplied(imported) or std.fs.path.isAbsolute(imported)) continue;
                const path = try std.fs.path.resolve(a, &.{ std.fs.path.dirname(paths.items[next]).?, imported });
                for (paths.items) |other| {
                    if (std.mem.eql(u8, other, path)) break;
                } else try paths.append(a, path);
            }
        }
        return .{ .zig = texts.items };
    }

    /// Check that a file exists without reading it.
    fn exists(source: *SourceLoader, path: []const u8) bool {
        const cwd = std.Io.Dir.cwd();
        const found_file = cwd.statFile(source.io, path, .{}) catch return false;
        if (found_file.kind == .directory) return false;
        cwd.access(source.io, path, .{ .read = true }) catch return false;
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
        return .{ .path = path, .text = data, .cup = std.mem.eql(u8, folder, source.cups) };
    }
};

fn exitStatus(term: std.process.Child.Term) u8 {
    return switch (term) {
        .exited => |code| code,
        .signal => |signal| 128 +| @as(u8, @truncate(@backingInt(signal))),
        else => 1,
    };
}
