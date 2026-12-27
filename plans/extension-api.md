# Extension API for cups

Status: **adopted**, 14 Dec 2026 — implemented after source cups
(remediation P4/P5, all green). One ABI, two producers: a compiled cup
and a hand-written Zig extension module are *the same thing*.
Companion specs: [binding.md](binding.md),
[message-resolution.md](message-resolution.md),
[binder.md](binder.md); module semantics in [cups.md](cups.md).

Mechanics verified by probe on Zig 0.17.1 (Linux, x86_64):

- `zig build-lib` **requires `-dynamic`** to emit a shared object;
  without it the output is an `ar` archive despite a `.so` name. PIC is
  enabled automatically.
- Only **`export fn`** lands in `.dynsym` (a `pub fn` with
  `callconv(.c)` is not exported); symbol names pass through unchanged
  (no underscore, no suffix).
- `std.DynLib` is unusable for the loader: it hardcodes `RTLD_LAZY`
  and collapses every `dlopen` failure to `error.FileNotFound`. The
  loader uses raw `std.c.dlopen`/`dlsym`/`dlerror` with
  `RTLD_NOW | RTLD_LOCAL` (`.{ .NOW = true }` in Zig's packed struct;
  `RTLD_LOCAL` is the implicit zero). Zig's shared libraries carry
  `BIND_NOW`/`DF_1_NOW`, so resolution is eager regardless.
- Cups link the same libraries as programs (`-lc -lncursesw -ltinfo`):
  the dynamic loader dedups `libncursesw` by soname, so nothing is
  left unresolved at build time and no `-fallow-shlib-undefined` is
  needed. The cup's compiled copy of `terminal.zig` module state is
  benign: `Session.cancelled()` reads the host session object's
  `stopped` field (cancellation crosses the boundary through the
  host `*terminal.Session` in `ctx.ui`), and a cup never runs
  `terminal.run`, which is the only reader of the module-global
  `interrupted`.

## 1. The idea

A `.cup` is an ELF shared object exporting exactly two symbols:

```zig
pub export fn grappa_cup_abi() c_int;          // ABI token check
pub export fn grappa_cup_init(ctx: *rt.Context) c_int;  // 0 = ok
```

Two kinds of author produce that object:

1. **Grappa source**, compiled by `grappa build-cup foo.pn -o foo.cup`:
   the emitter's generated Zig (the same function shapes `emit` prints
   today) plus a generated `grappa_cup_init` that executes the cup's
   top-level scope.
2. **Hand-written Zig**, built directly by the author:
   `zig build-lib ext.zig -dynamic -lc … -femit-bin=foo.cup`, importing
   the runtime sources as its SDK. `grappa_cup_init` registers classes,
   methods, and closures written by hand against the runtime API.

The loader, cup scope, exports view, and message-resolution rules are
identical for both. The emitter is one producer of extension modules,
not a separate mechanism.

## 2. ABI v1: embedded runtime copy

For v1 the cup embeds its own copy of the runtime sources (the same
module set `src/main.zig` copies for generated programs) and receives
the host's `*rt.Context`. This works because runtime code is stateless —
all mutable state lives in `Context` — but it makes two identities
load-bearing, both pinned by matching sources:

- **Context/object layout.** Cup code allocates objects into the host
  context's object list; the host collector later destroys them by
  payload tag. Layouts must be identical, i.e. same runtime sources and
  same zig version.
- **Error identity.** `Failure!Value` unions must **not** cross the
  `dlopen` boundary. Zig assigns global error integer tags per
  compilation unit; verified on Zig 0.17.1, the host gives the shared
  `Failure` type `Runtime=34 OOM=26` while a separately compiled library
  gives `Runtime=2 OOM=1` for the same source type. Same sources do not
  make error tags match, so a raw Zig error union returned through a
  `Body` function pointer would be misread by the host. The dynamic
  `.cup` boundary therefore uses a `callconv(.c)` body/init ABI with an
  `extern` status code: `c_int` status enum `0 = ok, 1 = Runtime,
  2 = Cancelled, 3 = Io, 4 = OutOfMemory`, the result written into an
  out-pointer (or returned in a C-ABI struct), and `ctx.message` carrying
  the diagnostic. `init` itself already returns a plain `c_int` (§3).

