# `class` → `Class`: implementation plan (18 Dec 2026)

Approved 18 Dec 2026 by the maintainer: the keyword becomes `Class`,
lowercase `class` becomes an ordinary identifier, and `is(Class)` starts
answering true for classes. Rationale and evidence: the decision memo in
`plans/class-keyword.md`. There are no scripts outside the tree, so the
breaking change costs nothing.

Order is fixed: the keyword first, then the two behaviours it exposes, then
the corpus and the cups. Each step is gated by `make test`.

## Step 1 — the keyword (frontend only)

Rename the six text comparisons in `src/frontend.zig` from `class` to
`Class`:

| Line | Site |
| --- | --- |
| 545 | chain arm: `lhs Class …` (inheritance) |
| 587 | command-word boundary keyword list |
| 739 | atom head: `Class …` |
| 825 | `extend` mixin-name guard |
| 892 | `export` name guard |
| 958 | `classNode` consumes the keyword |

No backend change: both see `.class` nodes. Update `classNode`'s comment to
say the keyword is capitalised and that a lowercase `class` in key position
is an ordinary identifier.

Acceptance: `(class="x")` parses and reads back `"x"` by `at "class"` and
by `keys`; `Color = Class` still defines a class; `grappa check` on every
`examples/` file passes once step 3 lands.

## Step 2 — `is(Class)` and inheritance

- Add `Class` to `Kind` in `src/runtime.zig` and make the `isa` arm start
  from it for a class receiver, so `Pair is(Class)` and `Class is(Class)`
  answer true while `Pair is(Object)` keeps answering true.
- Fix the inheritance arm: `Derived = Pair Class` must answer
  `Derived is(Pair)` true. Today the same shape answers `Object`, so the
  chain arm misclassifies the result; the fix belongs where `classNode`
  receives a non-null parent.
- Keep the guard added in the reverted experiment: `class + value` with a
  class on the left fails `expected a number` rather than silently
  producing a class.

Acceptance: a new `test_class_inheritance` fixture pins
`(Derived is(Pair), Derived is(Object), Pair is(Class), Class is(Class),
(1 is(Class)))` as `(true, true, true, true, (false))` in both modes.

## Step 3 — the corpus

Twelve spellings, all mechanical:

- `BOOK.md` 215, 385, 417, 514 (`= class`), 397 (`= Pair class`), and the
  §19 pitfall row that explains the keyword.
- `tests/compatibility.py` 33, 35, 61, 245, 472, 480, 1194, 2088, 2181.
- `site/cups/markup.pn` and `site/probe.pn` prose, then drop `Attrs` in
  favour of literal `(class="x")` tables; `test_site`'s expected output is
  unchanged.
- `site/cups/escape.pn` has no `class` spelling; leave it.

## Step 4 — records

- `reports/original-potion-comparison.md` §2(b): add the divergence —
  classic spells the keyword lowercase, this implementation `Class`.
- `BOOK.md` §8 and §20: the keyword row and a pitfall line for
  `(class="x")`.
- `NEXT_SESSION.md`: mark the track landed.

## Acceptance

`make test` green, including the extended `test_class_key`, the new
`test_class_inheritance`, `test_site`, and the book harness with the
renamed examples.
