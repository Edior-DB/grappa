# Grappa remediation plan

Remediation for the findings of the 13 Dec 2026 review of `Grappa`
(NEXT_SESSION §0 module-loading characterization, `send`/`hasMessage`
coherence, and documentation defects), with the source-cups sequence from
`plans/cups.md` and `NEXT_SESSION.md` §1 folded in. Compiled cups
(`build-cup`, ABI) stay out of scope until source cups land.

## Verified baseline (13 Dec 2026, zig 0.17.1)

- `make` rebuilds cleanly from current sources (README says tested with
  zig 0.17.0; 0.17.1 shows no breakage). `zig fmt --check` fails only on
  `src/cli.zig` (alignment whitespace in one table).
- `make test` green end to end: `tests/compatibility.py` and
  `tests/tui_ncurses.py` both pass (`TEST_EXIT:0`).
- `probes/native_runtime` builds and prints the documented
  `closure=(9, 12, 12) headless=1 active=2 stopped=1 roundTrip=true`.
- `grappa check` passes on all examples. Probe matrices used for the
  characterization below were run in the interpreter and spot-checked in
  native mode (identical results, including error sites).

## Finding 1 — module loading: capitalization + source order (NEXT_SESSION §0)

Exact rule, three mechanisms:

1. **Binder classification by case.** A bare assignment starting with an
   uppercase letter becomes a lobby global (`rt.define` → `globals.put`,
   `src/runtime.zig`); a lowercase name becomes a local slot in the current
   frame. Implemented identically in both backends
   (`src/interpreter.zig` Binder.target, `src/emitter.zig` Function.target).
2. **Source-order resolution.** The binder registers a lowercase local when
   it first visits an assignment (target before value, so self-recursion
   works). Closure bodies are bound at their definition point and capture
   the env object. A reference to a lowercase name defined *later* in the
   file never resolves lexically: at runtime it falls through `rt.send`'s
   globals fallback to a silent `nil`. Earlier-defined siblings work and
   observe later writes to the shared env.
3. **Fresh frame per loaded/eval'd unit.** Loaded and eval'd source run in
   their own Unit/frame with the lobby as self (interpreter `loadSource` /
   `evalSource`; native `rt.loadCompiled`). Lowercase top-level locals die
   with that frame, retained only if an escaping closure captures the env.
   Only globals puts, class/member installs, and mutations of pre-existing
   objects escape to the importer.

Evidence highlights (26-case matrix, all predictions matched before
running): loaded lowercase `answer`/`one`/`inc` read back as `nil` in the
importer; uppercase equivalents land; `Mean` calling an *earlier* lowercase
`sum` returns 14, calling a *later* one fails with `expected a number` at
the division site; uppercase forward references work in either order;
loaded lowercase writes do not touch the importer's lowercase variables,
uppercase overwrites do; `eval` shows the same split. Native mode is
identical for literal loads (`mod.pn:2:15` error site matches), and a
computed `load` in native mode already fails with the actionable
`runtime source and extension loading are unavailable`.

This matches the original C implementation: `potion/core/compile.c:448`
routes uppercase assignment targets to `OP_GLOBAL` and everything else to
locals/upvalues, loaded code runs as a separate proto
(`potion/core/load.c:39-44`), and the original load test
(`potion/test/misc/load.pn`) only exercises an uppercase name. Bare-load
behavior is therefore classic semantics, not a zig divergence. (Comparison
is source-level; no original binary was built for this review. Optional
verification under remediation P1: build the original and add a load
fixture to the `ORIGINAL_POTION` comparison in `tests/compatibility.py`.)

Correction to NEXT_SESSION's framing: the axis is capitalization and
definition order, not arity or one-liner vs multiline — the
"parameterized closures land" observation is `Mean` being uppercase;
lowercase multiline closures do not land.

## Finding 2 — `send` and `hasMessage` disagree

