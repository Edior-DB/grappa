# Project review — 18 Dec 2026

A read-only pass over the tree after the compat remediation landed. Nothing
in this report is implemented; every item below is a proposal awaiting the
maintainer's approval.

Evidence: the full `make test` gate is green (26 binder,
28 runtime, `compatibility.py`, `tests/tui_ncurses.py`), `zig fmt --check
src/*.zig` is clean, and `tests/compatibility.py` alone was timed at
**34m16s** (`user` 33m37s — it is CPU-bound compilation, not sleeping).

## 1. Correctness

### 1.1 `slice` on a string corrupts the slice when `end < start` (high)

`src/runtime.zig:2373` adds the two bounds when `end < start` and then
treats the sum as an absolute end index:

```zig
const effective_end = if (start >= 0 and end >= 0 and end < start) start +| end else end;
```

Measured on the current build:

| expression | result | expected |
| --- | --- | --- |
| `"abc" slice(2, 1)` | `c` | empty (or `bc`, but not one char) |
| `"abcdef" slice(4, 2)` | `f` | empty |
| `"abcdef" slice(5, 2)` | `f` | empty (endpoint past start) |

It also disagrees with the tuple arm twelve lines below, which is
order-insensitive (`(1,2,3) slice(1, 9)` is `(2, 3)`). No fixture covers a
reversed string range, and the original comparison never probed one
(`reports/original-potion-comparison.md` lists only `"abcd" slice(1)`).
Proposal: make the string arm order-insensitive like the tuple arm (the
range runs from the lower to the higher bound), pin both arms in a small
new fixture, and state the rule in BOOK §7/§19.

### 1.2 Float division and `sqrt` produce NaN/inf silently (medium, policy)

`1 / 0` fails `division by zero`; `1.0 / 0` is `inf`, `0.0 / 0.0` renders
`-nan`, `1 % 0.0` is `nan`, `0 ** -1` is `inf`, and `(-4) sqrt` is `nil`
while `0 sqrt` is `0.0`. Each is defensible in isolation, but the language
has no stated rule, no fixture, and no book row. Proposal: decide one
policy (IEEE for decimals, as now, documented; or fail on a zero divisor in
both kinds), pin it, and add the row to BOOK §2/§19. A `nan` value that
prints as `-nan` and compares equal to nothing is a classic trap worth a
sentence either way.

### 1.3 The book's own examples are not all executable

BOOK.md's header promises "every example in this book runs", and
`reports/original-potion-comparison.md` records that a sub-agent ran every
fenced block once. Since then `csv`, `cmp`, `sort` and `at` changed. The
book now holds 102 fences, 46 of them `potion`. Proposal: a small
`tests/book.py` that extracts ```` ```potion ```` blocks, runs each in both
modes, and asserts the value named in the following prose where it is a
single literal — wired into `make test`. That converts the promise into a
gate instead of a memory. (It is also the cheapest guard against the
`csv`/`/process` documentation gap recurring.)

### 1.4 A `#` comment or banner inside a shell string

Not verified — flagged for a probe. `BOOK.md` §15 warns that a bare
`--flag` is a decrement, so the command parser already rewrites argument
spellings; a `#` inside `shell "…"` deserves one fixture if it does not
already have one (`test_bash_context`). Low priority; listed so the next
pass checks it rather than assuming.

## 2. Test suite

- **Wall time.** 34 minutes for `compatibility.py` alone, with `user` ≈
  `real`: the cost is `run-native`/`build`/`build-cup` compiles (57
  `run-native` spellings, 8 `build*`). Two independent gates cannot run
  concurrently (they share the Zig cache), so every gate blocks a session
  for the better part of an hour. Proposal: a `make test-quick` that skips
  the compiled-mode fixtures, plus a `POTION_TEST_FILTER=<substring>`
  environment variable in `compatibility.py` so a single fixture can be run
  in seconds. Both are small and would have saved most of the 16 Dec
  reruns.
- **Fixture order is hand-maintained.** `main()` calls seventeen fixtures in
  a literal list at `tests/compatibility.py:2232`; a new fixture is
  invisible until someone remembers to add the call. Proposal: register
  fixtures in a list of `(name, function)` and iterate, so registration is
  the only step.
