# Grappa error management plan

Model script-level failures on Zig's error-union discipline: an operation that can fail returns through the same runtime error channel used today, and a `catch` expression at the call site decides what happens. No hidden global handlers, no unwinding side effects beyond what already exists, and no parse-time enforcement — an error not caught on the way up fails the script exactly as it does today. [Zig error handling](https://ziglang.org/documentation/0.17.0/#Errors) [Current failure channel](../src/runtime.zig)

## Errors as values

A caught error becomes a named record — an instance of the `Error` class — built by the runtime at the catch boundary:

| Field | Contents |
| --- | --- |
| `kind` | `"Runtime"`, `"Io"`, or `"Raise"` — the internal `Failure` category; `Allocator.Error` maps to `Runtime`. `File` open and read failures currently surface as `Runtime` (for example, `could not open file`), while low-level `writeAll` and stdin `readLine` failures surface as `Io` with descriptive messages. |
| `message` | The diagnostic string from `ctx.message` (already set by `ctx.fail`). |
| `path`, `line`, `column` | The `ctx.site(...)` location of the innermost failing operation. |
| `value` | The argument passed to `raise`; `nil` for runtime failures. |
| `cause` | Reserved for wrapped diagnostics; `nil` in the first implementation. |

`Runtime.recover(ctx, err)` builds the record; it consumes and clears the pending raise state (`ctx.raise_value`, `ctx.raising`) and `ctx.message`, so a caught failure leaves no residue for the next diagnostic. `Runtime.recoverHost(ctx, err)` first re-returns `error.Cancelled` and `error.OutOfMemory` and then delegates to `recover`; generated native arms call `recoverHost`, while the interpreter filters uncatchables itself and calls `recover`. The record's strings are copied into GC-owned text and the record plus raise value are rooted during construction.

Records carry no behavior beyond ordinary path access. Cancellation is never catchable: `Cancelled` (TUI close) and `OutOfMemory` propagate through `catch` unchanged, and the existing cleanup paths — cursor close, child reaping, terminal restoration — keep running on exceptional exit. [Uncatchable cancellation](tui.md#messages-and-responsiveness) [Pipeline close semantics](object-pipelines.md#resource-cleanup)

## The `catch` expression

`catch` is a binary operator that produces its own `.catch_expr` node with an `operand` and a `handler`. It binds at precedence level 3, the same level as `|>`: looser than comparison and arithmetic, tighter than assignment. **Deviation from the original plan:** it is no longer at the `or` level (1), because at that level `x = f() catch fallback` parsed as `(x = f()) catch fallback` and the assignment never received the recovered value. [Precedence table](../src/frontend.zig) The left side evaluates first.

```grappa
ratio = (100 / (ARGV at 0 integer)) catch 0
result = cli run(command) catch (err):
  log push("failed: " + err /message)
  nil
.
```

- The right side is an ordinary expression. If it evaluates to a closure, it is invoked with the error record as its only argument (trimmed to `@min(arity, 1)`, so zero-argument handlers work); otherwise it is the fallback value itself. This reuses the existing function-expression syntax, so no new block grammar exists.
- A successful left side yields its value untouched; the right side never evaluates.
- Chains such as `a catch b catch c` are left-associative.
- Errors propagate through intervening operations: any runtime operation that receives a failed evaluation re-fails with the original diagnostic, so intermediate code needs no explicit `try`.
- `raise "message"` (or any value) fails with `kind="Raise"`, the string in `message` and the value in `/value`, so `catch` handlers can re-throw with `raise(err /value)`. `raise` is a lobby builtin; the pending value lives in a GC-traced `Context` field until `recover` reads it.
- Parse errors in evaluated or loaded source are runtime failures like today's and are catchable.
- `error.Return`, `error.Break`, and `error.Continue` are not failures; interpreter catch arms re-propagate them unchanged.

## Both execution modes

The interpreter evaluates the left side and converts a `Runtime`/`Io` failure into the error record at the catch boundary, preserving the uncatchable set; the record and handler are held in the expression's rooted temp slots. The generated code for native mode is a direct lowering: the emitter puts the operand in a generated helper function (`fn fN(ctx, frame, self, args, r, ...)`) so its internal `try` statements surface at the call site, then emits a Zig `catch |err| ...` arm that builds the record through `rt.recoverHost` and either returns the fallback or calls the closure. Registers are already GC roots through `frame.push`, and return/break/continue inside an operand are forwarded through small flow flags. [Emitter lowering](../src/emitter.zig) [Interpreter boundary](../src/interpreter.zig)

## Acceptance

1. Fixtures in both modes (`test_errors` in [compatibility.py](../tests/compatibility.py)): a value fallback with an unevaluated side-effecting handler, a value fallback, left-associative chaining, a closure fallback receiving the record (including `/line`, `/column`, `/cause`), propagation through sends and calls, `raise` with a string and an instance, re-raise from a handler, and allocation inside a handler after a GC-heavy loop.
2. Uncatchable behavior: TUI fixtures wrap `shell run(...)` in `catch` and press `q`; the session closes, the child is reaped, the terminal is restored, and the handler's marker is never printed. The native variant is prebuilt with `build` so the pty deadline covers only execution.
3. Diagnostics: an uncaught failure still prints today's exact `<command line>:2:3: division by zero` and exits nonzero in both modes; a caught one prints nothing extra.
4. Cleanup regression: the existing cursor-chain, child-reaping, and terminal-restoration fixtures keep passing unchanged.
5. The CLI plan's failure surface (launch failures, capture overflow, decode offsets) stays observable through the record's `kind`, `message`, and `line` in both modes.