`rt.send` fell back to lobby globals for *any* receiver (now the
step-5 arm of the `resolve` core, `src/runtime.zig`), while
`rt.hasMessage` consulted globals only when the receiver was the
lobby (`src/runtime.zig:1017` at review time). Verified:
`5 ?Answer` is `false` but `5 Answer` returns the global; unknown
names called with arguments silently return `nil` with exit 0. This
masks Finding 1 errors far from their cause, and a naïve cup
implementation on top of the unconditional fallback would leak
lobby globals into cup sends (privacy hole). Cups need an early
branch in `rt.send`, and `hasMessage` must mirror whatever `send`
resolves.

## Finding 3 — documentation defects (verified by execution)

- `README.md:11`: the one-line `double = (x): x * 2. double(21)` example
  returns `21.0`, not 42 — it parses as sending the `double` builtin
  conversion to the closure (the `.` chains `double(21)` onto the closure
  on the same line — the idiom NEXT_SESSION itself warns about).
- `README.md:95` and `plans/errors.md:26`: `count = int(ARGV at 0) catch 0`
  teaches `catch` with a builtin that does not exist (`number`,
  `integer`, `double`, `decimal` exist; `int` does not). It evaluates to
  `nil`, the `catch` never fires, and even `number("oops")` returns `nil`
  rather than failing. The example must be replaced with a genuinely
  failing operation and verified in both modes.
- Verified correct as written: the relalg sales example, the `ARGV`
  report example (all three invocations), the `raise` chain, and the
  `shell pipe` jsonLines example.
- `examples/cups/`: headers describe a "cup closure gap" that does not
  exist. Cups are 0% implemented (no `as`/`export`/cup handling in
  `src/`); the example runs through accidents — `load "stats" as stats`
  chains messages and binds `nil`, uppercase `Mean`/`Spread` land in the
  lobby globals those helpers intended, `sum` resolves to `nil` and is
  caught as `unavailable (expected a number)`.

## Remediation sequence

### P0 — hygiene (no behavior change, land first)

- [x] `zig fmt src/cli.zig`; `zig fmt --check src/*.zig` clean.
- [x] Fix `README.md:11` (newline before the call); verified in both modes
      (prints `42`).
- [x] Replace the `int(...) catch` example in `README.md:95` and
      `plans/errors.md:26` with `ratio = (100 / (ARGV at 0 integer))
      catch 0`; verified in both modes with good and bad input.

### P1 — freeze bare-load semantics with fixtures

- [x] Record the decision: bare `load` keeps classic behavior
      (uppercase→globals, lowercase→frame-local, source-order resolution)
      byte-for-byte, per cups plan acceptance #4 (`plans/binding.md`).
- [x] Add `test_load_globals(root)` to `tests/compatibility.py` pinning
      current behavior in **both** modes: capitalization ×
      plain value / closure / class, definition-order pairs, cross-file
      reads and writes, eval analogues, computed-load (interpreted) and
      the native computed-load diagnostic.
- [x] Rewrite NEXT_SESSION §0 with the capitalization + order
      characterization, and the `PENDING` headers in `examples/cups/`.

### P2 — binder pre-binding foundation (decision gate)

Stabilization pass (13 Dec 2026) — landed and verified in both modes:

- [x] Double-eval of bare literal calls and `probeCli` local-first precedence.
- [x] Native `catch` control flow: `break`/`continue` short-circuiting inside
      operands and nested `catch` flow propagation.
- [x] Native emitter function naming (`fn_{d}`) to avoid shadowing Zig
      primitive float types (`f16`, `f32`, `f64`, `f80`, `f128`).
- [x] Bash context hardening: parameterized `resolveDispatch` (no injection,
      paths with spaces work), leading `\0` sentinel in `probeState` (noisy
      `source` output preserved without env leak), and 3-layer `cwd`/`env`
      precedence (including `unset` against receiver initial `env`).
- [x] `usesCommandFallback` and `rt.send` CLI dispatch for lobby-only builtins
      (`shell read -r`, `c eval …`), plus descriptive `Io` error messages.
