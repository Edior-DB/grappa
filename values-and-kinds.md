---
title: "Values and kinds"
slug: "values-and-kinds"
order: 2
layout: default

---


Grappa has a small set of built-in kinds. `kind` tells you which one, and
`x is Klass` asks whether a value belongs to a kind or class:

```grappa
(42 kind == Number, "hi" kind == String, (1, 2) kind == Tuple,
 (name="potion") kind == Table, nil kind == Nil)
```

Every number — integer or decimal — reports `Number`:

```grappa
(7 kind == Integer, 7 kind == Number)
```

The second is `true` and the first is `false`. This trips everyone once;
see [Pitfalls](pitfalls.html).

- **`nil`** is the absence of a value. Unset fields, missing lookups, and
  message misses all read as `nil`.
- **Booleans** are `true` and `false`.
- **Integers** are 64-bit: `42`, `-1025`, `0x10` (16), and `5 |> 2` for
  bitwise OR. A number written with an exponent or a decimal point is a
  **decimal**: `1e3` is `1000.0`, `1.25 + 2` is `3.25`.
- **Strings** are byte sequences. `"ab" + "cd"` concatenates; there is no
  string repetition operator. More in [Strings](strings.html).
- **Tuples** and **tables** are the collections; see
  [Tuples and tables](tuples-and-tables.html).
- **`Bytes`** is raw bytes as a value: `File` reads return it, command
  captures return it. `b string` decodes it as text, `b length` counts
  bytes, `b(0)` is a one-byte `Bytes`.
- **Functions** are closures; **classes** make instances; and the rest of
  this book builds the shell objects (`File`, `Path`, `Directory`,
  `Process`, cursors, commands, TUI) on top of these.

Conversion builtins: `number("42")` is `42` (and `number("oops")` is
`nil`, not an error), `integer(2.5)` truncates to `2`, `decimal(1)` is
`1.0`, `2 sqrt` is `1.414…`, `5 abs` is `5`.

**Decimals are IEEE doubles; integers are not.** Integer `/` and `%` by
zero fail `division by zero`, but a decimal divisor follows IEEE: `1.0 / 0`
is `inf`, `0.0 / 0.0` is a NaN that renders `-nan`, and `1 % 0.0` is a
NaN. `sqrt` of a negative number is `nil` (`0 sqrt` is `0.0`). Compare a
NaN with anything and you get `false`, so guard a decimal division before
relying on its result.

```grappa
(1.0 / 0, 1 % 0.0, (0.0 / 0.0) == (0.0 / 0.0), 0 sqrt, (-4) sqrt)
```

is `(inf, nan, false, 0.0, nil)`; `1 / 0` fails instead.

## 3. Names: locals, globals, and messages

A bare name is one of three things, decided in this order:

1. **A local binding** — a parameter or an assignment in the current
   function's scope chain. Assignments never shadow an existing outer
   binding from an inner scope; writing the name writes that same slot.
2. **A global** — any name starting with an uppercase letter. `Answer = 42`
   defines a global; assignments to uppercase names always write the
   globals map, whatever scope you are in.
3. **A message** — a lowercase name that resolves nowhere else becomes a
   dynamic message send to the current receiver, and a total miss reads
   as `nil` rather than failing.

<!-- book: filesystem -->
```grappa
answer = 1
Answer = 2
(answer, Answer, nosuchname)
```

prints `(1, 2, nil)`.

A lowercase name assigned later in the same file does *not* resolve
lexically from a closure defined earlier — it becomes a dynamic send.
A name assigned before the closure that references it (including the
closure's own name, for recursion) works everywhere. The full rules,
including how loaded modules and cups change them, are the normative
[plans/binding.md](https://github.com/Edior-DB/grappa/blob/master/plans/binding.md).

