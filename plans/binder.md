# Unified binder architecture specification

Status: adopted specification, 13 Dec 2026. Implementation design for
[binding.md](binding.md): one binder produces every binding decision for
both backends. Remediation context: [remediation.md](remediation.md) P2.

## 1. Problem

Binding decisions are currently computed twice, in parallel code that must
be kept in lockstep by hand:

- the interpreter's `Binder` (`src/interpreter.zig`), a pre-pass over the
  unit that records `(*Node) → Local` decisions in `Unit.locals` and
  per-function slot counts;
- the emitter's `Function` (`src/emitter.zig`), which registers locals
  *while emitting code*, resolving names against live emitter state.

Both implement the same rules (capitalization classification, source-order
registration, params-first slots) — see binding.md §3/§6. Any semantic
change (notably cup pre-binding) currently has to be made in both places
with identical slot allocation, or the modes diverge silently.

## 2. Design

A single binder module, `src/binder.zig`, linked into the host `grappa`
binary (it runs at compile time in both modes: interpreter preparation and
native generation both happen in the host; generated programs never
contain binder code, so the `@embedFile` module list in `src/main.zig`
does not change).

The binder consumes a parsed unit (AST from `frontend.zig`) plus a unit
kind from binding.md §2 and produces, per unit:

- `locals`: map from `*Node` to `Local{depth, index}` for every name node
  the binder resolves lexically (reads *and* write targets), exactly the
  decisions the interpreter evaluator consumes today;
- `topLocals`: for cup units, the top-level local name table (`name ->
  slot_index`) the cup object retains, so `export` lists naming lowercase
  bindings resolve against `cup.env.values[slot_index]` (binding.md §7);
- `functions`: map from function `*Node` to its slot count and parameter
  metadata (today: interpreter `Function.slots`; emitter
  `locals.count()` after emission);
- diagnostics via the existing `frontend.Diagnostic` channel, with
  byte-identical messages and locations (spec: binding.md §3.5, §11).

Backends consume decisions and make **no** binding judgments of their own:

- The interpreter evaluator already works this way (map lookups); its
  `Binder`/`Unit.bind` code is deleted in favor of the shared module.
- The emitter stops registering locals during emission. Its `resolve`
  and `target` functions become lookups into the decision maps (plus
  emission-only state: temp registers). Emission order no longer affects
  binding: the whole unit — including literal-load and literal-eval
  sub-units, each bound as its own unit with the kind from binding.md §2 —
  is bound before any code is generated for it.

## 3. Scope model

The binder builds a scope tree mirroring function nesting in the AST:
the unit top scope, one child scope per closure/method/constructor body,
parent-pointered. `catch` operands/handlers introduce no scope (their
contents bind in the enclosing scope; a handler closure is a normal child
scope). `depth` in a decision is the scope-tree distance to the owning
scope — a purely lexical quantity, independent of the call stack — which
the runtime env chain mirrors at execution.

Per scope, slot allocation is deterministic and backend-independent:
parameters first in signature order (duplicates rejected by
`syntax.signature`, unchanged), then bindings in registration order.
Registration order is the only difference between unit kinds (§4).

## 4. Algorithms

**`classifyTarget(name, scope_chain, create)`** — the single source of
truth for binding.md §3, returning one of: existing slot (nearest scope
containing the name), global, new slot in current scope (only if
`create`), or diagnostic `unknown assignment target`. Both the
registration walk and validation of non-create targets (increments,
indexed assignment key-count checks) go through it.

**Classic mode** (program / bare load / eval): walk the AST in source
order as today — an assignment registers its target (create context)
*before* its value is visited (binding.md §6 registration-before-value);
a closure node's body is bound at the point the node is visited, against
the parent scope's registrations *as of that point*. This reproduces
current decisions exactly, including forward-reference→dynamic outcomes.

**Cup mode**: per scope, first run a pure collection walk over the scope
body that registers every target `classifyTarget(·, create=true)` would
create — descending into sequences, tuples, call argument lists,
branches, loops, pipelines, and catch operands, but **not** into nested
function bodies (each nested scope runs its own collection when bound).
When descending into `.tuple` nodes and call argument lists, `tableEntry`
keys (`(a=1)`) and `namedArg` targets (`foo(bar=1)`) MUST be skipped so
they do not create bogus local variable slots. Then run the normal walk;
in cup mode it registers nothing new at the top-of-scope level. All other
rules (classification, params, defaults, diagnostics) are identical.

**Defaults and signatures** stay in `syntax.zig` (literal-only defaults,
typed parameters, duplicate rejection). Default-value nodes are leaves
(no names to decide), visited in the enclosing scope as today.

**Sub-units**: literal `eval` binds as a classic unit; literal bare
`load` as classic; literal `load … as` as cup. `check` mode uses the
same binder with literal validation enabled, as today. This replaces the
parallel recursion in the interpreter's `checkLiteral` and the emitter's
`module()` with one path.

## 5. Backend touchpoints (must not re-decide)

- Interpreter `Evaluator.message`/`target` and `probeCli` read decisions
  from the map (unchanged shapes).
- Emitter `message`, `target`, `probeCli`, and `emitClosure` read
  decisions; the emitter's generated catch-operand helper functions share
  the enclosing frame by pointer, so decisions recorded against the
  enclosing scope apply inside helpers unchanged (verify against the
  `test_errors` native fixtures).
- `Frame.prepare` slot counts come from the binder's `functions` map in
  both backends; env layout is a binder-owned contract, not re-derived
  per backend. Cup objects retain the binder's `topLocals` table
  (binding.md §7) so explicit export lists can name lowercase bindings.

## 6. Migration sequence (each step gated by full `make test`)

1. Land binding.md §10 rows 1–9 as both-mode fixtures (remediation P1) —
   the golden master for classic-mode equivalence.
2. Create `src/binder.zig` in classic mode; switch the interpreter to
   it; delete `interpreter.zig`'s Binder/Unit binding logic.
3. Switch the emitter to decision lookups; delete emitter-side
   registration (`Function.locals`, `resolve`).
4. Add cup mode (§4) behind the unit-kind flag; no observable change
   until `load … as` parsing lands (remediation P4).

## 7. Acceptance

- Full suite green (`make test`: compatibility + ncurses TUI) at every
  step, on the zig version in use; `zig fmt --check src/*.zig` clean.
- Binding.md §10 table passes in both modes at every step (rows 10–11
  once P4 enables cups).
- No backend file contains a second copy of classification rules:
  `isUpper` target classification appears exactly once, in `binder.zig`.

## 8. Non-goals

No frontend/AST changes, no runtime `Env`/`Frame` layout changes, no
slot-allocation changes in classic mode, and no new diagnostics wording.
