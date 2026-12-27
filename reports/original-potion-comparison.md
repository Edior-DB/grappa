# Classic C Potion vs the current Zig interpreter

Date: 16 Dec 2026. Sources: `potion/` (classic C Potion, the original) and
`build/potion` (the Zig interpreter). Probe scripts live in
`/tmp/opencode/compat/`: `probe.py` (65 snippets, -e + file on both
binaries), `reverify.py` (targeted re-checks in both original backends) and
`continuations.py` (Part 2).

## 1. Build status

The original builds cleanly on this host (gcc 15.2, GNU make 4.x, x86-64)
from a scratch copy (`cp -a potion /tmp/opencode/potion-orig`):

```sh
make -f config.mak        # bootstrap config.inc + core/config.h (no git needed)
make -j4 pn               # bin/potion, lib/libpotion.so, core/syntax.c via bin/greg
make -s libs              # lib/potion/{aio,buffile,database,readline}.so
```

Only warnings (deprecated `%rsp` clobber in `core/callcc.c`, GCC 15 notes in
`core/internal.c`). The bundled libuv under `3rd/libuv` has no sources, so
`HAVE_LIBUV=0`; `aio` still builds and loads. Flags verified from
`bin/potion --help`: `-e`, `-B/--bytecode`, `-X/--x86` (the default),
`-I/--inspect`, `-L`, `-M`, `-c`, `--check`.

Original self-test (`test/runtests.sh`): the harness's
`` for=`$cmd … | sed "s/\n$//"` `` strips all trailing newlines, so every
multi-line `#=>` expectation fails by construction. With a corrected copy
(`/tmp/opencode/runtests-fixed.sh`, `printf "%s"` instead of the pipe):
**1 FAILS (282 tests)** in all three passes (VM, compiled bytecode, JIT) —
`test/tables/filter.pn` fails only in the *compiled-bytecode* pass
(`(0, 2)` instead of `(1, 2)`), i.e. a classic `potion -c` bug, not a
source-level one.

## 2. Differential probe (65 snippets)

Per snippet: original `-B`/`-X` on a file and `-e`, current on a file and
`-e`. Heap addresses (`<Continuation 0x…>`) and diagnostic paths are
normalised. Result: **41 same, 24 differing** (before probe-method
corrections; see (d)).

### (a) Current-implementation bugs

| # | Snippet | Original (both backends) | Current | Note |
|---|---|---|---|---|
| a1 | `((1, 2) == (1, 2)) at 0` | `true` | `false` | classic `eq` is structural; BOOK §7/§19 documents identity, but the original says otherwise |
| a2 | `x = (b=1, a=2)` / `(x string, x keys, x values)` | `((a=2, b=1), (a, b), (2, 1))` | `((b=1, a=2), (b, a), (1, 2))` | classic tables are hashed (sorted-ish order); current keeps insertion order |
| a3 | `x = "abcd"` / `x at 1` | `nil` (`NilKind`) | `b` (`String`) | classic `String at` answers `nil` in -B and -X alike |
| a4 | `x = (a=1, b=2)` / `(x delete("a"), x)` | `(nil, (b=2, a=1))` | `((b=2), (b=2))` | classic table `delete` answers `nil`; current returns the table |
| a5 | `(1 cmp 2, 2 cmp 1, 2 cmp 2)` | `(-1, 1, 0)` | `(nil, nil, nil)` | `cmp` is a documented number message (`number.c`) |
| a6 | `x = (3, 1, 2)` / `x sort(0)` | exit 2, `** sort: invalid cmp type` | `(1, 2, 3)` | non-boolean comparator should be rejected |

### (b) Deliberate incompatibilities already documented