Guard: `grappa_cup_abi()` returns an ABI token defined in `runtime.zig`
as a comptime hash over the embedded runtime source files and the zig
version, so a correctly built host and cup compute the same token iff
sources and toolchain match. The loader checks the token **before**
`init` and refuses with an actionable diagnostic naming both tokens and
the remedy (rebuild the cup with this `grappa` build), e.g.:

```
cup 'foo.cup' was built for a different Grappa ABI (expected 9f3ac217, got 41bd08e2); rebuild it with this Grappa version
```

Hand-written extensions get the token for free by exporting
`grappa_cup_abi` returning `rt.abi_token`. Cross-toolchain ABI (cups
built with a different zig than the host) is explicitly **not** v1; see
§8 for the trigger and sketch.

The earlier draft proposed omitting `-lncursesw -ltinfo` from `.cup`
builds to avoid duplicating `terminal.zig`'s module-level `interrupted`
state. The probe-verified mechanics above instead link cups with the same
libraries as programs (`-lc -lncursesw -ltinfo`): the duplication is
benign because a cup never runs `terminal.run` (the only reader of that
flag) and cancellation crosses through the host's `*terminal.Session` in
`ctx.ui`. Hand-written builds and `grappa build-cup` both include the
ncurses/terminfo libraries.

## 3. Registration contract

`init` runs under the loader with the cup's globals map active and the
cup pushed as the home scope (binding.md §7), exactly as if the cup's
top level were executing. Registration uses the same calls generated
code uses:

- `rt.define(ctx, ctx.lobby, "Name", value)` — defines a cup global.
  During `init` every such define is an **export** (default-all).
  Keeping a helper private means not defining it (keep it a plain Zig
  function, or a closure captured in an env/object field). `name` keys
  are stored by reference: they must be static strings, or use a helper
  that dups them (`installMethod` does), so an extension cannot create a
  dangling map key.
- `rt.define(ctx, class_value, "method", closure)` — installs a method.
- `rt.class(ctx, .nil, ctor_closure)` — new class parented to Object
  (any non-class parent means Object in current `rt.class`).
