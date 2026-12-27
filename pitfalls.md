---
title: "Pitfalls"
slug: "pitfalls"
order: 15
layout: default

---


These bite everyone; the fixtures guard each one.

- **`(expr)` is always a tuple.** `(a == b)` is a one-element tuple —
  index it with `at 0`, and never use parens for grouping where a value
  is expected: `x = (1 + 2)` is the tuple `(3)`. Conditions and operator
  operands unwrap one-element tuples automatically; assignments do not.
- **A spaced identifier chains; only literals are consumed as bare
  arguments.** `p is Path` sends `is` with *no* argument and then chains
  `Path`; write `p is(Path)`. Computed arguments need contiguous
  parentheses: `raise(value)`, not `raise value`.
- **`and`/`or` bind below assignment.** `x = a or b` assigns `a` and
  discards the rest. Use them in condition positions — `if (a or b):`
  — where the unwrap applies.
- **Path syntax (`/code`) does not read named-table fields.** `/field`
  reads record instances and object fields; tables need `at "key"` or
  `table("key")`.
- **`kind` reports `Number` for every number.** Compare against
  `Number`, not `Integer` or `Double`; `integer?` and `decimal?` test
  the payload if you need the split.
- **Statements after a block-closing `.` on the same line change the
  parse.** Keep block terminators on their own lines in source files.
- **Block bodies separate with newlines or commas; a lone `.` line is a
  parse error.** The dot terminates the statement it ends.
- **Collections compare by identity; strings by bytes.**
  `((1, 2) == (1, 2)) at 0` is `false`.
- **`at` and call syntax read collections; instances read with `/field`
  only.** `pair at "left"` is `nil` on a class instance.
- **`at` on a string answers `nil` (classic); index characters with
  `s(i)`.** `"abcd" at 0` is `nil` and `"abcd"(0)` is `a`, in range or
  not, for every index.
- **The class keyword is `Class`; lowercase `class` is an ordinary
  name.** `Color = Class` defines a class, while `(class="x")` is a
  named table whose key is the string `class` — which is what HTML
  attributes need.
- **`slice` is inclusive on collections, end-exclusive on strings.**
  `(1, 2, 3, 4) slice(0, 2)` is `(1, 2, 3)`; `"abcd" slice(0, 2)` is `ab`.
  A reversed range is empty on a string (`"abc" slice(2, 1)` is `""`) and
  order-insensitive on a collection (`(1, 2, 3) slice(2, 1)` is `(2, 3)`).
- **`<=>` subtracts left from right.** `5 <=> 3` is `-2`, the reverse of
  the usual spaceship convention.
- **A bare `--flag` is a decrement on an unbound name** —
  `unknown assignment target`. Quote any command argument beginning with
  `--`. A `#` inside a quoted argument is an argument, not a comment:
  `shell echo "# not a comment"` passes it through.
- **`sort` is ascending**; pass `false` to reverse. Any other comparator
  — `sort(0)`, `sort(2)` — fails `sort: invalid cmp type`, as classic
  rejects it.
- **`cmp` and `<=>` are not aliases.** `1 cmp 2` is `-1` (the spaceship);
  `1 <=> 2` is `1` (the difference, right minus left).
- **`3 / 2` is `1`** — integer division. Operands, not a mode, decide:
  `7 / 2.0` is `3.5`.
- **Only integers fail on a zero divisor.** `1 / 0` is `division by zero`,
  but `1.0 / 0` is `inf` and `0.0 / 0.0` is a NaN that compares `false`
  to itself; guard decimal division yourself.
- **Verify probe results on both a file and `-e`, in both execution
  modes.** Single-spelling conclusions are the classic source of false
  alarms.