| # | Snippet | Original | Current | Documented in |
|---|---|---|---|---|
| b1 | `5 \|> 2` | syntax error | `7` | BOOK §9/§20 (`\|>` is bitwise OR) |
| b2 | `x = 1e3` / `x` | `nil` (`syntax.y`: exponent needs a sign) | `1000.0` | BOOK §2 |
| b3 | `(1 / 0) catch 42` | SIGFPE, exit 136 | `42` | BOOK §11, `plans/errors.md` |
| b4 | `e = catch (raise "boom")` | `(NilKind, nil)` | parse error (`catch` is infix only) | BOOK §11 (infix `catch`) |
| b5 | `raise "boom"` | `nil`, exit 0 (classic has no raise) | `boom`, exit 1 | BOOK §11 |
| b6 | `items((1, 2, 3)) \| map((n): (n * 2).) \| collect` | `Lobby` (`\|` is a message in classic) | `((2), (4), (6))` | BOOK §9, `plans/object-pipelines.md` |
| b7 | `(1, 2) count` | `nil` | `2` | BOOK §7/§20 |
| b8 | `eval("1 + 2")` | `nil` (`eval` is a string message) | `3` | BOOK §20 (lobby `eval`); `"1 + 2" eval` agrees (`3`) |
| b9 | `i = 0` / `loop:` / `if (i > 3): break 99.` | `4` (`break` takes no value) | parse error | BOOK §5 (no `break value`) |
| b10 | `5 "x"` | `5` | `a quoted command name requires a CLI receiver` | `plans/cli.md`, message-resolution |
| b11 | `Color = class` | `class` is the keyword | `Class` is the keyword; lowercase `class` is an ordinary name, so `(class="x")` is a table | BOOK §8/§19, `plans/class-keyword.md` |

### (c) Original-only features (gaps)

| # | Snippet | Original | Current |
|---|---|---|---|
| c1 | `here`, `here kind`, `(here, 1)` | `<Continuation 0x…>`, `Continuation`, `(<Continuation …>, 1)` | `continuations are unavailable` (`runtime.zig:2981`) |
| c2 | `test/flow/callcc.pn` goto loop | `Ringo`/`Max`/`Ron` | `continuations are unavailable` |
| c3 | `nil kind` | `NilKind` | `Nil` |
| c4 | `nil is Nil` | `nil` (no `Nil` class) | `Nil` |
| c5 | `String kind` / `Object kind` | `Mixin` | `VTable` |
| c6 | `Pair(1) vtable kind` | `NilKind` (`vtable` misses) | `VTable` |

### (d) Harness artifacts (re-verified, not divergences)

- **Original backends disagree** — the probe first used the file `-B`
  spelling as reference, so these looked like current bugs:
  `"abc" at 1` (-B `nil`, -X `b`), `"abcd" slice(1)` (-B `b`, -X `bcd`),
  `"ab" + "cd"` (-B prints `** Invalid type String for reg[op.a], expected
  Number`, -X `abcd`), `"abc" == "a" + "bc"` (-B the same error, -X `nil`),
  `(1 <=> 2, …)` (-B `(1, -1, 0)`, -X `(true, true, true)`),
  `(1, 2, 3) at(1, 2)` (-B "Too many arguments", -X `2`). After the
  correction only a3 (string `at`) survives; the rest match current.
- **Lexer poison after a syntax error**: `5 <=> 3 string` in `-B` prints
  `70056016008323`; once one syntax error is seen, the classic lexer turns
  the rest of the file into the error message, so later snippets in the
  same file cannot be trusted.
- **Closure-capture snippet**: the original rejects the BOOK's `make`
  example verbatim (`** Syntax error before text "make = (n):"`) while
  current reports `unclosed block or list`; the equivalent multi-line
  spelling gives `(13, 16)` on both. Same failure, different diagnostic.
- **Table/instance rendering** (`<Pair 0x…>` vs `<Pair>`), `<=>` value
  (`-2`, both), `sort`/`sort(false)`, tuple `put`, `slice` ranges, `join`,
  `times`, `to`, `if/elsif`, postfix `if`, `class`/`metaclass`
  (`String details`, `Color meta length`), `is`, `?`, `number("oops")`,
  `eval` via `"…" eval`: identical.

## 3. Suite run (`tests/compatibility.py` with `ORIGINAL_POTION`)

Run: `cd Grappa && ORIGINAL_POTION=/tmp/opencode/potion-orig/bin/potion
python3 tests/compatibility.py build/potion` (background, 60-min budget). It
executes two extra comparisons (`core.pn` and the `MESSAGES` script, `-B -I`).
Result: **passed, exit 0** (after ~44 min):

```
Potion interpreter, native compiler, runtime, CLI, and terminal tests passed
```

Both `ORIGINAL_POTION` comparisons pass: the classic binary reproduces
`(4, 13, 16, 15, -77, 9, Potion, 3.25, -1025)` and
`(Potion, 7, (3, 2, 1), 30, 43981, 3, 6)` exactly.

