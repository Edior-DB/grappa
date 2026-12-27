# Binding and naming semantics specification

Status: adopted specification, 13 Dec 2026. This document is normative for
both execution backends (interpreter and native emitter). Where current
behavior is preserved, it says so; where behavior changes, the change is
stated explicitly. Companion specs: [message resolution](message-resolution.md)
for dynamic sends, [unified binder](binder.md) for implementation.
Remediation context: [remediation.md](remediation.md) findings 1–2.

## 1. Terminology

- **Name**: a bare identifier token (`x`, `Fruit`, `run`) with no receiver,
  no arguments, and no path prefix. Receiver-qualified (`obj x`), path
  (`/x`), and indexed (`x(1)`) forms are not names for binding purposes.
- **Binding**: an association between a name and a storage slot in a scope,
  created by a parameter or by an assignment. A binding has a *depth*
  (lexical distance from the referencing scope) and a *slot index* within
  the owning scope's frame.
- **Scope**: the lexical region of one function body (closure, method, or
  constructor), plus one top-level scope per compilation unit. There is no
  block scope: conditionals and loops do not create scopes, and an
  assignment inside a branch binds in the enclosing function scope whether
  or not the branch executes (slot capacity), with value `nil` until the
  assignment actually runs.
- **Unit**: a separately compiled source body — the program, a loaded file,
  an `eval` string, or a cup. Every unit has exactly one top-level scope.
- **Global**: a name stored in the active globals map (see §7), addressed
  dynamically at runtime. Globals are not bindings in any scope.
