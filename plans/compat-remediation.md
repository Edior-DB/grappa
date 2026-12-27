# Grappa compatibility remediation plan

Remediation for four of the six divergences in
`reports/compat-triage.md` (a3–a6), with the blast radius from
`reports/original-potion-comparison.md` §2(a). Normative: each section names
the target semantics, every seam by file:line, the fixtures and docs that
change, and the acceptance that pins it. Classic probes below were re-run on
`/tmp/opencode/potion-orig/bin/potion` (16 Dec 2026, `-B` and `-X`, `-I` and
file spellings); current probes on `build/grappa`.

**Status: a6, a5, a4, and a3 landed 16 Dec 2026**, pinned by
`test_compat_cmp_sort` and `test_compat_delete_at` in both execution
modes. Two deliberate deviations from classic, both classic accidents
rather than semantics: a6 keeps the clean `sort: invalid cmp type`
diagnostic instead of classic's segfault on `sort(1)`, and a5 compares a
mixed integer and decimal numerically — classic answers `1` for
`1 cmp 2.0`, `2 cmp 1.0`, and `1 cmp 1.0` alike, comparing tagged bits.
One consequence worth knowing: `first` and `last` route through `at`, so
they answer `nil` on strings, exactly as classic does.

## Freeze decisions (decided 16 Dec 2026)

- **a1 — FROZEN.** Collection `==` stays identity. Classic's structural `eq`
  is not adopted; BOOK §7/§19 keep documenting identity and
  `((1, 2) == (1, 2)) at 0` stays `false`. No seam, no fixture change.
- **a2 — FROZEN.** Table key order stays insertion order. Classic's hashed
  order is an implementation detail; BOOK §7 "table order", §10 first-seen
  relalg order, and the `keys`/`values`/`map`/`distinct` fixtures stay as
  they are. No seam, no fixture change.

Both freezes are recorded in `NEXT_SESSION.md` §"Compatibility remediation"
(around line 231) and need no edit beyond that line already saying FROZEN.

## Probe corrections that override the triage

- **a5 — classic `<=>` is not a spaceship.** `(1 <=> 2, 2 <=> 1, 2 <=> 2)` is
  `(1, -1, 0)` in `-B` and `(true, true, true)` in `-X`; `5 <=> 3` is `-2`
  (`-B`). Only `cmp` is `-1/0/1`. Current `<=>` already matches classic's
  `-B` value (`y - x`) and the triage's "fix `cmp` and `<=>` to −1/0/1" would
  make current *less* classic-compatible. a5 therefore fixes `cmp` only and
  leaves `<=>` as `y - x`; BOOK §19/§20 stay correct for `<=>` and gain the
  `cmp` spaceship.
- **a5 — `cmp` is not a runtime operator in classic.** `1 cmp 2` is the
  message `cmp` on the number `1` (`number.c`), not an infix operator:
  `1.5 cmp 1.0` prints nothing at all (a parse-level failure swallowed by the
  lexer, both backends), `1 cmp 1.0` is `1`, `"a" cmp "b"` is `-1`,
  `(nil cmp nil)` is `nil`, `(true cmp false)` is `0`, `(1,2) cmp (1,3)` is a
  tuple-cmp diagnostic. Current already routes `cmp` through the send path
  (`src/frontend.zig:61,124` token → `src/runtime.zig:1764` binary arm and
  the send fallback at `src/runtime.zig:1818`); the fix adds the method so
  both spellings agree.
- **a3 — call-syntax indexing does NOT change.** Classic `x = "abcd"` /
  `x(1)` is `b` and `x(-1)` is `d` in both backends, while `x at 1` is
  `nil`. Current's `call` already routes string callables to `at`
  (`src/runtime.zig:1928`); the fix must keep `s(i)` character indexing and
  change only the `at` builtin.
- **a6 — `sort(1)` is a classic segfault**, not the `invalid cmp type`
  diagnostic (exit 139, both backends, reproducible). Current diagnoses it;
  keep the diagnosis, do not copy the crash. `sort` and `sort(nil)` are
  ascending in classic and current alike.

## a3 — `String at` answers `nil`; `s(i)` keeps character indexing

### Semantics

