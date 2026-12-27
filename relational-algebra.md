---
title: "Relational algebra"
slug: "relational-algebra"
order: 9
layout: default

---


`extend relalg` attaches relational methods to a named table, a record
instance, or a tuple of uniformly-named rows, and returns the receiver:

```grappa
sales = ((region="north", amount=7), (region="south", amount=2),
         (region="north", amount=5))
sales extend relalg
sales sum("region", "amount", "total") say
```

prints `((region=north, total=12), (region=south, total=2))`.

| Method | Result |
| --- | --- |
| `select("a", "b")` / `project(…)` | the requested columns, in order |
| `filter (row): … .` / `where (row): … .` | rows for which the block is true |
| `rename("old", "new")` | one column renamed |
| `join(other, "key")`, `leftjoin(other, "key")` | equality joins; `nil` keys never match; left joins fill with `nil` |
| `cross(other)` | every pair, disjoint column names |
| `union`, `intersect`, `difference`, `distinct` | set operations by field values, first-seen order |
| `count`, `sum("amount")` | scalar totals |
| `count("group")`, `sum("group", "amount", "total")` | grouped rows in first-seen order |

Derived relations keep `relalg`, so results chain directly. Rows keep
their object identity through `filter`. Joins emit left rows in input
order; grouping follows first-seen key order.

`where`, `join`, and `count` change meaning on an extended receiver —
they are the relational operations now.

## 11. Failures: catch and raise

Operations that can fail travel the same channel; `catch` decides what
happens, and an uncaught failure prints `path:line:column: message` and
exits nonzero.

`catch` binds tighter than assignment. Its right side is a value (the
fallback) or a closure (the handler):

```grappa
ratio = (100 / (ARGV at 0 integer)) catch 0
report = (1 / 0) catch (err): ((err /kind string) + " " + (err /message string), err /line > 0, err /cause == nil).
```

`report` is `(Runtime division by zero, true, true)`. The handler's
argument is the error record: `/kind` is `"Runtime"`, `"Io"`, or
`"Raise"`; `/message`, `/path`, `/line`, `/column` locate the failure;
`/value` carries what `raise` threw (`nil` otherwise); `/cause` is
reserved. A successful left side never evaluates the right.

Raise your own failure — computed values need contiguous parentheses:

<!-- book: many -->
```grappa
a = raise "boom" catch (err): (err /value string, err /kind string).
Box = Class (code): /code = code.
b = raise(Box(42)) catch (err): err /value /code .
c = (raise 9 catch (err): raise(err /value) .) catch (err): err /value .
(a, b, c)
```

is `((boom, Raise), 42, 9)`. A closure handler can re-`raise` from
inside. Two failures are never catchable: TUI cancellation
(`Cancelled`) and out-of-memory, so closing a session still unwinds
everything. See [plans/errors.md](https://github.com/Edior-DB/grappa/blob/master/plans/errors.md).

