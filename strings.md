---
title: "Strings"
slug: "strings"
order: 5
layout: default

---


Strings are bytes. Escapes: `\n`, `\t`, `\uABCD`. Either quote style
works — `'abc'` is a string too.

<!-- book: many -->
```grappa
("abc" length, "abc" at 1, "abc" slice(1), "abc" reverse,
 "ab" + "cd", "abc" ord, 97 chr, "a\uABCD" ord(1))
```

is `(3, nil, bc, cba, abcd, 97, a, 43981)`.

- `length` counts characters by lead byte; `s(i)` indexes by character;
  `at i` answers `nil` on a string (classic); `ord` and `chr` convert
  (with an optional index).
- `slice(1)` is the tail from index 1.
- There is no string repetition: `"ab" * 3` fails to parse
  (`expected a number`).
- A string that came from a filename may hold bytes that are not valid
  UTF-8. Grappa passes them through; `jsonLines` refuses them
  ([§14](the-filesystem-and-other-processes.html#14-byte-streams-lines-and-jsonlines)).
- Strings compare by bytes: `("abc" == "a" + "bc") at 0` is `true`.

`print` writes without a newline, `say` adds one, `string` renders any
value, `inspect` renders deeper structure.

