# Zig cups: extensions written in Zig

A **cup** is a module Grappa loads by name. One is written in Grappa
(`cups/stats.pn`); this page is about the other kind, a cup
written in Zig and made available to a Grappa program.

`ext/counter.zig` is the worked example, and
`test_compiled_cups` / `test_static_extensions` pin both routes in the
gate.

## Two routes, one registration function

| Route | Built by | Loaded by | Boundary |
| --- | --- | --- | --- |
| **shared** | `grappa build-cup --shared counter.zig -o counter.cup` | `load "counter" as c` | `dlopen`; the host's runtime is handed to the cup |
| **dynamic** | `zig build-lib`, see Building | `load "counter" as c` | `dlopen`; the cup exports `grappa_cup_abi` and `grappa_cup_init` with `rt.exportCup` |
| **static** | `grappa build driver.pn --ext counter.zig -o driver` | linked into the executable | in-process; the cup exports `grappa_ext_register` |

The dynamic route is a real ELF shared object (`-dynamic` is mandatory:
only `export fn` lands in `.dynsym`). The static route is the same source
with no ABI token crossing — one runtime copy, shared `Failure!Value`
errors under `build`. `--ext` is valid for `build`, `run-native`, and `emit`; a spec is
`PATH` or `name=PATH`, and the name must match the `load` literal.

Under `run-native` the static extension is compiled with the script and the
running `grappa` is its runtime. Of `runtime.zig`, `run`, `entry`,
`entryCode`, `entryStatic` and `runStatic` are then not available; of
`cli.zig`, neither are the functions that create or start commands; and of the
other runtime sources only `runtime.zig`, `cli.zig` and `terminal.zig`
(without `run`) can be imported. A `Code` given to `makeClosure`, `runBare`
or `runCup` must be known at compile time. Using what is missing is a compile
error that names it; `build` has all of it.

## The shared route

`build-cup --shared X.zig` compiles the cup against the runtime of whatever
loads it, so it is a few tens of kilobytes and holds no second runtime. It
loads in the interpreter, `run-native`, `--shared` programs and standalone
programs. The source is one file, declaring `grappa_cup_abi` and
`grappa_cup_init`; it may import `runtime.zig`, `cli.zig` and `terminal.zig`
only, with the limits described above for `run-native`. `build --shared --ext`
makes the same kind of library from `grappa_ext_register`.

## The two exports

A cup declares `grappa_cup_abi` and `grappa_cup_init` as plain `pub fn` with
`callconv(.c)`, and asks the runtime to export them:

```zig
comptime {
    rt.exportCup(@This());
}
```

`rt.exportCup` exports both under their names, except in a program that links
cups in (`build`, `run-native` and `emit` with a Zig cup), where the symbols of
two cups would collide. A cup that writes `pub export fn` itself still builds,
but cannot be linked into a program beside another such cup.

## The ABI token

A dynamic cup embeds its own copy of the runtime sources, and the host
checks that both were built from the same sources and the same Zig
version. The token is a comptime hash in `runtime.zig`:

```zig
pub fn grappa_cup_abi() callconv(.c) c_int {
    return @bitCast(rt.abi_token);
}
```

A mismatch is refused before any cup code runs, naming both tokens and
the remedy:

```
cup 'foo.cup' was built for a different Grappa ABI (expected 9f3ac217, got 41bd08e2); rebuild it with this Grappa version
```

The rule that follows: a `.cup` is rebuilt whenever the host is rebuilt,
with the same Zig version. Cross-toolchain cups are not supported.

## The callback ABI

A dynamic cup's callbacks cross `dlopen`, where Zig error unions and
slices cannot pass by value. They use a C-ABI status code instead:

```zig
fn incBody(ctx: *rt.Context, env: ?*rt.Env, self: *const rt.Value,
           args: [*]const rt.Value, len: usize, out: *rt.Value) callconv(.c) c_int {
    const next = rt.binary(ctx, .plus, rt.getPath(self.*, "count"), .{ .integer = 1 })
        catch |err| return rt.status(err);
    rt.setPath(ctx, self.*, "count", next) catch |err| return rt.status(err);
    out.* = next;
    return 0;
}
```

`rt.status(err)` maps `Runtime`/`Cancelled`/`Io`/`OutOfMemory` to
`1`/`2`/`3`/`4`; `0` is success. The diagnostic rides in `ctx.message`,
set by `ctx.fail` / `ctx.failFmt`. Arguments arrive already bound as
`rt.Value`; `rt.argValue(args, index, default)` reads one positionally.
The static route uses the plain `rt.Failure!Value` signature instead.

## Native state of an instance

An instance can own memory of the cup's, which is not a field: scripts
neither read nor set it.