- `at` on a string answers `nil` for every index: in range (`"abcd" at 0`
  → `nil`), out of range (`"abcd" at 4` → `nil`), negative (`"abcd" at -1`,
  `"abcd" at -5` → `nil`), and non-integer (`"abcd" at 1.0`,
  `"abcd" at "1"` → `nil`). No bounds check survives on this path; the
  answer is unconditionally `nil`.
- Call-syntax indexing is unchanged: `s(i)` is `at`-equivalent character
  indexing with negative indices from the end (`x(1)` → `b`, `x(-1)` → `d`),
  out-of-range and non-integer → `nil`.
- Tuple/table/`Bytes` `at` unchanged. `"abcd" slice(1)` unchanged (`bc`).
- `at` stays a supported message on strings (`src/runtime.zig:2057`), so the
  send resolves and answers `nil` rather than failing `unsupported message`.

### Seams

- `src/runtime.zig:1685-1690` — the `text(container)` branch of `at`: delete
  the `normalizedIndex`/`utfOffset`/`ownText` body and `return .nil`.
- `src/runtime.zig:1928-1929` — `call`'s string branch currently delegates to
  `at`; split it so string callables use a character-index helper (the
  removed body, kept under a private name such as `characterAt`) while
  `at` itself answers `nil`. `Bytes` call-syntax keeps delegating to `at`.
- `src/runtime.zig:2057` — `supports` keeps `.at` for strings (no change; the
  line is the anchor that keeps the send legal).
- No frontend or emitter change: `.at` is an ordinary send in both modes.

### Blast radius

- `BOOK.md:277` — the §6 example `("abc" length, "abc" at 1, …)` →
  `(3, b, bc, …)` becomes `(3, nil, bc, …)`.
- `BOOK.md:280-281` — the §6 bullet "`at i` and `s(i)` index by character"
  splits: `at` answers `nil`; `s(i)` indexes by character.
- `tests/compatibility.py` — `ARGV at N` uses (lines 90, 103-104, 202, 249,
  337, 521, 535, 774, 899, 984, 1624, 1647) and `row at "path"` have
  tuple/table receivers and are unaffected. Direct string `at` fixtures:
  line 1711 `lines at 0` is a collection; no fixture indexes a string with
  `at` (grep ` at [0-9-]` and ` at(` over `tests/`), so no expected string
  changes. Re-grep after the edit to confirm none was added meanwhile.
- `README.md:109` — `ARGV at 0` guidance is tuple indexing, unaffected.

### Acceptance

- New fixture in `tests/compatibility.py` (both modes, `invoke("-I", "-e",
  …)` and `invoke("run-native", "-I", "-e", …)`): `x = "abcd"` /
  `(x at 0, x at 1, x at 4, x at -1, x at -5, x at 1.0, x(1), x(-1), x(4))`
  → `(nil, nil, nil, nil, nil, nil, b, d, nil)`; the BOOK §6 example as a
  tuple → `(3, nil, bc, cba, abcd, 97, a, 43981)`.
- Classic cross-check (optional, `ORIGINAL_POTION` set): the same tuple
  renders `(nil, nil, nil, nil, nil, nil, b, d, nil)` in `-B` and `-X`.
- Gate: `make test`.

## a4 — table `delete(key)` answers `nil` and still deletes

### Semantics

- `table delete(key)` mutates the receiver (removes the entry when present)
  and answers `nil`, present or missing key alike. Classic:
  `(x delete("a"), x)` → `(nil, (b=2, a=1))`; `(x delete("z"), x)` →
  `(nil, (a=1, b=2))`.
- Tuple `delete` unchanged: `(1, 2, 3) delete(1)` → `(1, 3)`. Tuple `remove`
  unchanged (`(2, 3)`, receiver intact). `remove` on a table is unchanged
  (still answers the trimmed table, `src/runtime.zig:2740`).
- Missing-key table delete stays a no-op mutation answering `nil`.

### Seams

- `src/runtime.zig:2740-2763` — the `.remove, .delete` arm: keep the shared
  key lookup and `orderedRemove` block, but return `if (cc.table) .nil else
  target` (tuple delete keeps `target`).
- No other seam: `.delete` is a plain builtin entry
  (`src/runtime.zig:2037`) with collection support (`src/runtime.zig:2059`).

### Blast radius

