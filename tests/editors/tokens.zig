//! Prints the tokens of Grappa files as Grappa's own lexer sees them, for
//! tests/editors.py. One `F path` line per file, then `kind start end` byte
//! ranges. Comments leave no token, so they are read off the gaps between
//! tokens: the lexer skips whitespace and `#` to the end of the line only.
const std = @import("std");
const frontend = @import("frontend");

pub fn main(init: std.process.Init) !void {
    const a = init.arena.allocator();
    var args = init.minimal.args.iterate();
    _ = args.next();
    var buffer: [65536]u8 = undefined;
    var file = std.Io.File.stdout().writer(init.io, &buffer);
    const out = &file.interface;
    while (args.next()) |path| {
        const source = try std.Io.Dir.cwd().readFileAlloc(init.io, path, a, .limited(16 * 1024 * 1024));
        try out.print("F {s}\n", .{path});
        var diagnostic: frontend.Diagnostic = .{};
        const tokens = frontend.tokenize(a, source, &diagnostic) catch {
            try out.print("E {s}\n", .{diagnostic.message});
            continue;
        };
        var last: usize = 0;
        for (tokens) |token| {
            var i = last;
            while (i < token.start) : (i += 1) {
                if (source[i] != '#') continue;
                const start = i;
                while (i < token.start and source[i] != '\n' and source[i] != '\r') i += 1;
                try out.print("comment {d} {d}\n", .{ start, i });
            }
            if (token.kind != .end and token.kind != .newline)
                try out.print("{s} {d} {d}\n", .{ @tagName(token.kind), token.start, token.end });
            last = token.end;
        }
    }
    try out.flush();
}
