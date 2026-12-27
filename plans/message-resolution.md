# Message resolution specification

Status: adopted specification, 13 Dec 2026. Normative for `rt.send`,
`rt.hasMessage`, and the CLI command-fallback predicate in
`src/runtime.zig`, in both execution modes (the runtime is shared; the
interpreter and emitter route differently to the same functions).
Binding questions (what is a local vs. a dynamic send) are owned by
[binding.md](binding.md). Remediation context: [remediation.md](remediation.md)
finding 2.

## 1. The resolution algorithm

Sending message `name` with argument list `args` (or `null` for a bare
read) to receiver `recv` resolves in exactly this order. The first step
that produces a value or callable wins; steps marked *preserved* are
current behavior frozen for compatibility.

1. **Relational algebra.** If `recv` is relalg-extended and `name` is a
   relalg operation, dispatch it. *(Preserved; already first in both
   `send` and `hasMessage`.)*
2. **Method lookup.** Search the receiver's class chain (instance type,
   parents, metaclass members for metaclass receivers). If found:
   - a closure called with arguments whose arity is 0 is invoked with no
     arguments and its result is then called with the original arguments
     (preserved "tuple-call" behavior);
   - otherwise call it when `args` is present, or return it as a value
     for a bare read.
3. **Scope lookup, by receiver kind.** *(Cup arm is new; lobby arm
   preserved.)*
   - `recv` is the **lobby**: look up `name` in the *active* globals map
     (program map, or the cup map while a cup unit executes —
     binding.md §7). Hit → call if `args` present, else return the value.
   - `recv` is a **cup**: look up `name` in the cup's exports view — the
     name is present in the cup scope/globals **and** exported (explicit
     list, or default-all when the cup has no export statement; default-all
     covers cup globals only). An exported uppercase name reads the cup
     globals map; an exported lowercase name resolves through the binder's
     top-level local name table to `cup.env.values[slot_index]`, so later
     writes stay live. Hit → call with the cup as receiver, else return
     the value. A miss continues to step 4 and **never** reaches step 5:
     cup sends cannot observe lobby (or importer) globals. This is the
     privacy boundary.
     *Internal-bypass exception:* a send to a cup issued from within that
     same cup's own executing closures (the home-map rule, binding.md §7)
     bypasses the exports filter and sees the full cup globals map;
     sends from any other execution context — including top-level program
     code — are filtered. This is what keeps private *uppercase* helpers
     reachable from exported cup functions (private lowercase helpers are
     reached lexically via pre-bound slots and never pass through here).
   - any other receiver: skip this step.
4. **Builtin names.** If `name` is a builtin (`print`, `number`,
   `integer`, `decimal`, `kind`, `length`, …):
   - `extend` is dispatched to the builtin path unconditionally
     (preserved quirk: the builtin itself validates extendability);
   - else if the builtin *supports* `recv`, run it on `recv`;
   - else if `recv` is a CLI receiver and this is a bare read
     (`args == null`), fall through to step 6's CLI handling
     (preserved: a bare word on a CLI receiver is a command candidate,
     not a lobby builtin);
   - else if the builtin supports the lobby, run it on the lobby.
     This is how conversions and lobby utilities work on any receiver.
5. **Globals fallback (non-cup receivers only).** *(Step preserved for
   compatibility; cup exclusion new.)* Look up `name` in the active
   globals map regardless of receiver kind; call if `args` present, else
   return the value. Rationale for keeping it: classic Potion delegates
   missed messages to the lobby, and existing scripts/fixtures observe
   it (`5 Answer` returning a global is current, suite-visible behavior).
   The privacy-sensitive case — named scopes with selective visibility —
   is the cup, handled at step 3b. Removing step 5 wholesale would be a
   language change requiring original-fixture re-verification; it is not
   part of this spec.
6. **CLI command namespace.** A CLI receiver that reaches here treats the
   message as a command invocation (`cli.missing` path, preserved
   ordering relative to steps 4–5 for bare reads).
7. **Miss.** Return `nil`. There is no error for an unresolved message
   (classic semantics, preserved). Note the masking consequence:
   misspellings and unbound forward references surface later as type
   errors (`expected a number`) or not at all; diagnostics for *cup*
   misses (non-exported name) are likewise `nil` by design, while
   load-time cup errors (cyclic, missing file) are real failures.

## 2. `hasMessage` must mirror `send`

