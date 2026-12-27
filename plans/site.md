# Grappa site plan (18 Dec 2026)

A static site for Grappa, published on GitHub Pages as a
project site, with every book example verified against the real binary at
build time, and with the generated pages editable in Publii.

Decisions from the maintainer, 18 Dec 2026:

- **Hosting:** project site on the existing repository,
  `https://<user>.github.io/<repo>/`, base path `/<repo>/`.
- **Runtime:** text only; no wasm playground.
- **Content:** a landing page plus the book as HTML, chapter by chapter.
- **Examples:** the build runs each one through the binary and publishes
  the real output.
- **Publii:** the materials the build produces must be editable in Publii.

## 1. The constraint that shapes the build

Publii is a desktop app, not a build tool: it renders Handlebars themes
(`config.json`, `index.hbs`, `post.hbs`, `assets/css/main.css`) into a site
directory, and deploys by syncing a folder to GitHub Pages. It cannot run
`tests/book.py`, and a GitHub Actions job cannot open it. So Publii cannot
be the build step, and the build step must still leave something Publii
can open and edit.

The split that satisfies both:

| Artifact | Produced by | Editable in Publii | Purpose |
| --- | --- | --- | --- |
| `docs/` (Markdown, generated) | `make site` | yes — posts and pages, Markdown editor | The content a maintainer edits in Publii; each chapter is one post |
| `_site/` (HTML, generated) | `make site` | no — build output | What GitHub Pages serves, and what `make site-preview` serves locally |
| `publii/grappa-theme/` | written once, kept in the repo | yes — theme code | The Publii theme whose CSS matches the site, for anyone who syncs from Publii instead |

`docs/` is the interchange: it is Markdown with YAML front matter, which
is exactly what Publii's Markdown editor consumes and what its sync
produces back. Editing a chapter in Publii and syncing rewrites that file;
`make site` then regenerates `_site/` from it, and the examples are checked
again on the way.

## 2. Generator choice

MkDocs Material would render `docs/` well but produces a theme Publii does
not know. Hugo likewise. Since the interchange is Markdown, the generator
is deliberately small and dependency-free: `scripts/site.py`, Python 3
standard library only.

**Revised 18 Dec 2026: the generator is Grappa, not Python.** The site is
for Grappa, and the strongest demonstration of it is that it builds its
own documentation. Grappa has the pieces — `File` read and write, string
`slice`/`cmp`/`split`-free scanning, `join`, `sort`, `filter`, `each`,
`catch`, `ARGV`, and a `CLI` receiver for `zig` — and every gap it hits
becomes a fixture rather than a workaround. `tests/book.py` stays Python:
it is part of the test suite that must run before a working binary exists.
The generator lives in `site/generate.pn`, and `make site` runs
`build/grappa site/generate.pn -- BOOK.md docs _site`.

### 2.1 Where missing pieces go

The generator is a test case for the whole extension surface, so each gap
it meets is fixed at the lowest layer that keeps it a language feature:

1. **A cup** (`site/cups/*.pn`, loaded with `load "scan" as scan`) for
   anything expressible in Grappa today: the fence scanner, the Markdown
   subset, the HTML escape, slugging. Cups need no Zig, are checked by
   `grappa check` through an importer, and stay in the language the site
   documents.
2. **A runtime builtin in Zig** when a cup would be quadratic or
   unreadable without it — a byte `index`, a `split`, a `replace`. These
   land in `src/runtime.zig` with a fixture in both modes, like the compat
   round.
3. **A static extension** (`--ext`, `plans/extension-api.md`) only if a
   builtin would be too broad for the core language; the generator would
   then build with `--ext site/tools.zig`. Nothing so far needs this.

Order of preference is 1, then 2, then 3: a cup first, a builtin when the
cup proves the need, an extension only when the builtin would be
site-specific.

- It reads `BOOK.md`, splits it into chapters, and writes one Markdown file
  per chapter into `docs/` with front matter (`title`, `slug`, `order`).
- It runs every `grappa` example through `build/grappa` (the same extraction
  `tests/book.py` uses) and appends the real output as a fenced `text` block
  marked `<!-- site: output -->`, so the published answer cannot be stale.
- It renders `docs/` to `_site/` with a small Markdown subset (headings,
  paragraphs, lists, tables, fenced code, inline code, emphasis, links) and
  a single template; no client-side JavaScript is needed.
- It writes `_site/sitemap.xml`, `_site/feed.xml`, and a `404.html` for the
  project base path.

If the subset proves too small for the book, the fallback is MkDocs
Material for `_site/` only, keeping `docs/` as the Publii interchange.

## 3. URL layout (project site)

Base path `/<repo>/`. Chapters live at `/<repo>/book/<slug>/index.html`, so
links work without a server rewrite. The landing page is `/<repo>/`.

## 4. Pages workflow

`.github/workflows/pages.yml`: on push to the default branch, build Zig,
`make site`, upload `_site` as the
Pages artifact. No token, no branch sync; Publii's own GitHub Pages
deployment stays available for the theme route and is not used by CI.

## 5. Order of work

1. `scripts/site.py` with the chapter split, example outputs, and `_site/`.
2. Landing page content (`site/landing.md`) and the CSS.
3. `make site` and `make site-preview`; a fixture that runs the generator
   over a temp directory and checks the outputs.
4. The Pages workflow.
5. `publii/grappa-theme/` with the same CSS, plus a README on the
   Publii round trip.

Nothing here is implemented yet.
