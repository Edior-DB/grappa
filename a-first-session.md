---
title: "A first session"
slug: "a-first-session"
order: 1
layout: default

---


Build the interpreter once (Zig 0.17, libc, ncursesw):

```sh
make
```

The `grappa` binary interprets by default. Give it a script, or `-e` for
a one-liner. `-I` prints the value of the script's last expression:

```sh
build/grappa -I -e 'double = (x): x * 2.
double(21)'
```

prints `42`. The same script runs from a file — `report.pn`:

```grappa
double = (x): x * 2.
double(21)
```

```sh
build/grappa -I report.pn
```

There are two execution backends, and everything in this book holds in
both:

| Command | What happens |
| --- | --- |
| `grappa script.pn`, `grappa run script.pn`, `grappa -e '…'` | Interpreted, in this process. No Zig needed at runtime. |
| `grappa run-native script.pn` | Compiles a temporary native executable and launches it (uses `zig` or `GRAPPA_ZIG`). |
| `grappa build script.pn -o ./tool` | Saves a native executable; `./tool -I` prints like the interpreter. |
| `grappa emit script.pn` | Prints the generated Zig for inspection. |
| `grappa check script.pn` | Parses and binds only; catches syntax and name errors without running. |

Arguments after the script name (or after `-e`) belong to the script and
arrive as strings in `ARGV`:

```grappa
if (ARGV length == 0):
  "usage: report.pn FILE" say
. else:
  ("reading " + (ARGV at 0)) say
.
```

An optional `--` marks where script arguments start; use `-- --` to pass a
literal `--` as the first argument. The tuple-call shorthand works too:
`ARGV(0)` is `ARGV at 0`.

