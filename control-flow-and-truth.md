---
title: "Control flow and truth"
slug: "control-flow-and-truth"
order: 4
layout: default

---


Only `nil` and `false` are falsy. Zero, the empty string, and empty
collections are all **true**:

```grappa
(if (0): "zero is true".)
(if (""): "empty string is true".)
(if (nil): "never". else: "nil is false".)
```

Conditionals and loops:

```grappa
if (ARGV length == 0):
  "no arguments" say
. elsif (ARGV at 0 == "--help"):
  "usage" say
. else:
  (ARGV at 0) say
.

i = 0
while (i < 4): i = i + 1.
```

`loop` repeats forever (escape with `return` or by failing), `break` and
`continue` work inside loops, and `return` leaves a function early.

Number iteration comes as messages, not statements:

<!-- book: many -->
```grappa
3 times (i): i say.
```

prints `0`, `1`, `2`; the expression itself yields its receiver (`3`). `to`
walks an inclusive range and yields the last iterated number (the
receiver when the range is empty):

<!-- book: many -->
```grappa
sum = 0
1 to 3 (n): sum = sum + n.
(sum, 3 to 1: nil.)
```

is `(6, 3)`.

`and`, `or`, and `not` are keywords with short-circuit semantics:
`a and b` yields `b` when `a` is truthy (else `a`); `a or b` yields `b`
when `a` is falsy (else `a`); `not x` is boolean negation. They belong in
condition positions, because their precedence is **below assignment** —
see [Pitfalls](pitfalls.html) before writing `x = a or b`.

```grappa
ready = false
if (ready or (1 < 2)): "yes" say. else: "no" say.
if (not ready and (1 < 2)): "both" say.
```

prints `yes`, then `both`.