- [x] TUI `Session.take()` by-value `Key` fix (eliminating ring-buffer data
      race), tab/UTF-8 width guards, and safe `u21` cast.
- [x] `agent.pn` (`cap()` `delete(0)` + `/cwd` `cli pwd` sync) and
      `browser.pn` (`catch` + empty-file preview handling).
- [x] Spec reconciliations: lowercase cup exports, mixed bare-first then
      `load … as`, cup globals seeding, cup pre-binding walk skipping
      `tableEntry`/`namedArg` keys, and the extension ABI C-ABI error-status
      boundary + `Counter` example.

- [x] **Decide scope (gate):** adopted option A (`plans/binding.md` §6) —
      pre-binding applies only to cup units, leaving classic bare
      load/main/eval semantics unchanged byte-for-byte.
- [x] Implement unified `src/binder.zig` (`plans/binder.md`) with classic
      source-order mode and cup-unit pre-binding + `top_locals`, switch both
      `src/interpreter.zig` and `src/emitter.zig` to consume `BoundUnit`
      decisions, and delete all duplicated binding/classification logic
      (`std.ascii.isUpper` target classification exists once, in
      `src/binder.zig`).
- [x] Acceptance: 13 unit tests in `src/binder.zig` (run via `make test`)
      verify cup pre-binding, mutual recursion, `top_locals`, and
      `tableEntry`/`namedArg` skipping; `test_load_globals` and full
      `make test` green in both modes.

### P3 — `send`/`hasMessage` coherence and the cup privacy boundary

Landed 14 Dec 2026, verified in both modes.

- [x] One resolution core: private `resolve(ctx, recv, name, bare)` in
      `src/runtime.zig` returning a tagged result (relalg / method /
      scope / builtin / cli / none); `rt.send` and `rt.hasMessage`
      consume it and nothing else. The cup branch (step 3b) and its
      step-5 exclusion live only there. `hasMessage` is true for
      relalg/method/scope/builtin, false for cli/none.
- [x] `rt.hasMessage` mirrors `rt.send` exactly. Deliberate changes,
      each pinned by `test_message_resolution` in both modes:
      `5 ?Answer`/`nil ?Answer` become `true` when `Answer` is a
      global; `5 ?extend` becomes `true` (step 4 dispatches `extend`
      unconditionally); CLI-receiver queries that `send` would turn
      into shell commands (`c ?read`, `c ?eval`) become `false`.
      Everything else byte-identical, conformance-gated by the
      command-dispatch and bash-context fixtures.
- [x] `usesCommandFallback` unchanged in effect (message-resolution.md
      §3); relit as a comment citing the spec.
- [x] Home-globals-map state on `Context` (`enterHome`/`leaveHome`),
      swapped in the shared `rt.call` closure path for both
      interpreted and native closures and restored on every exit path
      (`test_cups` error-recovery and churn rows; runtime unit tests).
- [x] Classic silent-`nil` fallback preserved for bare load; cup
      privacy asserted (non-exported cup names return `nil`, never a
      same-named lobby global) in runtime unit tests and `test_cups`,
      both modes.

### P4 — source cups (per `plans/cups.md` and NEXT_SESSION §1)

Landed 14 Dec 2026, verified in both modes (`test_cups`,
`examples/cups/report.pn` acceptance).