- `rt.makeClosure(ctx, .{ .external = body }, env, params)` — closure
  from a `callconv(.c)` external body (§2), or
  `rt.makeClosure(ctx, .{ .native = body }, env, params)` for a native
  `Body`; `rt.closure(ctx, body, env, params)` is the native shorthand.
  An extension that wants an explicit export list (the equivalent of a
  source cup's `export A, B`, used by generated inits) ends registration
  with `rt.cupRestrictExports(ctx, &.{ "A", "B" })`; without it, defined
  names are all exported.
- **Generated-init shape.** The loader owns the cup object, its fresh map,
  and its module record; `grappa_cup_init` only sets metadata and runs
  the unit. A `build-cup` source emits a `cupInit` that calls
  `rt.cupSetLocals(ctx, &.{ .{ .name = "x", .slot = N }, ... })` when
  the bound cup unit has top-level locals, runs the bound root function
  (`const result = try fn_0(ctx, null, ctx.lobby, &.{}); rt.discard(result);`),
  and finishes with `rt.cupRestrictExports(ctx, &.{ "A", "B", ... })`
  only when the source had an explicit `export` list (default-all needs
  no call). The wrapper translates failures with `rt.status(err)`, so
  `grappa_cup_init` returns the status enum and writes no record itself.

`init` returns `0` on success, nonzero on failure. On failure the
extension calls `ctx.fail("message")` first; the loader reads the
diagnostic from the context it owns and rethrows it as a normal load
failure at the `load` site. Signatures use `c_int` at the boundary so
no Zig error union crosses for `init` itself; body callbacks likewise
return the `c_int` status enum from §2 and write their result through an
out-pointer.

Static `--ext` bundling (single compilation unit, no `dlopen` ABI
boundary, §7) is the lowest-risk path for hand-written Zig
extensions: there the runtime `Failure!Value` unions are shared with the
host and may be used directly, and the extension exports a plain
`grappa_ext_register(ctx) rt.Failure!void` instead of C-ABI symbols.
Dynamic `.cup` always goes through the C-ABI error shim.

Load integration (shared runtime code, both modes): `dlopen` with
`RTLD_LOCAL | RTLD_NOW`, resolve the two symbols, check ABI, run `init`
under the cup scope, cache by resolved path, **never `dlclose`** (native
function pointers in live closures must stay valid for the process
lifetime). Name resolution prefers a sibling `<name>.cup` over
`<name>.pn` within each searched directory (cups.md); an explicit
`load "foo.cup"` or absolute path loads exactly that file — `SourceLoader`
and the emitter's literal-load path handle `.cup` in both modes. In
native mode, literal `load "x"` where `x.cup` exists resolves to the cup
at compile time and the generated code calls the same loader; computed
loads keep today's actionable unavailable-runtime error. In executables
built with `--ext`, a literal name in the static registry wins over both
file forms (§7).

## 4. Authoring contract (the obligations the emitter already follows)

- **Threading.** Extension code runs on the script (data) thread.
  `Context` is single-threaded: never touch it from a spawned thread,
  and never block indefinitely — loops must call `ctx.checkpoint()`
  (services GC and TUI cancellation; `error.Cancelled` is uncatchable
  by design). Long-running IO should go through the existing CLI /
  pipeline machinery, not ad-hoc blocking in extension code (v1).
- **GC rooting.** A `Value` held in a plain Zig local across any call
  that may allocate or checkpoint must be reachable from a GC root:
  the current frame's `self`/temps, an env slot, `rt.Roots`, arguments,
  or a registered object. The generated-code pattern (a `frame` from
  `Frame.prepare` with a temps array) is the reference; see §6.
- **Arguments.** External bodies receive already-bound positional values
  as `args_ptr[0..args_len]`; use the blessed helper
  `rt.argValue(args, index, default)`. Closures declared with
  `rt.Parameter` lists get the runtime's arity/optional handling, same as
  generated closures.
- **Errors.** Fail with `ctx.fail("…")` and translate `rt` errors into
  the `c_int` status enum at the boundary (§2); never
  `unreachable`/`@panic` on script-controlled input — a panic in native
  code aborts the host process. Validate argument counts/types first.
- **Keys.** String keys passed to `rt.define` / `rt.setPath` must be
  static, or duped through a helper such as `installMethod`; the runtime
  stores the slice, not a copy.
- **Symbols.** Export only the two ABI symbols; keep everything else
  private. `RTLD_LOCAL` plus name-based `dlsym` of just those two keeps
  collisions out of the host.
- **Trust.** A `.cup` is native code with the script's privileges —
  the same trust level as `shell`. This API is a correctness contract
  (GC, cancellation, diagnostics), not a sandbox.

## 5. API surface blessed for extension authors

Already `pub` in `runtime.zig` and sufficient for v1: `Context`,
`Value`, `Env`, `Frame.prepare`, `Roots`, `Body`, `ExternBody`,
`Parameter`, `Argument`, `Failure`, `closure`/`makeClosure`, `class`,
`define`, `object`, `list`, `push`, `put`, `at`, `getPath`, `setPath`,
`text`, `copyText`, `copyBytes`, `ownBytes`, `call`, `send`,
`hasMessage`, `unary`, `binary`, `arity`, `is`, `truth`, `equal`,
`recover`. Additions landed with the extension API:

- `rt.abi_token` (comptime hash, §2) and `grappa_cup_abi` re-export idiom.
- `rt.makeEnv(ctx, parent, locals)` — allocate a bare env for captured
  extension state (replaces the old `Frame.prepare` spelling).
- `rt.argValue(args, index, default)` — public accessor for already-bound
  positional arguments.
- `rt.cupSetLocals(ctx, locals)` — install the initializing cup's
  top-level local table; called by generated `build-cup` inits (§3).
- `rt.cupRestrictExports(ctx, names)` — explicit export list (§3).
- `rt.StaticCup` (`{ name: []const u8, register: *const fn (*Context) Failure!void }`),
  `rt.entryStatic(init, body, source, statics)`, and
  `rt.loadStaticCup(ctx, name)` — the static `--ext` path (§7); the
  extension module provides `pub fn grappa_ext_register(ctx: *rt.Context) rt.Failure!void`.
- `rt.installMethod(ctx, class_value, name, closure)` — installs a
  method with a duped name key (safe for non-static keys).

`Body` for dynamic `.cup` callbacks uses a C-ABI pointer/length signature
(`fn (ctx: *rt.Context, env: ?*rt.Env, self: *const rt.Value,
args_ptr: [*]const rt.Value, args_len: usize, out: *rt.Value) callconv(.c) c_int`,
since Zig slices and non-`extern` tagged unions cannot pass by value in
`callconv(.c)`). It returns the §2 status enum (translated via a small
helper `rt.status(err)` so `OutOfMemory`/`Cancelled` keep their codes)
and receives already-bound positional `rt.Value` arguments, not
`[]const rt.Argument`. `Argument` remains the parse-side name/value pair.

Everything else in the runtime (`Object.Payload` internals beyond what
these helpers cover, `builtin_names`, collector internals) is **not**
API: extensions must not depend on it, and refactors may break it
behind the ABI token.

`Kind` is currently private; authors parent classes with
`rt.class(ctx, .nil, …)` (Object) and define derived classes by passing
an existing class value as parent. If a future need appears (naming a
kind directly), add a blessed accessor then, not speculatively.

## 6. Worked example

The landed example is `examples/extensions/counter.zig` with its Grappa
driver `examples/extensions/driver.pn` (also exercised by
`tests/compatibility.py::test_compiled_cups`). Registration shape:

```zig
const rt = @import("runtime.zig");

pub export fn grappa_cup_abi() c_int { return @bitCast(rt.abi_token); }

pub export fn grappa_cup_init(ctx: *rt.Context) c_int {
    register(ctx) catch |err| return rt.status(err);
    return 0;
}

pub fn grappa_ext_register(ctx: *rt.Context) rt.Failure!void {
    return register(ctx);
}

fn register(ctx: *rt.Context) rt.Failure!void {
    const env = try rt.makeEnv(ctx, null, 0);
    const ctor = try rt.makeClosure(ctx, .{ .external = counterInit }, env, &.{
        .{ .name = "start", .optional = true, .default = .{ .integer = 0 }, .type_name = "" },
    });
    const counter = try rt.class(ctx, .nil, ctor);
    try rt.define(ctx, ctx.lobby, "Counter", counter);
    _ = try rt.installMethod(ctx, counter, "inc", try rt.makeClosure(ctx, .{ .external = incBody }, env, &.{}));
    _ = try rt.installMethod(ctx, counter, "get", try rt.makeClosure(ctx, .{ .external = getBody }, env, &.{}));
}

// Callbacks use the callconv(.c) status ABI (§2): the result goes through
// `out`, failures translate to the status enum via `rt.status(err)`, and
// `args_ptr[0..args_len]` holds the already-bound positional parameters.
fn counterInit(ctx: *rt.Context, _: ?*rt.Env, self: *const rt.Value, args_ptr: [*]const rt.Value, args_len: usize, out: *rt.Value) callconv(.c) c_int {
    const start = rt.argValue(args_ptr[0..args_len], 0, .{ .integer = 0 });
    rt.setPath(ctx, self.*, "count", start) catch |err| return rt.status(err);
    out.* = self.*;
    return 0;
}

fn incBody(ctx: *rt.Context, _: ?*rt.Env, self: *const rt.Value, _: [*]const rt.Value, _: usize, out: *rt.Value) callconv(.c) c_int {
    const next = rt.binary(ctx, .plus, rt.getPath(self.*, "count"), .{ .integer = 1 }) catch |err| return rt.status(err);
    rt.setPath(ctx, self.*, "count", next) catch |err| return rt.status(err);
    out.* = next;
    return 0;
}

fn getBody(_: *rt.Context, _: ?*rt.Env, self: *const rt.Value, _: [*]const rt.Value, _: usize, out: *rt.Value) callconv(.c) c_int {
    out.* = rt.getPath(self.*, "count");
    return 0;
}
```

Author build (two steps: stage the `src/*.zig` runtime copies beside
`counter.zig` in a temp dir, then link with the same libraries as
generated programs, §2):

```sh
mkdir build-counter && cp src/*.zig examples/extensions/counter.zig build-counter/
cd build-counter
zig build-lib counter.zig -dynamic -lc -lncursesw -ltinfo \
    -O ReleaseSafe -femit-bin=counter.cup
```

## 7. Static variant (`--ext`, landed phase 2)

For trusted, bundled extensions the same registration body is linked
into a generated executable instead of `dlopen`ed. The extension module
keeps its C-ABI exports for the dynamic route and adds the static
contract, a plain Zig function with no exports and no C-ABI shim:

```zig
pub fn grappa_ext_register(ctx: *rt.Context) rt.Failure!void {
    return register(ctx);
}
```

CLI: `--ext PATH` or `--ext name=PATH`, repeatable, valid for `build`,
`run-native`, and `emit` (they share the compile path). The default
registry name is the file stem; `name=PATH` sets it explicitly (for
example `--ext tools=counter.zig` serves `load "tools" as c`). The
extension source is read at CLI time, and a missing file fails in the
same style as a missing script (`grappa: PATH: FileNotFound`).

Generated program when extensions are present: each extension is copied
beside the ten runtime modules into the temp dir as `ext_{d}.zig`
(never the user's stem, which may not be a Zig identifier; the only
import allowed is `runtime.zig`, which lands beside it), and the header
gains `const ext_{d} = @import("ext_{d}.zig");` per extension. The
entry line becomes:

```zig
pub fn main(init: std.process.Init.Minimal) u8 { return rt.entryStatic(init, fn_0, "<path>", &.{ .{ .name = "counter", .register = ext_0.grappa_ext_register }, }); }
```

Without `--ext` the generated source is byte-identical to before and
still uses `rt.entry`. `rt.entryStatic` threads the `[]const rt.StaticCup`
slice through the `Job`/`Context` (`ctx.static_cups`, set once before the
body and not GC data). `rt.loadStaticCup(ctx, name)` caches by registry
name in `ctx.cups`/`ctx.records`/`ctx.modules` (bare words never collide
with file cups' absolute-path keys); on a miss it creates the zeroed
module record and a fresh seeded cup map, roots the cup, enters home,
sets `ctx.recording`, calls `register(ctx)`, propagates its error with
`ctx.message` intact, leaves home, sets `cup.root`, caches everything,
and returns the cup object. Nothing is cached on failure; a missing
registry entry fails with `static cup '<name>' is not registered`.

Emitter: `emitter.generate` takes trailing `statics: []const []const u8`
(the registry names in `--ext` order). In both the `load ... as` arm and
the bare literal `load` arm, a literal name that appears in `statics`
wins over everything (static registry → sibling `.cup` → `.pn` per
cups.md) and emits `r[N] = try rt.loadStaticCup(ctx, "name");` with the
load site and, for `load ... as`, the alias target write.

Single runtime copy, no ABI token crossing — the token check is
trivially satisfied, and `Failure!Value` error unions are shared with
the host, so no C-ABI status shim is needed. A registration failure
calls `ctx.fail("...")` and returns the error; the diagnostic surfaces
at the `load` site and a built executable exits nonzero. The example
`examples/extensions/counter.zig` shares one `register(ctx)` body between
`grappa_cup_init` (dynamic) and `grappa_ext_register` (static):

```sh
grappa build driver.pn --ext counter.zig -o driver    # run ./driver
grappa run-native driver.pn --ext counter.zig
grappa emit driver.pn --ext counter.zig
grappa build tools.pn --ext tools=counter.zig -o tools
```

`tests/compatibility.py::test_static_extensions` pins the built and
`run-native` outputs, static precedence over a decoy sibling `.pn`,
`name=PATH`, registration-failure diagnostics, the emit output, and the
missing-extension CLI diagnostic. The static path is the lowest-risk
route for hand-written Zig extensions; the dlopen path (§3) remains for
independently built `.cup` libraries.

## 8. Future ABI v2 (sketch, trigger-gated)

Only if "cups built with a different zig load into this host" becomes a
real requirement: replace the embedded copy with a versioned host API
table — `grappa_cup_init` receives a frozen struct of C-ABI function
pointers implemented by the host (opaque context handle, `Value` as a
frozen C struct, strings as ptr+len, integer error codes, no Zig
slices/errors/allocators across the boundary). Every entry needs a shim
and panic containment at the export boundary. This is a real project;
v1's embedded-copy token exists precisely so v1 cups fail loudly rather
than subtly if the toolchain moved.

## 9. Implementation steps and acceptance

Sequenced after source cups (remediation P4); compiled-source cups and
hand-written extensions land together behind the one loader.

- **Step A — plumbing:** `rt.abi_token`, `makeEnv`, `argValue`,
  `cupRestrictExports`, `installMethod`; `callconv(.c)` status-ABI `Body`
  and the terminal hook isolation (§2); loader in shared runtime (dlopen,
  token check, cup-scope init, path caching, never dlclose);
  `SourceLoader`/emitter extended for `.cup` resolution/preference;
  home-map stack in `Context` per binding.md §7.
- **Step B — SDK & example:** `examples/extensions/` with
  `counter.zig` (§6) and build instructions; `build-cup` emits the same
  registration shape from compiled source.
- **Step C — fixtures** (`tests/compatibility.py`, both modes):
  hand-written `.cup` loaded by interpreter and by a built executable;
  export-restriction case (private name → `nil` from outside, works
  from inside); ABI-token mismatch diagnostic (tiny fake `.cup`
  exporting a wrong token); registration-failure diagnostic; GC churn
  over extension instances/closures.
- **Step D — static variant (§7):** `rt.StaticCup`/`entryStatic`/
  `loadStaticCup`, `--ext [name=]PATH` CLI with `ext_{d}.zig` staging,
  emitter literal-load precedence and `rt.entryStatic` emission,
  `grappa_ext_register` in `counter.zig`, and
  `test_static_extensions`.
- **Gate:** full `make test` green; binding.md §10 and
  message-resolution.md §5 tables unchanged.

## 10. Resolved questions (14 Dec 2026)

- **Token hash inputs** (was open): `rt.abi_token` is a comptime hash
  over the ten embedded runtime module sources (the exact list
  `main.zig` copies for generated programs: `runtime.zig`,
  `terminal.zig`, `ncurses.zig`, `relalg.zig`, `pipeline.zig`,
  `directory.zig`, `cli.zig`, `cli_linux.zig`, `git_status.zig`,
  `command_pipeline.zig`) plus `builtin.zig_version_string`, exposed
  as a `c_int`. `grappa_cup_abi()` returns `@bitCast(rt.abi_token)`.
- **`cupRestrictExports`** (was open): last call wins, intended to be
  called once at the end of `init`; it reads the cup from `ctx.home`,
  which the loader has made the active home for the duration of
  `init`. Names are copied (owned by the runtime).
- **`argValue`** (simplified from the draft): external bodies receive
  already-bound positional arguments, so the blessed accessor is
  `rt.argValue(args: []const Value, index: usize, default: Value)` —
  no name parameter.
- **Static-variant CLI shape** (was open): resolved in §7 —
  `--ext PATH` or `--ext name=PATH`, repeatable, default registry name
  is the file stem, valid for `build`, `run-native`, and `emit`.
  Extension-defined metaclass methods remain deferred.
