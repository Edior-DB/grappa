# Renaming the language: Grappa (decided 24 Dec 2026)

**Decision: the language is to be renamed `Grappa`**, chosen by the
maintainer. This page records the choice, the collision check behind it,
and what a rename touches. Nothing is implemented yet; the name in the
tree stays `potion` until the rename commit.

## The name

Grappa is a pomace brandy — a spirit distilled from what is left after
pressing the grapes — so it keeps the potion/brew/still lineage of the
tooling names. `grappa run script.pn` reads well.

## Collision check (24 Dec 2026)

No programming language named Grappa exists. The search found:

- **Grappa** (UW SAMPA) — a C++ runtime library for large-scale irregular
  computations (ASPLOS 2013, research); a library, not a language.
- **grappa** (PyPI) — an assertion library for Python tests.
- **Grappa** (Java) — a parser library, a Parboiled fork.
- **Grappa** (UniBW) — a graph-parsing tool with a parser generator.

All are libraries or tools in other ecosystems; none is a general-purpose
language, none occupies this domain, and names are not copyrightable
(trademark is the relevant regime, and these are different markets).
No blocker found.

## What a rename costs

`potion` appears **504 times across 53 files** (count taken 19 Dec; it
grows with every fixture). The mechanical part is a pass over the tree;
the edges are what need care:

| Surface | Where |
| --- | --- |
| diagnostics | six `grappa: …` prints in `src/main.zig` |
| ABI | `grappa_cup_abi`, `grappa_cup_init` in `src/runtime.zig`; the token in `computeAbiToken` |
| environment | `GRAPPA_ZIG`, `ORIGINAL_POTION`, `GRAPPA_TEST_FILTER`, `GRAPPA_TEST_VALUE` |
| binary | `Makefile`, `.github/workflows/pages.yml`, `build/grappa` |
| prose | `BOOK.md`, `README.md`, `ZIG-CUPS.md`, `NEXT_SESSION.md`, `plans/`, `reports/`, `site/` |
| files | the `.pn` suffix (a new suffix is a language decision of its own) |

One gated commit plus an ABI bump for cups, with a fixture asserting the
new diagnostic prefix — the same shape as the `class` → `Class` change.

**Applied to the tree 24 Dec 2026 — committed and gated 25 Dec 2026.** The
unit (the worker patch plus integrator follow-ups, including
`GRAPPA_BASH_CTX_PWD`, the `Potion source` → `Grappa source`
diagnostics, the `potionsh` plan titles, and `GRAPPA_TEST_FILTER`
comma lists) landed as one commit, `c45d1c4`. The 24 Dec combined smoke
failed an assertion whose traceback was lost to a `tail` pipe and the
maintainer stopped the runs; re-run 25 Dec against the finished tree
with output kept on disk it passed (10 fixtures), and `tests/book.py`
passed (49 grappa examples, 24 values, 0 failures) — the failure did
not reproduce and most likely ran against the mid-rename binary. The
first full gate then timed out in `test_command_dispatch` when a
foreign compile storm (load 31 on this 12-core box) stalled a fresh
`run-native` compile past its `timeout=90` — the same program measured
27.9s healthy under the same load — so `aa15fc6` raised the
compile-bearing harness timeouts to 240s, and the full `make test`
gate ran green end to end. The rename reads: the binary is
`build/grappa`, diagnostics print `grappa: …`, the ABI symbols are
`grappa_cup_abi` / `grappa_cup_init` / `grappa_ext_register`, the
environment variables are `GRAPPA_ZIG`, `GRAPPA_TEST_FILTER`,
`GRAPPA_TEST_VALUE`, and `GRAPPA_TEST_REMOVE`, and the fence tag is
```` ```grappa ````. The `.pn` suffix, `ORIGINAL_POTION`, the
project directory name, and the classic-Potion comparison
prose stay unchanged.

## Other candidates, for the record

Alembic, Tincture, Philter (brewing theme); Vitrum, Tome (short and
technical); Rune rejected as crowded. Elixir was never available.