- **No regression corpus from the comparison.** The 65-snippet differential
  in `reports/original-potion-comparison.md` lives only in prose. Proposal:
  move the surviving snippets into a fixture (`test_original_parity`) that
  runs with and without `ORIGINAL_POTION`.
- **`examples/` is not exercised by `make test`** except through
  `test_cups`. `examples/agent.pn` and `examples/browser.pn` are the
  showcase; a `check` pass over every `examples/*.pn` in the gate would be
  nearly free.

## 2a. Status (18 Dec 2026)

Landed since this review was written, each in its own commit: §1.1 (the
`slice` fix, `test_compat_slice_ranges`), §2 (the `FIXTURES` registry,
`POTION_TEST_FILTER`, `make test-quick`), §1.3 (`tests/book.py`, in both
gates; it caught two broken examples), §4 (README version and
compatibility statement, memo trimmed to state/protocol/idioms with the
histories in `reports/session-log.md`), §1.2 (the IEEE decimal rule,
documented and runnable), §1.4 (the `#`-in-a-shell-string fixture), and
§3's `intValue` note, the `examples/` check, and the parity fixture
(`test_original_parity`). Still open: the `runtime.zig` split and §5.

## 2b. The site work (18 Dec 2026)

`plans/site.md` is adopted and the first step landed: `site/cups/scan.pn`
and `site/cups/markup.pn`, pinned by `test_site`. `markup.pn` is
Markaby-style — elements return markup, blocks may print through a capture
CLI — with attributes spelled `Attrs("class", "x")` plus `put`, because
`class` is a keyword and `(class="x")` cannot be a literal key
(`test_class_key` records today's behavior). Making `class` an ordinary
identifier in key position is a separate language decision, not a quick
fix: the frontend, the binder's `tableEntry`, and both backends are
involved. The generator, `make site`, and the Pages workflow remain.

## 3. Code shape

- `src/runtime.zig` is 3,587 lines and holds the builtin table, the value
  model, and every arm. The compat round added three arms in a day; the
  next additions will keep landing there. Proposal (no urgency): split the
  builtin arms into `runtime/collections.zig`, `runtime/strings.zig`,
  `runtime/streams.zig` behind the existing `Context`, keeping
  `runtime.zig` as the value model. This is mechanical but touches every
  line of the arms; it should be its own gated step with no behaviour
  change.
- `intValue` takes a `usize` (`src/runtime.zig:2330`), which made the `cmp`
  arm fail to compile with `-1` and cost a build cycle. Proposal: a
  signed-returning constructor or a `spaceship` helper shared by the arm
  and the emitter.

## 4. Documents

- `README.md` says "Open compatibility work includes continuations and some
  library behavior". After this round the library divergences are frozen or
  fixed; the sentence should name continuations only, and point at
  `plans/compat-remediation.md` for the two frozen items (a1, a2).
- `README.md:9` says Zig 0.17.0; the tree is built and tested on 0.17.1.
- `plans/extension-api.md:10` records "probe on Zig 0.17.1", so the two
  documents disagree about the supported version. Pick one and say it in
  both places.
- `NEXT_SESSION.md` is 304 lines and now carries three session histories,
  the protocol, and the idioms. Proposal: move the 14–16 Dec histories into
  `reports/session-log.md` and keep the memo to state, protocol, and idioms
  — it is read at the start of every session.
- `reports/original-potion-comparison.md` §3 needs a rebuild of the
  original binary (the binary was removed at `/tmp/opencode/potion-orig/`)
  before its probes can be re-run; the report itself records how.

## 5. Unscheduled work already recorded

Unchanged from the memo, restated so this review is self-contained:
a truly persistent Bash shell per receiver, Potion-side inspection of shell
variables, TUI multi-view, and suite speed (item 2 above). Continuations
stay parked on the maintainer's 16 Dec lean.

## Suggested order

1. §1.1 `slice` (a real bug, one-line fix, one fixture).
2. §2 `test-quick` + `POTION_TEST_FILTER` (pays back on every later gate).
3. §1.3 `tests/book.py` (turns the book's promise into a gate).
4. §4 document corrections (cheap, no gate beyond a doc read).
5. §1.2 float policy, then §3 splits, then the rest as appetite allows.