```zig
try rt.setNative(ctx, handle, .{ .ptr = state, .mark = markState, .destroy = destroyState });
const native = rt.nativeOf(handle) orelse return ctx.fail("not a handle");
```

Both functions are `callconv(.c)` and take `(ctx, ptr)`. `mark` calls
`ctx.mark` on every value the state holds; `destroy` runs once, when the
collector sweeps the instance or the context is torn down. A failed
`setNative` leaves the state with the caller. Compare
`native.destroy` with your own function to know that `ptr` is yours.

## Running more than one evaluation

A cup that switches stacks saves and restores what belongs to one
evaluation as a whole: `ctx.saveEvaluation()` and
`ctx.restoreEvaluation(saved)`. A new stack starts from
`ctx.saveEvaluation().fresh()` with an `evaluation` number of its own:
a process remembers the number it was started under, and
`cli.stopStarted(ctx, number)` stops those still running. It also installs `ctx.load_wait`, which
a load calls while another evaluation is loading the same file. To
finish work the script started, it installs `ctx.at_end`, which is
called once after the main body has returned normally, outside a TUI
session; setting `ctx.exit_status` there fails the run.

## Registering names

Registration runs with the cup's fresh map active, and what it defines is
what the cup exports:

```zig
fn register(ctx: *rt.Context) rt.Failure!void {
    const env = try rt.makeEnv(ctx, null, 0);
    const ctor = try rt.makeClosure(ctx, .{ .external = counterInit }, env, &.{
        .{ .name = "start", .optional = true, .default = .{ .integer = 0 }, .type_name = "" },
    });
    const counter = try rt.class(ctx, .nil, ctor);
    try rt.define(ctx, ctx.lobby, "Counter", counter);
    _ = try rt.installMethod(ctx, counter, "inc", try rt.makeClosure(ctx, .{ .external = incBody }, env, &.{}));
}
```

- `rt.class(ctx, .nil, ctor)` — a class with `Object` as parent; pass an
  existing class value to derive.
- `rt.installMethod(ctx, class, name, closure)` — installs with a duped
  key, safe for a computed name. On a built-in kind it fails when the program
  or another cup already added that message; return the failure, and the
  loader takes back what your cup had added.
- `rt.define(ctx, ctx.lobby, name, value)` — a cup global, exported by
  default when the cup lists no `export`.
- `rt.makeEnv(ctx, parent, locals)` — captured state for the closures.

A cup with an `export` list (or `build-cup` from a Grappa file) restricts
what the importer sees; a hand-written cup that defines only what it
wants to publish needs none.

## The blessed surface

Everything in the runtime outside this list is private and may change
behind the ABI token.

- **values**: `Context`, `Value`, `Env`, `Frame.prepare`, `Roots`,
  `Parameter`, `Argument`, `Failure`, `Native`, `Evaluation`
- **construct**: `rt.class`, `rt.makeClosure`, `rt.makeEnv`, `rt.define`,
  `rt.object`, `rt.list`, `rt.push`, `rt.put`, `rt.installMethod`
- **operate**: `rt.send`, `rt.call`, `rt.getPath`, `rt.setPath`,
  `rt.binary`, `rt.unary`, `rt.arity`, `rt.is`, `rt.truth`,
  `rt.equal`, `rt.text`, `rt.copyText`, `rt.copyBytes`, `rt.ownBytes`,
  `rt.at`, `rt.hasMessage`, `rt.recover`, `rt.argValue`,
  `rt.setNative`, `rt.nativeOf`
- **register**: `rt.abi_token`, `rt.exportCup`, `grappa_cup_abi`, `grappa_cup_init`,
  `grappa_ext_register`, `rt.cupSetLocals`, `rt.cupRestrictExports`,
  `rt.StaticCup`, `rt.entryStatic`, `rt.loadStaticCup`
- **errors**: `ctx.fail`, `ctx.failFmt`, `rt.status`

Not API: `Object.Payload` internals beyond those helpers,
`builtin_names`, collector internals, and `Kind` (parent classes with
`rt.class(ctx, .nil, …)` instead of naming a kind).

## Building

```sh
# shared: the cup uses its host's runtime
bin/grappa build-cup --shared ext/counter.zig -o counter.cup

# static: linked into one executable
bin/grappa build examples/extensions/driver.pn \
    --ext ext/counter.zig -o driver
```

The hand-written route in `counter.zig`'s header stages `core/*.zig` beside
the cup and runs `zig build-lib counter.zig -dynamic -lc -lncursesw
-ltinfo -O ReleaseSafe -femit-bin=counter.cup`; cups link the same
libraries as programs, because a cup never runs the terminal loop and the
duplicated module state is never read.

## Checking

`grappa check driver.pn` binds a cup's importer, so a static extension
driver is checked like any program. A cup source can also be checked on
its own, where its `export` publishes nothing; checking through an importer
binds it as the cup it will be.
