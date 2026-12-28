# Still: the Grappa site generator

Brew (`site/generate.pn`) turns the Grappa Book into a directory of
Markdown chapters and a page of HTML. It is written in Grappa and runs on
the `grappa` binary or as a compiled executable of its own.

`make site` compiles it to `build/generate` and runs
it; `make site-preview` then serves `_site/` on port
8000. This page is the reference for running it by hand.

## Usage

```
still BOOK.md DOCS SITE
still BOOK.md DOCS      (SITE defaults to DOCS/../_site)
still --help          (also -h; exits 0)
```

`--` is optional and skipped when present. Both directories must exist:
still creates files, not directories, and fails with `could not open file`
when one is missing. With no arguments it prints the usage on stderr and
exits 1.

## What it writes

| Path | Content |
| --- | --- |
| `DOCS/<slug>.md` | one numbered chapter of the book, with front matter: `title`, `slug`, `order` |
| `SITE/probe.html` | a page rendered through the markup cup, proving the renderer |

The chapter files are what Publii's Markdown editor reads and what a later
render step turns into pages. A chapter is a `## N. Title` heading and
everything up to the next one; a colon in the title marks a subsection and
keeps it out of the list, so the book's sixteen chapters come out as
sixteen files. Slugs are lowercase and hyphen-separated:
`## 8. Classes` is `classes.md`, `## 1. A first session` is
`a-first-session.md`.

The run reports one line per chapter and a total:

```
chapters: 16
(A first session → a-first-session (3))
...
(examples: 53)
```

The count in parentheses is the number of `grappa` fences in the chapter;
`examples` sums them, and the book harness (`tests/book.py`) checks the
same count; the generator fixture derives it from the book rather than
pinning a number.

## Running it two ways

```
# on the interpreter
grappa site/generate.pn -- BOOK.md docs _site

# compiled, then run
grappa build site/generate.pn -o build/generate
build/generate BOOK.md docs _site
```

Both modes produce identical output; `test_site_generator` runs each and
compares the chapters, the front matter, and the page.

## The name

A still is where a potion is distilled, so the generator that distils the
book is `still`. The executable is `build/generate`; `still` is what the
usage and this page call it.

## How it is built

`site/generate.pn` loads two cups from `site/cups/`: `scan` (byte-string
`Index`, `Split`, `Replace`, `Count`, `Starts`, `Trim`) and `markup`
(Markaby-style elements that return markup). The generator itself adds the
chapter split, the slug, the front matter, and the example count. When a
step needed something the cups lacked, the cup grew and `test_site` pinned
it.

## What it does not do yet

The chapter bodies are not rendered to HTML: `probe.html` is a single
page. The renderer, the sidebar, and the Publii theme are the next steps in
`plans/site.md`.

## Limits worth knowing

- A compiled generator reports diagnostics against its source path
  (`site/generate.pn:99:10`) wherever it runs; that is how `build` records
  the program.
- The example count is a count of fences, not a run. Running them is
  `tests/book.py`'s job, and it is the gate that keeps the book honest.