`recv ?name` (no arguments) returns whether resolution steps 1–5 would
find a callable/value — i.e. everything except the step 6 CLI-command
interpretation and the step 7 `nil` miss. Consequences, all normative:

- `hasMessage(cup, exported)` is true iff the name is exported and
  present; a private cup name is `false` even though cup-internal lexical
  reads can reach it (binding.md §7).
- `hasMessage(5, "Answer")` becomes `true` when `Answer` is a global
  (step 5). **This changes current behavior**: today `hasMessage` only
  consults globals for the lobby receiver, so query and send disagree.
  The change is deliberate and must land with a fixture pinning it in
  both modes.
- `hasMessage(lobby, name)` continues to include the globals map
  (subsumed by steps 3a/5).

`recv ?name(args)` returns `nil` without sending when `hasMessage` is
false; otherwise it sends and calls. A query on a *lexically bound* bare
name (`x?` where `x` is a local) is not message resolution at all: it
tests the slot value's truthiness (binding.md §4.2).

## 3. CLI command fallback predicate

The syntax-level command dispatch (`shell ls -l`, bare words on CLI
receivers) is **not** message resolution and is unchanged by this spec.
Its guard predicate (currently `usesCommandFallback`: CLI receiver, not
`hasMessage`, name not in globals) must be redefined in terms of steps
1–4 plus an explicit globals-presence test, so that its *effect* is
identical before and after the §2 `hasMessage` change. On a `CLI`
receiver the predicate blocks command fallback only on relalg methods,
class methods (`lookupMethod`), `extend`, CLI-supported builtins (`run`,
`start`, `pipe`, `streaming`, and universal methods), and globals. It
excludes lobby-only builtins (`read`, `eval`, `load`, `items`, `list`,
`table`, `raise`, `number`, `integer`, `decimal`, `here`), so
`shell read -r line` and `c eval "echo hi"` dispatch as commands,
matching zero-argument `shell read` and [cli.md](cli.md) line 17. Conformance gate: the existing command-dispatch and
bash-context fixtures in both modes; if any case changes, the predicate
is wrong, not the fixtures.

## 4. Implementation requirement: one resolution core

`send` and `hasMessage` currently encode overlapping logic in two
functions over `runtime.zig`, which is how they drifted apart. This spec
requires factoring resolution into a single helper (e.g. a
`resolve(ctx, recv, name)` returning a tagged result — method / scope
value / builtin / cli / none — consumed by a `supports`-style check for
`hasMessage` without performing calls) used by both entry points. The
cup branch (step 3b) and its step-5 exclusion are implemented inside
that helper, nowhere else. The context also tracks the stack of home
globals maps (binding.md §7) — pushed/popped on closure entry/exit in
the shared `rt.call` paths for both interpreted and native closures —
so step 3b's internal-bypass rule can test "is the innermost home this
cup". No other ordering changes are permitted without amending this spec.

## 5. Conformance cases

| Case | Required result |
|---|---|
| `5 Answer` / `5 ?Answer`, `Answer = 42` defined | `42` / `true` |
| `n = nil; n Answer` (global value) | `42` |
| `nosuchname`, `nosuchname(1, 2)` | `nil`, exit 0 (preserved) |
| `cup exported` hit, bare read and call | value / called with cup as `self` |
| `cup ripen` exported lowercase top-level binding, then `ripen = …` reassigned | new value (live through `cup.env.values[slot_index]`) |
| default-all cup with a top-level loop counter | counter is not exported (`cup ?i` is `false`) |
| `cup private` send from outside | `nil` even if a same-named lobby global exists |
| private uppercase helper read from an exported cup closure | works (internal bypass, home map) |
| `cup ?private` from outside | `false` |
| `cup ?exported` from outside | `true` |
| `cup kind`, `cup extend …` | builtin/object behavior unaffected by exports view |
| `lobby ?global`, `lobby global` | `true`, value (preserved) |
| CLI receiver bare word matching a global name | command namespace still loses to the global via the existing predicate (path preserved) |
| relalg-extended receiver, relalg operation name also a global | relalg wins (step 1, preserved) |

## 6. Non-goals

No `NoMethodError`-style failures for misses, no removal of the step-5
fallback, no changes to command-send syntax or `probeCli` precedence,
and no export-*syntax* decisions beyond the placement rule above (owned
by binding.md §7–8 and `plans/cups.md`).
