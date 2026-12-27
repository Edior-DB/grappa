# Triage: six candidate compatibility bugs (a1–a6)

Date: 16 Dec 2026. Scope: the six divergences in
`reports/original-potion-comparison.md` §2(a). No code or doc was changed.
Classic binary: `/tmp/opencode/potion-orig/bin/potion` (present, runs).
Current binary: `build/potion` (16 Dec 14:53). Probe scripts:
`/tmp/opencode/pr/*.pn`. Recommendations only — the maintainer decides.

## Probe method (why it matters)

The original prints nothing for a program whose last expression is a
non-literal (`1 + 1`, `x = 5`), prints `Lobby` for a last-expression call
(`print(42)` → `Lobby`), and with `-I` appends a newline to the inspected
value. So the report's snippets were re-run two ways: as a bare last
expression with `-I` (the report's spelling), and wrapped in `print(...)` in
a file. Both agree on all six; the tables quote the `-I` form (the
`print` form agrees except that classic prints `Lobby` for the call).

## Summary

| # | Divergence | Recommendation |
|---|---|---|
| a1 | `(1, 2) == (1, 2)` — classic `true`, current `false` | **freeze as documented incompatibility** — BOOK §7/§19 and a core fixture pin identity equality; classic's structural `eq` is unreachable in this design without a deep-equality rewrite. |
| a2 | table key order — classic hashed, current insertion | **freeze as documented incompatibility** — current order is deterministic and load-bearing for `keys`/`values`/`map`/relalg `distinct`; classic's order is hash-seed order, not a spec. |
| a3 | `"abcd" at 1` — classic `nil`, current `b` | **fix toward classic** — the only item where classic is a clean `nil` and the divergence silently changes string indexing; cost is one BOOK §6 line plus any fixture relying on character `at`. |
| a4 | table `delete` return — classic `nil`, current table | **fix toward classic** — classic returns `nil` for both tuples and tables; current's table-only table return is an inconsistency, and no fixture reads the return value. |
| a5 | `1 cmp 2` — classic `-1/1/0`, current `nil` | **fix toward classic** — `cmp` is a documented number message in classic and current silently answers `nil`; no test or BOOK text uses `cmp`. |
| a6 | `sort(0)` — classic error exit 2, current sorts | **fix toward classic** — a non-boolean comparator is a type error in classic; current silently treats it as truthy, and no fixture passes a non-boolean. |

## a1 — collection `==` is structural in classic, identity in current

| Probe | Classic `-B` | Classic `-X` | Current |
|---|---|---|---|
| `((1, 2) == (1, 2)) at 0` (`-I`) | `true` | `true` | `false` |
| `x = (1, 2) == (1, 2)` / `print(x)` | `Lobby` (call result) | `Lobby` | `false` |
| `(1, 2) == (1, 2)` (`-I`) | `true` | `true` | `false` |
| `x = (1, 2)` / `x == x` (`-I`) | `true` | `true` | `true` |
| `(name="Potion") == (name="Potion")` (`-I`) | `true` | `true` | `false` |

Classic `eq` is deep/structural for tuples and tables; current compares
object identity (same object `true`, equal contents `false`).

Blast radius: BOOK §7 ("Equality is identity for collections … is `false`")
and §19 ("Collections compare by identity; strings by bytes.
`((1, 2) == (1, 2)) at 0` is `false`") both state the current behavior
verbatim. `tests/compatibility.py` uses `==` on results in many places
(`same = (kept at 0) == entry` line 86, `(rename_row at "path") ==
renamed_path` line 228, `row at "worktreeStatus" == "M"` line 779,
`(Path("a") == Path("a")) at 0` line 1615, `"abc" == "a" + "bc"` per §6);
these compare strings/objects and would survive, but the documented example
and any structural-equality fixture would flip. Changing `==` to deep
equality also changes `where((obj): obj == entry.)` semantics.

Recommendation: **freeze as documented incompatibility.** The current
identity rule is already documented twice and is the cheaper contract to
keep; classic's structural `eq` would require a deep-equality pass across
every collection kind with no fixture demanding it.

## a2 — table key order: classic hashed, current insertion

| Probe | Classic `-B` | Classic `-X` | Current |
|---|---|---|---|
| `x = (b=1, a=2)` / `(x string, x keys, x values)` (`-I`) | `((a=2, b=1), (a, b), (2, 1))` | same | `((b=1, a=2), (b, a), (1, 2))` |
| `x = (a=1, b=2)` / `x keys` (`-I`) | `(b, a)` | `(b, a)` | `(a, b)` |
| `x = (a=1, b=2, c=3)` / `x keys` (`-I`) | `(b, c, a)` | `(b, c, a)` | `(a, b, c)` |
| `x = (b=1, a=2, c=3, d=4, e=5)` / `x keys` (`-I`) | `(a, c, e, b, d)` | same | `(b, a, c, d, e)` |
| `x = (z=1, …, s=8)` / `x keys` (`-I`) | `(y, t, z, s, u, v, x, w)` | same | `(z, y, x, w, v, u, t, s)` |

Classic order is a hash-table walk, not sorted and not insertion order; it is
stable for a given key set but has no user-facing rule.

Blast radius: BOOK §7 says `keys` and `values` extract "values in table
order" and the `map(k,v)` example yields `(4, 2)`; §10's relalg operations
(`distinct`, `union`, `intersect`, `difference`, grouping) are specified as
"first-seen order" and `tests/compatibility.py` fixtures (relalg block lines
236–260, `MESSAGES` line 53) depend on that order. Current's insertion order
is what makes those fixtures deterministic; classic's hashed order would make
them hash-dependent.

Recommendation: **freeze as documented incompatibility.** Current's
insertion order is the documented, fixture-load-bearing contract; classic's
order is an implementation detail of its hash table and not a language rule.

## a3 — string `at` returns a character in current, `nil` in classic

| Probe | Classic `-B` | Classic `-X` | Current |
|---|---|---|---|
| `x = "abcd"` / `x at 1` (`-I`) | `nil` | `nil` | `b` |
| `x = "abcd"` / `(x at 1, x at 1 kind, (x at 1) kind)` (`-I`) | `(nil, NilKind, Tuple)` | same | `(b, String, Tuple)` |
| `x = "abcd"` / `x at 1` (file, `print`) | `Lobby` | `Lobby` | `b` |

Both backends agree: classic `String at` answers `nil`. (The report §2(d)
already notes `"abc" at 1` as a `-B`/`-X` disagreement; re-probing shows both
backends now return `nil` for the file and `-I` forms, so the earlier `-X b`
was a probe artifact. `"abcd" slice(1)` remains `-B b` vs `-X bcd` in §2(d)
and is out of scope here.)

Blast radius: BOOK §6 documents `at i` and `s(i)` as character indexing
("`at i` and `s(i)` index by character"; the example is `("abc" length,
"abc" at 1, …)` → `(3, b, …)`). Fixtures use string `at` via `ARGV at 0`
(lines 90, 103–104, 202, 249, 337, 521, 535, 774, 899, 984, 1624, 1647) and
`row at "path"`; `ARGV`/row keys are strings but the `at` receiver is a
tuple/table, not a string, so most are unaffected. Direct string `at`
fixtures are the BOOK §6 example and any `line at 0` style use.

Recommendation: **fix toward classic.** Classic is a clean `nil` in both
backends and the current behavior is an undocumented superset; the cost is
one BOOK §6 bullet plus re-checking fixtures that index strings directly.

## a4 — table `delete` returns `nil` in classic, the table in current

| Probe | Classic `-B` | Classic `-X` | Current |
|---|---|---|---|
| `x = (a=1, b=2)` / `(x delete("a"), x)` (`-I`) | `(nil, (b=2, a=1))` | same | `((b=2), (b=2))` |
| `x = (a=1, b=2)` / `(x delete("z"), x)` (`-I`) | `(nil, (b=2, a=1))` | same | `((a=1, b=2), (a=1, b=2))` |
| `x = (a=1, b=2)` / `x delete("a")` / `x keys` (`-I`) | `(b, a)` | `(b, a)` | `(b)` |
| `x = (1, 2, 3)` / `(x delete(1), x)` (`-I`) | `((1, 3), (1, 3))` | same | `((1, 3), (1, 3))` |
| `x = (1, 2, 3)` / `(x remove(0), x)` (`-I`) | `((2, 3), (1, 2, 3))` | same | `((2, 3), (1, 2, 3))` |

Classic mutates in place and returns `nil` for a table delete (missing key
included); current returns the table. Tuple `delete` agrees (`(1, 3)`).

Blast radius: `tests/compatibility.py` line 1075 (`while (log length > 200):
log delete(0).`) and `examples/agent.pn` line 64 (`log delete(0)`) discard
the result; the `delete`-vs-`remove` fixture at line 1059 exercises tuple
`delete`, which agrees. BOOK §7/§20 mention `delete` but do not specify its
return value. No fixture reads the return value.

Recommendation: **fix toward classic.** The change is return-value-only, no
fixture reads it, and it removes a table/tuple inconsistency in current.

## a5 — `cmp` is a number message in classic, `nil` in current

| Probe | Classic `-B` | Classic `-X` | Current |
|---|---|---|---|
| `(1 cmp 2, 2 cmp 1, 2 cmp 2)` (`-I`) | `(-1, 1, 0)` | `(-1, 1, 0)` | `(nil, nil, nil)` |
| `1 cmp 2` (`-I`) | `-1` | `-1` | `nil` |
| `2 cmp 1` (`-I`) | `1` | `1` | `nil` |
| `2 cmp 2` (`-I`) | `0` | `0` | `nil` |
| `x = 1 cmp 2` / `(x, x kind)` (`-I`) | `(-1, Number)` | `(-1, Number)` | `(nil, Nil)` |

Classic implements `cmp` in `number.c`; current's parser has a `cmp`
operator token (`src/frontend.zig:61,124`) but the runtime only implements
`<=>` (`src/runtime.zig:1764`), so `cmp` falls through to `nil`. This is a
gap, not a deliberate difference.

Blast radius: `grep -rn 'cmp' tests/` is empty; BOOK §20 documents `<=>`
(right minus left) but never mentions `cmp`. Adding `cmp` cannot break an
existing fixture.

Recommendation: **fix toward classic.** It is a missing builtin with no
fixture or doc depending on the `nil` result; the fix is additive.

## a6 — non-boolean comparator to `sort` is an error in classic

| Probe | Classic `-B` | Classic `-X` | Current |
|---|---|---|---|
| `x = (3, 1, 2)` / `x sort(0)` (`-I`) | `** sort: invalid cmp type`, exit 2 | same | `(1, 2, 3)`, exit 0 |
| `x = (3, 1, 2)` / `(x sort(0), x)` (`-I`) | `** sort: invalid cmp type`, exit 2 | same | `((1, 2, 3), (3, 1, 2))`, exit 0 |
| `x sort(1)` (`-I`) | segfault, exit 139 | segfault, exit 139 | `(1, 2, 3)` |
| `x sort(2)` / `x sort(0.0)` (`-I`) | `** sort: invalid cmp type`, exit 2 | same | `(1, 2, 3)` |
| `x sort(true)` / `x sort(false)` (`-I`) | `(1, 2, 3)` / `(3, 2, 1)` | same | same |
| `x sort` / `x sort(nil)` (`-I`) | `(1, 2, 3)` | same | `(1, 2, 3)` |

Classic accepts `true`/`false`/`nil`/absent and rejects every other
non-boolean with a diagnostic; `sort(1)` is a classic crash, not a behavior
to copy.

Blast radius: `tests/compatibility.py` line 56 uses `values sort(true)`;
BOOK §7/§19/§20 use `sort` and `sort(false)`. No fixture passes a
non-boolean to `sort`. Rejecting `0`/`2`/`0.0` would not touch any fixture;
the `sort(1)` crash should not be reproduced (current should diagnose it).

Recommendation: **fix toward classic.** Rejecting non-boolean comparators
matches both classic backends and breaks no fixture; treat `sort(1)` as
`invalid cmp type` rather than copying classic's segfault.

## Notes for the maintainer

- The original's backends agree on all six; the only `-B`/`-X` splits found
  while probing are the §2(d) ones (`slice`, `+`, `<=>`, `at(1, 2)`), none of
  which is in a1–a6.
- The original's output is only trustworthy through `-I` (or a `print` file)
  for non-literal last expressions; the report's raw-file spellings print
  `Lobby` or nothing. All six were re-verified in both spellings.