- **Capture**: a closure retains the env object chain of its defining
  scope. Captured slots are shared and mutable: writes through any alias
  are visible to all readers, and the env outlives its frame (the GC marks
  a closure's parent env).

## 2. Unit kinds

| Unit kind | When | Scope parent | Active globals | Binding order |
|---|---|---|---|---|
| `program` | main file / `-e` | none | program globals | classic (§6) |
| `bare load` | `load "x"` | none (fresh frame) | program globals | classic |
| `eval` | `"<src>" eval` | none — eval sees no caller locals | caller's active map | classic |
| `cup` | `load "x" as y` | none (fresh frame) | cup globals while cup code executes (§7) | pre-bound (§6) |

Capture never crosses a unit boundary: a loaded file's scopes are rooted at
its own top-level frame, never at the importer's. `eval` units run with
`self` = lobby (preserved current behavior in both backends), not the
caller's `self`, and with no lexical access to the calling frame.

## 3. Creating bindings (assignment targets)

For a bare-name assignment target, classification is, in order:

1. **Existing binding wins.** If the name resolves (nearest scope first,
   including parameters) to a binding in the current scope chain, the
   assignment writes that slot. Assignment therefore *never shadows* an
   outer lowercase binding from an inner scope; parameters are the only
   way to shadow. (Verified: `x = 1; f = (): x = 99.` writes the outer `x`.)
2. **Parameters are always bindings.** Every parameter occupies a slot in
   its function's scope, in signature order, regardless of case.
   Duplicate parameter names are a diagnostic (`duplicate argument name`).
3. **Uppercase-initial names are globals.** If the first character is an
   ASCII uppercase letter, no local binding is created; the assignment
   defines/overwrites the entry in the active globals map. This applies
   even with no `create` context (e.g. `X++` reads the global).
4. **Lowercase creation.** Otherwise, in a *create* context (any
   assignment operator, including compound `+=` etc.), a new binding is
   created in the current scope. Compound assignment to a previously
   unbound lowercase name therefore binds it (slot `nil`) and then fails
   arithmetically on `nil` at runtime — preserved current behavior.
5. **Lowercase non-create.** In a non-create context (`++`/`--`
   increment), an unbound lowercase name is a bind-time diagnostic:
   `unknown assignment target`. Indexed assignment requires exactly one
   key (`indexed assignment requires one key`); anything else as a target
   is `invalid assignment target`.

Typed parameters use `name=Type` in signature position; defaults use
`name:=literal` and **must be literals** (`expected a literal default
value` otherwise) — defaults never reference enclosing bindings, in any
unit kind.

## 4. Reading a name

1. Bare `self` with no arguments yields the frame's `self` before any
   binding lookup. A binding named `self` can be written (rule 3.1/3.4)
   but bare reads of `self` always return the receiver.
2. If the name resolves to a binding (per §6 timing), the read is a slot
   read at the recorded depth/index. A query on such a read (`x?`) tests
   the *slot value's* truthiness, not message existence.
3. Otherwise the read is a dynamic message send to the frame's `self`,
   resolved per [message-resolution.md](message-resolution.md). There is
   no bind-time error for unresolved reads; unresolved reads that miss
   everywhere evaluate to `nil` (classic fallback, preserved).

## 5. Method and class definitions are not bindings

`Receiver name = (args): body.` defines a member on the receiver's class;
the name is not bound in the current scope. The closure body is a child
scope of the current scope, and the receiver expression is bound in the
current scope. Class constructors `(args): ...` are likewise child scopes
flagged as constructors (their result is discarded; the instance is
returned). `catch` operands and handlers do **not** create scopes beyond
any closure they contain.

## 6. Order rules (the decision)

**Registration-before-value (all units).** For an assignment, the target
binding (if created) is registered before the value expression is bound.
Consequence: a closure assigned to `fact` may recursively reference
`fact` in every unit kind (preserved current behavior).

**Classic units (`program`, `bare load`, `eval`): source-order binding.**
Names are registered as the binder walks the unit in source order.
A closure body referencing a lowercase name whose first assignment appears
later in the same scope does not resolve lexically; it becomes a dynamic
send (rule 4.3). This is the original compiler's single-pass behavior and
is preserved byte-for-byte for compatibility.

**Cup units: pre-bound (order-independent).** Before any expression in a
cup unit is bound, every assignment target that would create a binding
under §3 — in every scope of the cup unit — is registered. Forward
references and mutual recursion between cup functions therefore resolve
lexically to slots (`nil` until the assignment executes, shared
thereafter). Pre-binding never creates bindings across a nested-function
boundary: an inner scope's pre-registration stops at its own body.

Rejected alternative: order-independent binding for classic units too.
It would change observable classic behavior (e.g. a loaded `Mean` calling
a later `sum` would start succeeding) and diverge from the original
compiler; if ever wanted, it is a language change requiring its own
sign-off and original-fixture re-verification, not a bug fix.

## 7. Globals, lobby, and cup globals

- The program globals map is seeded once with the kind classes and
  builtin objects (`Lobby`, `NilKind`, `TUI`, `relalg`, `gitStatus`,
  `systemCLI`, `shell`, …). Uppercase assignment (rule 3.3) writes this
  map; lobby sends read it (message-resolution step 3a).
- A cup executes with a **fresh globals map**, seeded with exactly the
  same builtin entries as the program map (kind classes, builtin
  objects, `Lobby`, `NilKind`, `TUI`, `relalg`, `gitStatus`, `systemCLI`,
  `shell`, …) plus the startup values `ARGV` and `Env` (shared
  read-only/reference values from program startup) but *not* copying any
  importer user globals. `shell` is the shared builtin `CLI` receiver,
  not a fresh one; a cup that needs isolated receiver state creates its
  own `CLI()` as usual. During cup execution the cup map is the active
  map: uppercase assignments inside the cup define cup globals, and
  uppercase reads that miss cup bindings resolve against the cup map
  first. The lobby object itself is shared; only the map is swapped
  (restored on any exit, including errors).
- **Home map rule.** The active globals map follows the currently
  executing closure's defining unit, as a stack: entering a closure
  defined in a cup unit makes that cup's map active for the duration of
  the call (including nested calls to closures of other units, which
  push their own home map — the program map for classic units); leaving
  restores the caller's map on every exit path. Top-level execution is
  governed by its unit kind. This is what makes cup-internal dynamic
  reads see unfiltered cup globals (see message-resolution.md step 3b
  for the matching send-side rule) while outside code keeps seeing the
  program map.
- After loading, the cup object retains its globals map, its top-level
  `Env`, and the binder's top-level local name table (`name ->
  slot_index`). Dynamic sends to the cup are filtered by its exports view
  (message-resolution step 3b): an exported uppercase name reads the cup
  globals map; an exported lowercase name resolves through the local name
  table to `cup.env.values[slot_index]`, so later writes stay live.
  Lexical reads inside cup closures use cup bindings directly and are not
  export-filtered.

## 8. Load identity and the first-load rule

Resolution (upward search, `.pn` extension, path canonicalization) and
load-once caching are keyed by resolved path, shared between bare and
cup loads. A path's **first load determines its unit kind for the whole
process**:

- Cup first, then bare: the bare load returns the cached cup execution
  result and does not merge anything into the program globals.
- Bare first, then `as`: the cup object wraps the bare execution (its
  frame env and the program globals map). An explicit export list filters
  that view; with no export list the view is the whole program globals
  map at send time. This is a documented wart of the mixed order —
  explicit export lists are the supported way to load `as` a file that
  may already have loaded bare.
- `export` placement. `export` in a `program` or `eval` unit is a
  bind-time diagnostic (`export is only valid in a loaded file/cup`).
  `export` in a bare-loaded file is accepted: it records the export list
  on the cached module, so a later `load "x" as y` honors it cleanly, and
  the bare load itself still merges uppercase globals into the program
  lobby as classic compatibility requires.

Cyclic loads (a path already on the active load stack) are errors in both
forms (`cyclic source load` / `cyclic literal load`), as are missing
files. A failed load caches nothing and may be retried.

## 9. Escape rules

From a classic unit, exactly three things escape to the importer: writes
to the active globals map, member installs and other mutations of
pre-existing objects, and the unit's last value (the `load`/`eval`
result). Locals escape only when captured by a closure that itself
escapes. From a cup unit, the cup object escapes (exports view per
message-resolution), plus the same object mutations; cup globals never
merge into the program map.

## 10. Normative examples

All rows must hold in both backends; rows 1–9 are current behavior
(frozen by remediation P1 fixtures), rows 10–11 are the cup change.

| # | Program | Result |
|---|---|---|
| 1 | loaded file: `answer = 42` → importer reads `answer` | `nil` |
| 2 | loaded file: `Answer = 42` → importer reads `Answer` | `42` |
| 3 | loaded `Mean` calls earlier lowercase `sum` | works |
| 4 | loaded `Mean` calls later lowercase `sum` | `expected a number` at the division |
| 5 | `getter = (): counter.` … `counter = 5` … `getter()` (one file) | `nil` |
| 6 | `fact = (n): … fact(n-1) …` (self-recursion, one file) | works |
| 7 | loaded lowercase write `counter = 99` vs importer `counter = 0` | importer still `0` |
| 8 | `X = 100; F = (X): X + 1.` → `(F(1), X)` | `(2, 100)` |
| 9 | `x++` unbound | `unknown assignment target` |
| 10 | cup: `Mean` calls later private `sum` | works (pre-bound) |
| 11 | cup: exported closure reads private helper defined after it | works (pre-bound) |

## 11. Non-goals

Block scoping, `let`/`var` declarations, shadow-by-assignment, and any
change to classic-unit behavior. Live `check`-mode validation of literal
loads/evals must produce the same diagnostics as today, now including
cup-kind units for literal `load … as`.
