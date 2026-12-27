---
layout: default
title: Grappa
---

Grappa is a Zig interpreter and native compiler for classic Potion. It
parses source, resolves lexical names, and evaluates syntax-tree nodes
directly in the same process. An optional ahead-of-time compiler uses the
same object runtime to build native executables.

## Quick start

On Linux, with Zig 0.17.1, from the repository root:

```sh
make
build/grappa -I -e 'double = (x): x * 2.
double(21)'
```

## The book

The Grappa Book is a hands-on, example-driven guide, and every example in
it runs. Each chapter page shows the real output of its examples.

1. [A first session](a-first-session.html)
2. [Values and kinds](values-and-kinds.html)
3. [Blocks and functions](blocks-and-functions.html)
4. [Control flow and truth](control-flow-and-truth.html)
5. [Strings](strings.html)
6. [Tuples and tables](tuples-and-tables.html)
7. [Classes](classes.html)
8. [Object pipelines](object-pipelines.html)
9. [Relational algebra](relational-algebra.html)
10. [Files and paths](files-and-paths.html)
11. [The filesystem and other processes](the-filesystem-and-other-processes.html)
12. [Running commands](running-commands.html)
13. [Git status records](git-status-records.html)
14. [The terminal UI](the-terminal-ui.html)
15. [Pitfalls](pitfalls.html)
16. [Quick reference](quick-reference.html)

## Design and implementation

The design is human: the language, its semantics and what is built next
are the maintainers', who decide and review. The implementation is done
by AI assistants working to that design, one specified unit at a time,
with every landing gated by the full test suite.

## Source

The source, the plans and the session records are in the repository:
https://github.com/Edior-DB/grappa