Two aborted attempts preceded it, both environmental, neither a divergence:
(1) running from `/tmp/opencode` made `test_cups` fail with
`examples/cups/report.pn: FileNotFound` (the suite needs the repo as cwd);
(2) `build/potion` was a day old (15 Dec 19:10) while the source tree had
moved on, so a freshly built cup hit
`built for a different Potion ABI (expected 91cc3628, got fe47b720)` —
`make` rebuilt the binary (Zig 0.17.1) and the suite
went green.

## 4. The original's continuations

**Syntax.** `here` is a zero-argument method of the lobby
(`core/objmodel.c:745`, `potion_method(P->lobby, "here", potion_callcc, 0)`),
so both `here` and `here()` work; `here 1` is accepted and ignored. The
result is a `PNCont` object (`core/potion.h:519`) whose kind is
`Continuation`; `string` renders `<Continuation 0x…>`.

**What it captures** (`core/callcc.c`, `potion_callcc`): the current stack
pointer (`POTION_ESP`), frame pointer (`POTION_EBP`) and the callee-saved
registers (`rbx`, `r12`–`r15`; `esi/edi/ebx` on 32-bit) plus a raw copy of
the stack from the callcc frame down to `P->mem->cstack`, into
`cc->stack[] = [0] = head of potion stack, [1] = %rsp, [2] = %rbp,
[3+] = stack dump`. `struct PNCont` is a `PN_SIZE len` plus that array, so
the whole continuation is a GC object — *including the stack*, i.e. every
frame, local slot and intermediate value beneath the capture point.

**Resuming.** The continuation's type call is
`potion_continuation_yield` (`potion_type_call_is(cnt_vt, PN_FUNC(…, 0))`),
so `c ()`/`c(anything)` resumes. It first refuses a yield that would switch
stacks:

```c
if ((PN)sp1 != cc->stack[0]) {
  fprintf(stderr, "** TODO: continuations which switch stacks must be rewritten. (%p != %p)\n",
    sp1, (void *)(cc->stack[0]));
  return PN_NIL;
}
```

then (x86-64, inline asm) restores `%rsp`/`%rbp` from the record, copies
the saved words back over the stack, reloads `rbx/r12–r15` and executes
`leave; ret`. The `ret` returns to the `OP_CALL` site that invoked
`potion_callcc`, so execution continues *at the `here` expression again*,
with the stack as it was — this is full call/cc, not an escape-only
continuation. A continuation captured outside x86 prints
`** TODO: callcc/yield does not work outside of X86 yet.`; `DISABLE_CALLCC=1`
removes `here` entirely.

**Interaction with the data stack.** Because the stack segment is copied
into a heap object, the continuation survives its frames being reused: the
classic goto idiom relies on this — `names pop` after the resume pops the
next element because the restored stack re-runs the intervening code.
Every resume restores the *same* stack words, so a loop over `c ()` repeats
the identical history; there is no value passed to the continuation (`c(0)`
and `c()` behave the same), and the call's result is whatever the resumed
code returns to its caller.

**Limits (all observed on the built binary).**
- `here` called as a value is fine; calling a *live* continuation never
  returns in the same stack: `here()`, `goto = here; goto()`, `here 1`,
  `i = 0; c = here; if (i < 3): i++, c ().` all **hang** (10 s timeout).
- Escaping works: `f = (): c = here, if (c): 1. else: 2., (c, 10).` gives
  `((<Continuation …>, 10), 2)` — the first `here` answers truthy, the
  resumed one falsy.
- Calling an *escaped* continuation (`t = f(); c = t(0); c ()`) hangs.
- The only upstream test, `test/flow/callcc.pn`, is the goto loop and
  passes in both backends:
  `goto = here` / `name = names pop` / `print` / `if (name != "Ron"): goto ().`
  → `Ringo`, `Max`, `Ron`.
- `test/flow/except.pn` uses `here` only as an exception mark
  (`Exception (msg, here)`), not as a resumable continuation.
- `doc/start.textile` lists "Continuations, for saving and resuming the
  stack, `here` and `yield`" among "already in" features; the yield name is
  the continuation's call method, not a separate lobby method.
- `compile.c` comment on `MAX_EXEC`: "sanity-check (possible stack overwrites
  by callcc)"; `-fno-omit-frame-pointer` is required for the yield asm.

**Current interpreter.** `here` resolves as a lobby builtin
(`runtime.zig:2032`, kind `.continuation`) and fails with
`continuations are unavailable` (exit 1); `plans/compiler-and-pipelines.md`
and `plans/interpreter-and-pipelines.md` both say "Continuations need a
separate design". No source-level continuation support exists in the Zig
interpreter or the native emitter.