- [x] `as` keyword: `load "x" as y` parses to a `load_as` node (literal
      string path only; `load name as y` / `load(expr) as y` fail with
      `load as requires a literal path`); top-level `export A, B`
      parses to an `export` node. `export` in a `program`/`eval` unit
      fails bind-time with `export is only valid in a loaded file/cup`;
      nested in a loaded unit's closure, `export must be a top-level
      statement`; `export` in a bare-loaded file records the list on
      the cached module (binding.md §8). Non-`as`/`export` uses of
      both words stay ordinary identifiers (binder regression tests).
- [x] Cup payload/kind: `.cup` payload retaining the unit's globals
      map, root env, export list and top-level local table; fresh-scope
      execution through `rt.runBare`/`rt.runCup` (swap active map,
      restore on every exit path); seeded map is a startup snapshot
      (builtins, shared `shell`, `ARGV`/`Env`; no importer user
      globals). Lobby gains nothing.
- [x] Load-once identity: `load "x" as a` and `load "x" as b` share one
      cup object; bare + `as` execute the source once; first-load rule
      per binding.md §8 in both orders (bare-first wraps the bare
      execution; cup-first bare load returns the cup result and merges
      nothing).
- [x] Exported closures run with the cup as receiver and capture their
      cup scope; cup-internal lexical reads bypass the exports view via
      pre-bound slots; internal uppercase sends bypass exports through
      the home-map stack. Default-all exports cup globals only;
      exported lowercase names read live top-level slots.
- [x] Diagnostics: `cyclic source load` / `cyclic literal load` (native)
      and `could not load Grappa source`, matching bare-load wording;
      `export` placement diagnostics as above.
- [x] Native mode lowers literal `load … as` through `rt.runCup`
      (binding the sub-unit with `.cup`, emitting the export list and
      local table as the `UnitMeta` literal); bare literal loads now
      lower through `rt.runBare` carrying their recorded meta.
- [x] GC: the cup payload traces its map, root env and record in
      `Context.collect` and releases in `destroy` (runtime unit tests:
      cup values survive forced collection; `test_cups` churn row runs
      2000 allocations then calls an exported closure, both modes).
- [x] `test_cups(root)` in `compatibility.py`, both modes.
- [x] Acceptance: `grappa run examples/cups/report.pn -- 4 8 15 16 oops
      42` prints the skip line and a real mean/spread; with no
      arguments it prints the usage line from the raised record; same
      via `run-native`. `PENDING` headers in `examples/cups/` rewritten.
      Known intentional edge: `grappa check` on a cup file standalone
      fails with the `export` placement diagnostic (a cup is a loaded
      unit by definition); its importer checks clean.

### P5 — closeout

Landed 14 Dec 2026.

- [x] Full `make test` green end to end: `zig test src/binder.zig`
      (26), `zig test src/runtime.zig -lc` (6),
      `tests/compatibility.py` (incl. `test_message_resolution` and
      `test_cups`, both modes) and `tests/tui_ncurses.py`.
- [x] `zig fmt --check src/*.zig` clean; `grappa check
      examples/cups/report.pn` passes under the new syntax.
      `examples/cups/stats.pn` checked standalone fails by design with
      `export is only valid in a loaded file/cup` (a cup is a loaded
      unit; check the importer) — asserted in `test_cups`.
- [x] README's Cups section contains only claims verified by
      execution in both modes; `plans/remediation.md` P3/P4/P5 checked
      off; `NEXT_SESSION.md` rewritten for the compiled-cups track.

## Risks and watch-items

- **Dual-binder drift** is the standing hazard: every behavior fixture
  runs in both modes, and slot allocation must stay identical between the
  interpreter binder and the emitter (including emitter catch-operand
  helpers, which share the enclosing frame).
- **Silent-`nil` masking:** until P3 lands, unresolved names fail far
  from their cause (`expected a number` at a division). Fixture
  diagnostics should assert error sites, not just exit codes.
- **GC lifetime of cup scopes:** after P4 the cup object is the only root
  for its env/exports; trace it like class members or private helpers
  will be collected under churn.
- **Performance:** `run-native` recompiles into a fresh temp cache per
  invocation, so both-mode fixtures dominate suite time; keep the warm
  global cache env from the Makefile when running them.

## Out of scope

Compiled cups (`build-cup`, `grappa_cup_abi`, `.cup` loading), native
extension modules, and continuations — per `plans/cups.md`, these follow
source cups and are not prerequisites for any step above. Hand-written
Zig extensions share the compiled-cup ABI (one ABI, two producers);
see `plans/extension-api.md` (draft).

---

Prepared and signed,

**Inchemix Team**
13 December 2026
