---
title: "Files and paths"
slug: "files-and-paths"
order: 10
layout: default

---


`File(path, mode)` opens a file. The mode is required:

| Mode | Meaning |
| --- | --- |
| `r` | read only |
| `w` | write only, create, truncate |
| `a` | write only, create, append |
| `r+` / `w+` / `a+` | read-write with the same create policy |

<!-- book: filesystem -->
```grappa
w = File("data.txt", "w")
n = w write("potion")
w close
r = File("data.txt", "r")
b = r read(6)
end = r read(1)
r close
(n, b kind, b length, b string, end)
```

is `(6, Bytes, 6, potion, nil)` — `read(n)` returns up to `n` bytes as
`Bytes`, `nil` at end, `write` returns the accepted byte count, and
`close` is idempotent. `print` on a file writes the rendered form of a
value. A closed file fails with `file is closed`. Creation permission is
`0o755`; unrecognized modes yield `nil` silently — check your spelling.

`Path` is an immutable path value. It does no I/O:

<!-- book: filesystem -->
```grappa
draft = Path("notes") join("draft.txt")
(draft name, draft parent string, draft normalize string,
 Path("./notes/../draft.txt") normalize string,
 Path("draft.txt") resolve(Path("/tmp")) string)
```

is `(draft.txt, notes, notes/draft.txt, draft.txt, /tmp/draft.txt)`.

- `name` is the final component as a string; `parent` is a new `Path`;
  `join(other)` appends with one `/` (never more); `normalize` resolves
  `.` and `..` lexically without touching the filesystem; `resolve`
  takes an explicit base path or resolves against the process working
  directory.
- Relative paths stay relative until `resolve` chooses a base.
- Two `Path` values are equal when their bytes are equal — and never
  equal to a plain string.
- A `Path` renders as its raw bytes, so `Path("a/b") say` prints `a/b`.
- Anywhere a path is accepted — `File`, `Directory`, a command's `cwd`,
  `gitStatus`'s `directory` — you can pass a string or a `Path`.