- `tests/compatibility.py:1075` (`log delete(0).`) and `examples/agent.pn:64`
  (`log delete(0)`) discard the result — unaffected.
- `tests/compatibility.py:1059-1085` exercises tuple `delete`/`remove` —
  unaffected.
- `BOOK.md:931` lists `delete` without a return contract; add the return
  sentence there (see Acceptance). §7/§20 need no other change.

### Acceptance

- New fixture (both modes): `x = (a=1, b=2)` /
  `(x delete("a"), x keys, x delete("z"), x keys)` →
  `(nil, (b), nil, (b))`; and `y = (1, 2, 3)` / `(y delete(1), y)` →
  `((1, 3), (1, 3))` unchanged.
- Classic cross-check: `(nil, (b, a))`-shaped table results differ only in
  key order (a2 frozen), so compare the `nil` returns, not the tables.
- `BOOK.md:931` note: "`delete` on a table answers `nil` and mutates; on a
  tuple it answers the trimmed tuple."
- Gate: `make test`.

## a5 — `cmp` is the classic spaceship; `<=>` keeps right-minus-left

### Semantics

- `a cmp b` evaluates to an integer spaceship: `a < b` → `-1`, equal → `0`,
  `a > b` → `1`. Pinned for numbers: `(1 cmp 2, 2 cmp 1, 2 cmp 2)` →
  `(-1, 1, 0)`; `(1 cmp 2) kind` → `Number`.
- Mixed integer/decimal follows classic's coercion: `1 cmp 1.0` → `1`,
  `1.0 cmp 1` → `1` (classic compares the integer `1` against the decimal
  `1.0` as `1 > 1.0` through its number path); implement as
  `number(a) < number(b)` → `-1`, `==` → `0`, else `1` over the shared
  numeric coercion, so integer/integer, integer/decimal, decimal/integer and
  decimal/decimal all answer `-1/0/1` and never `nil`.
- Strings compare by bytes: `"a" cmp "b"` → `-1`, `"b" cmp "a"` → `1`,
  `"a" cmp "a"` → `0` (classic agrees in both backends).
- `nil cmp nil` → `nil` (classic); `true cmp false` → `0` (classic's
  boolean fallthrough). Pin both as `nil`/`0` rather than inventing an order.
- `<=>` is unchanged: `5 <=> 3` stays `-2` (`y - x`) on integers
  (`src/runtime.zig:1764`), `2.5` on decimals (`src/runtime.zig:1818`),
  `nil` for non-numbers, method lookup first. BOOK §19/§20 keep their
  right-minus-left text for `<=>`.
- `cmp` remains usable as a message send (`1 cmp 2`) and the parser token
  (`src/frontend.zig:61,124`) keeps binding at precedence 4
  (`src/frontend.zig:1064`) with continuation handling at
  `src/frontend.zig:584`.

### Seams

- `src/runtime.zig:1764` — integer arm: `.cmp => return .{ .integer =
  std.math.order(x, y).compare(.lt, .gt) }` shaped as `-1/0/1` (or an
  explicit `if (x < y) -1 else if (x > y) 1 else 0`), replacing `y -% x`.
- `src/runtime.zig:1818` — decimal arm: same −1/0/1 rule replacing `y - x`.
- `src/runtime.zig:1805-1807` — the number coercion already handles mixed
  operands before the decimal switch; keep it so `1 cmp 1.0` hits the
  decimal arm.
- `src/runtime.zig:2037`-adjacent builtin table (`builtin_names`,
  `src/runtime.zig:2022-2049`) and `supports` (`src/runtime.zig:2053-2060`):
  no new builtin; `cmp` is the binary operator, reached before the method
  lookup at `src/runtime.zig:1796-1801`, so the string and nil arms need an
  explicit pre-number branch in `binary` (after the `equal`/`plus` branches)
  that answers bytes order for two strings and `nil` for nil/boolean pairs
  before the `number(a) orelse fail` line.
- No frontend/emitter change; `.cmp` already lowers in both modes
  (`src/interpreter.zig:576`).

### Blast radius

- `BOOK.md:919` — §20 operator table row gains `cmp`: "`cmp` is the
  spaceship `-1/0/1`; `<=>` is `y - x` (`5 <=> 3` is `-2`)".
