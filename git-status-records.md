---
title: "Git status records"
slug: "git-status-records"
order: 13
layout: default

---


`gitStatus` converts a named table into a `git status --porcelain=v1 -z`
command and decodes the output into rows:

<!-- book: filesystem -->
```grappa
command = gitStatus encode((directory=Directory(".")))
result = shell run(command)
rows = gitStatus decode(result)
rows extend relalg
rows select("path", "indexStatus", "worktreeStatus") say
```

Rows carry `path`, `previousPath` (`nil` unless a rename), and Git's
one-character `indexStatus` and `worktreeStatus` codes. `directory`
accepts a string, a `Path`, or a `Directory`; `includeUntracked` defaults
to `true`; `paths` passes Git pathspecs; `executable` defaults to `git`.
The adapter probes for Git ≥ 2.11 and refuses other results with the
byte offset on malformed output. `shell pipe(command)` streams the same
rows:

<!-- book: filesystem -->
```grappa
changes = shell pipe(command) |
  where((row): (row at "indexStatus") != "?".) |
  take(10) |
  collect
```

## 17. Cups: modules and extensions

`load "stats" as stats` loads a file into its own scope and binds
`stats` to a **cup** object; bare `load "stats"` keeps the classic
merge-into-lobby behavior:

<!-- book: filesystem -->
```grappa
load "stats" as stats
stats Mean((4, 8, 15))
```

A cup is an ordinary object whose sends resolve only what it publishes:
an `export Mean, Spread` statement lists the exported names, and a cup
with no `export` publishes all its cup globals while scratch locals stay
private. Cup units are pre-bound, so exported functions can call
helpers defined later, and a miss reads as `nil` — it never falls
through to the lobby. The first load of a path fixes its kind for the
whole process; cyclic and missing loads use the classic diagnostics.

A cup can also be a compiled shared library. `grappa build-cup stats.pn
-o stats.cup` compiles the source cup; `load "stats"` then prefers a
sibling `stats.cup` over `stats.pn`. Hand-written Zig extensions build
against the runtime SDK and export the same two ABI symbols — the
loader checks the runtime's ABI token before running any cup code:

```sh
zig build-lib counter.zig -dynamic -lc -lncursesw -ltinfo -O ReleaseSafe -femit-bin=counter.cup
```

For trusted bundled extensions there is a static route: `grappa build
driver.pn --ext counter.zig -o driver` links the extension into the
generated executable instead of loading a `.cup`. Both routes are in
[ZIG-CUPS.md](https://github.com/Edior-DB/grappa/blob/master/ZIG-CUPS.md), the authoring guide, and the normative
contract in [plans/extension-api.md](https://github.com/Edior-DB/grappa/blob/master/plans/extension-api.md).

`export` is only valid inside a loaded file, so `grappa check` on a cup
file alone fails by design — check its importer.

