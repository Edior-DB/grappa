//! `terminal.zig` as an extension sees it under `run-native`. Writing and
//! reading keep no state, so they are compiled in; a terminal session is the
//! host's alone.
const host = @import("host/terminal.zig");

pub const writeAll = host.writeAll;
pub const readLine = host.readLine;
pub const Key = host.Key;
pub const Event = host.Event;
pub const Session = host.Session;

pub const run = @compileError("terminal.run is not available to an extension under run-native or --shared; use grappa build");

comptime {
    for (@typeInfo(host).@"struct".decl_names) |name| {
        if (!@hasDecl(@This(), name)) @compileError("hosted/terminal.zig lacks " ++ name);
    }
}
