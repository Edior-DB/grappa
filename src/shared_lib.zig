//! `libgrappa.so`: the runtime of `build --shared` programs.
const std = @import("std");
const core = @import("runtime.zig");
const api = @import("host_api.zig");
const host = @import("host.zig");

/// The stack Zig's start code would ask for in a standalone executable.
const stack_size = 16 * 1024 * 1024;

/// What Zig's start code and `rt.entry` do for a standalone program. The C
/// start code has done TLS, relocation and constructors.
export fn grappa_main(program: *const api.Program, argc: c_int, argv: [*][*:0]u8, envp: [*:null]?[*:0]u8) c_int {
    // Checked first: nothing else of `program` means the same across versions.
    if (program.abi != core.abi_token or program.layout != api.layout) {
        std.debug.print("grappa: this program was built for another version of libgrappa.so; rebuild it with `grappa build --shared`\n", .{});
        return 1;
    }
    if (std.posix.getrlimit(.STACK)) |limits| {
        const wanted = @min(stack_size, limits.max);
        if (wanted > limits.cur) std.posix.setrlimit(.STACK, .{ .cur = wanted, .max = limits.max }) catch {};
    } else |_| {}
    var count: usize = 0;
    while (envp[count] != null) count += 1;
    const block: std.process.Environ.Block = .{ .slice = envp[0..count :null] };
    if (std.Options.debug_threaded_io) |t| {
        if (@sizeOf(std.Io.Threaded.Argv0) != 0) t.argv0.value = argv[0];
        t.environ = .{ .process_environ = .{ .block = block } };
        t.environ_initialized = block.isEmpty();
    }
    std.Thread.maybeAttachSignalStack();
    std.debug.maybeEnableSegfaultHandler();
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const cups = (host.attach(arena.allocator(), program) catch return 1) orelse return 1;
    const args: std.process.Args = .{ .vector = @ptrCast(argv[0..@intCast(argc)]) };
    return core.entryCode(.{ .args = args, .environ = .{ .block = block } }, .{ .external = program.body }, program.source[0..program.source_len], cups);
}