- `BOOK.md:896-897` — §19 "`<=>` subtracts left from right" stays true for
  `<=>`; add a neighbouring bullet "`cmp` is the spaceship: `1 cmp 2` is
  `-1`" so the two are not confused.
- `grep -rn 'cmp' tests/` is empty today; no fixture changes. Re-grep after
  the edit.

### Acceptance

- New fixture (both modes): `(1 cmp 2, 2 cmp 1, 2 cmp 2, (1 cmp 2) kind,
  1 cmp 1.0, 1.0 cmp 1, "a" cmp "b", "b" cmp "a", "a" cmp "a", nil cmp nil,
  true cmp false, 5 <=> 3, 5 <=> 3 kind)` →
  `(-1, 1, 0, Number, 1, 1, -1, 1, 0, nil, 0, -2, Number)`.
- Classic cross-check: `(1 cmp 2, 2 cmp 1, 2 cmp 2)` → `(-1, 1, 0)` and
  `5 <=> 3` → `-2` in `-B`; `<=>` in `-X` is `true` and is not compared.
- Gate: `make test`.

## a6 — a non-boolean `sort` comparator fails

### Semantics

- `sort` accepts no argument, `nil`, `true`, or `false`: absent/`nil`/`true`
  ascending, `false` descending — classic and current agree
  (`(1, 2, 3)` / `(3, 2, 1)`).
- Every other comparator kind fails with the classic diagnostic
  `sort: invalid cmp type` through `ctx.fail`, i.e. an ordinary runtime
  failure (catchable, exit 1 with the `<site>: sort: invalid cmp type`
  prefix). Classic prints `** sort: invalid cmp type` and exits 2; current's
  channel prints its own prefix and exits 1, which is the existing failure
  contract (`plans/errors.md`), not a new one.
- `sort(1)` is diagnosed the same way. Classic segfaults (exit 139); the
  crash is not reproduced.
- Bare `sort` (lobby) keeps answering `nil` (classic agrees); `sort` on a
  table is a no-op slice as today.

### Seams

- `src/runtime.zig:2804-2811` — the `.sort` arm: before slicing, validate
  `input`; `if (input != .nil and input != .boolean) return ctx.fail("sort:
  invalid cmp type");`. `arg(...)` default is already `.nil`
  (`src/runtime.zig:2725` pattern), so an absent argument passes.
- `src/runtime.zig:2038` — `ins_sort` aliases `.sort`; it inherits the check
  with no extra seam.
- No frontend/emitter change.

### Blast radius

- `tests/compatibility.py:56` uses `values sort(true)` — passes.
- `BOOK.md:321-326` (§7) uses `sort` and `sort(false)` — passes; add one
  sentence "any other comparator is `sort: invalid cmp type`".
- `BOOK.md:901` (§19) "`sort` is ascending; pass `false` to reverse" — add
  "`nil`/`true` are ascending; any other argument is an error".
- No fixture passes a non-boolean; re-grep `sort(` after the edit.

### Acceptance

- New fixture (both modes): the three accepted forms render `(1, 2, 3)`,
  `(1, 2, 3)`, `(3, 2, 1)`; `x sort(0)`, `x sort(2)`, `x sort(0.0)`,
  `x sort(1)`, `x sort("no")` each exit nonzero with `sort: invalid cmp
  type` on stderr and leave `x` unchanged (`(3, 1, 2)`).
- Classic cross-check: `x sort(0)` prints `** sort: invalid cmp type` in
  `-B` and `-X`; `sort(1)` is excluded (classic crash).
- Gate: `make test`.

## Implementation order

Cheapest first, one gated step at a time; each step ends with the full
`make test` green before the next starts.

1. **a6** — one guard in the `.sort` arm (`src/runtime.zig:2804`), one
   fixture, two BOOK sentences.
2. **a5** — two operator arms (`src/runtime.zig:1764,1818`) plus a
   string/nil pre-branch in `binary`, one fixture, BOOK §19/§20 rows.
3. **a4** — one return value in the `.remove, .delete` arm
   (`src/runtime.zig:2740`), one fixture, one BOOK §20 note.
4. **a3** — split `at` from character indexing (`src/runtime.zig:1685`,
   `src/runtime.zig:1928`), one fixture, BOOK §6 example and bullet; the
   largest blast radius and the only step that touches call syntax.
