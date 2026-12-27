---
title: "Blocks and functions"
slug: "blocks-and-functions"
order: 3
layout: default

---


A function is a block: parameters, a colon, statements, and a dot.

```grappa
make = (n):
  bump = (by:=1): n = n + by.
  (): bump(by=3).
.
next = make(10)
```

- `make(10)` calls it; `next()` calls the returned closure with no
  arguments — `13`.
- Statements inside a block are separated by newlines or commas; the
  block's value is its last statement.
- `(by:=1)` declares an optional parameter with a literal default.
  Omitted arguments take it; `bump(by=3)` overrides by name.
- Arguments can be positional or named: `sub(y=12, x=89)` calls
  `sub = (x, y): y - x.` and yields `-77`.
- Blocks close over their defining scope and keep it alive: `bump` writes
  the captured `n`, and both closures returned from `make` share it.

Recursion is fine — the assignment registers the name before the block's
body is evaluated:

```grappa
fact = (n): if (n < 2): 1. else: n * fact(n - 1)..
fact(10)
```

Typed parameters and defaults are literal-only constructs:

```grappa
Pair = Class (left, right): /left = left, /right = right.
```

The signature reader accepts `name=Type` annotations and `name:=literal`
defaults; defaults must be literals.

