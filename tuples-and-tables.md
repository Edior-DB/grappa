---
title: "Tuples and tables"
slug: "tuples-and-tables"
order: 6
layout: default

---


Two collection shapes, one literal syntax:

```grappa
items = (1, 2)
items put(index=0, value=9)
data = (name="Potion", count=2)
```

`(1, 2)` is a **tuple**; `(name="Potion", count=2)` is a **named table**.
Index and read:

```grappa
items = (1, 2)
items put(index=0, value=9)
data = (name="Potion", count=2)
(items[0], items at 0, items(0), data("name"), data at "name")
```

`(9, 9, 9, Potion, Potion)`. The bracket, `at`, and call forms all read;
`put` writes by index, `push` appends, `pop` removes the last, `remove`
and `delete` also exist — `delete` answers `nil` on a table (mutating
it) and the trimmed tuple on a tuple. `first`, `last`, `length`, and `empty` do what
their names say.

Iteration and mapping:

```grappa
doubled = (1, 2, 3) map(v): v * 2.
total = 0
(1, 2, 3) each(v): total = total + v.
sorted = (3, 1, 2) sort
backwards = (3, 1, 2) sort(false)
```

`doubled` is `(2, 4, 6)`; `total` is `6`; `sorted` is `(1, 2, 3)` —
`sort` is ascending, and `sort(false)` reverses it. Over a named table,
`map(k, v): …` takes both the key and the value:

<!-- book: many -->
```grappa
values = (a=2, b=1) map(k,v): v * 2.
```

is `(4, 2)` — values in table order. `keys` and `values` extract the two
sides as tuples.

**Equality is identity for collections.** Two tuples with the same
contents are two different objects:

<!-- book: many -->
```grappa
((1, 2) == (1, 2)) at 0
```

is `false`. Strings compare by bytes, collections by object. `clone`
makes an independent copy, and `join(", ")` renders a collection into a
string. `slice` selects a range — **inclusive on collections,
end-exclusive on strings**: `(1, 2, 3, 4) slice(0, 2)` is `(1, 2, 3)`,
while `"abcd" slice(0, 2)` is `ab`. A reversed range is empty on a string
and order-insensitive on a collection: `"abc" slice(2, 1)` is `""` and
`(1, 2, 3) slice(2, 1)` is `(2, 3)`.

A note on rendering: tuples print as `(a, b)`, tables as
`(key=value)`, and nested tuples as `((1, 2))` — a one-element tuple
still has its parens. `nil` inside a collection prints as `nil`.

