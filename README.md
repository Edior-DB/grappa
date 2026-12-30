# Grappa

Grappa is a Zig interpreter for classic Potion. It parses source, resolves lexical names, and evaluates syntax tree nodes directly in the same process. Interpreted scripts need no Zig installation at execution time. An optional ahead-of-time compiler uses the same object runtime to build native executables.

New to the language? [The Grappa Book](BOOK.md) is a hands-on, example-driven guide — every example in it runs. This README stays the build/usage and feature reference.

Potion was designed by [a superhuman](https://en.wikipedia.org/wiki/Why_the_lucky_stiff), redesigned by humans, and implemented by AI: Opus, Sonnet, Haiku, Astra, Sol, GLM, and a few flash models.

## Design and implementation

The design is human: the language, its semantics and what is built next are the maintainers', who decide and review. The implementation is done by AI assistants working to that design, one specified unit at a time, with every landing gated by the full test suite.

## Build and run

| Folder | Contents |
| --- | --- |
| `core/` | The Zig sources of `grappa` and its runtime. |
| `bin/` | Built executables: `grappa`, and the site generator `grappa-site`. |
| `lib/` | `libgrappa.so`, the runtime of `build --shared` programs, and the compiled cups. |
| `build/` | Zig caches. |
| `cups/` | Cups written in Grappa that come with it. |
| `ext/` | Cups written in Zig that come with it. |
| `core/cups/` | Cups that depend on the runtime's internals. |
| `examples/` | Example programs. |
| `editors/` | VS Code and Vim folders. |
| `site/` | The site generator's sources. |
| `tests/` | The test harnesses. |

The project is built and tested on Linux with Zig 0.17.1 and uses libc. Run these commands from the repository root.

`make` builds `bin/grappa`, then `lib/libgrappa.so`, then every cup of `cups/`,
`ext/` and `core/cups/` into `lib/`; a second `make` compiles nothing.
`make bin/grappa` builds the executable alone, and `make cups` the cups.

```sh
make
bin/grappa -I -e 'double = (x): x * 2.
double(21)'
bin/grappa run script.pn -- first-argument
bin/grappa run-native script.pn
bin/grappa build script.pn -o ./script
./script -I
make test
make test-quick
make test-changed
```

`bin/grappa` with no arguments, at a terminal, is an interactive session:
one scope across entries, a line editor with history and completion, values
shown in colour and rows drawn as tables. `bin/grappa repl` reads entries
from a pipe without prompt or colour. See [the Book](BOOK.md#the-interactive-session).

`test` runs everything, including the native-compiler fixtures and the pty
suite. `test-quick` runs the interpreter-only half (no `run-native` or
`build` fixtures, interpreted TUI runs only); set
`GRAPPA_TEST_FILTER=<substring>` to run a single fixture, which finishes in
seconds. The fixtures and the book examples run several at a time (`JOBS=4`
by default; `JOBS=1` runs them one at a time). The fixtures that measure
time or drive a terminal always run alone, after the others. A fixture builds
its native programs together, at most `JOBS` compiles at once in the whole
run, each program once a run, and then runs them one at a time. A command
that passes its time limit is killed with its process group. A failing
fixture is reported as soon as it ends, the rest still run, and a table of
times per fixture closes the run.

The interpreted half of every test runs with
`GRAPPA_GC_STRESS=1`, the native half with the ordinary collector.

Use `make test-changed` while working and before a commit: it runs only the
unit tests, fixtures and book check that the files changed since `HEAD`, or
since `BASE=<commit>`, can affect, and says which and why. It is not the whole
suite: run `make test` before a push.

`grappa script.pn`, `run`, and `-e` interpret by default. `check` validates syntax and lexical bindings. It also warns, with exit status 0, when a local follows a message as if it were its argument: with a local `key`, `table at key` sends `key` to the result of `at`, so write `table at(key)`. The warning is left out where the words may be a program's arguments or the name is also a field, method or builtin. `-I` prints the returned value.

`run-native` compiles only the script, as a temporary library, and runs it inside `grappa`, which is its runtime. `build` saves a native executable, and `emit` prints the generated Zig. Set `GRAPPA_ZIG` to use a different compiler path for `run-native` and `build`; for `run-native` it must be the Zig version that built `grappa`.

As with Git, `grappa NAME ARGS...` runs the command `bin/grappa-NAME` of
Grappa's home (`GRAPPA_HOME`, else found from the executable), with the
arguments and environment as they are. `NAME` consists of letters, digits, `_`
and `-`. A built-in command, or a file called `NAME` in the current folder,
comes first. The site generator is one: `grappa site BOOK.md docs _site`.

### Small executables with a shared runtime

`build` makes a standalone executable and is unaffected by what follows.

```sh
grappa build --shared report.pn -o report
grappa build-cup --shared stats.pn -o stats.cup   # or stats.zig
make shared                                      # or: grappa build --shared
make cups                                        # or: grappa build-cup --shared
```

`build --shared` makes a small executable that uses `libgrappa.so`, the runtime, one per Grappa version. The library is looked for in `lib/` in Grappa's home folder, then in `${XDG_DATA_HOME:-~/.local/share}/grappa/`; when neither holds a current one it is built at first use, in the home folder's `lib/` if that folder exists and is writable (it is never created), otherwise in the data folder. The home folder is `GRAPPA_HOME` when that is set and not empty, and it must then be an existing folder. Otherwise it is found from where `grappa` is: the folder above it when `grappa` is in a folder named `bin`, else its own folder. The program looks for it in the folder it was linked against, then in its own folder. Without it the system loader reports that `libgrappa.so` cannot be opened; with a library of another version the program asks to be rebuilt before running any of its code.

Every cup the program loads by a literal name, directly or through another cup, is a library of its own in `grappa-cups/` beside the program (`NAME.cup`, or `NAME.bare.cup` when first loaded bare). The program finds that folder from its real location, so both may be moved together and the program may be symlinked. `--ext` extensions become cups there too. A rebuild compiles only the cups that changed, and programs built into one folder share them. A cup that `load` takes from the home folder's `lib/` (see Compiled cups) is copied there too.

- A build refuses to replace a cup made from a different source, or to use one name for two. Build into another folder with `-o`; if the source merely moved, delete the old library.
- A program uses the cup it finds: it does not check source files. A missing, damaged or other-version cup is an error at the `load` that needs it.
- Cups are shared by name and source, not by program: rebuilding one program updates the cup for every program in the folder.
- A cup made by plain `build-cup` carries a runtime of its own, so a `--shared` build refuses it. A `build-cup --shared` cup loads in the interpreter, `run-native`, `--shared` and standalone programs, each of which hands it its own runtime. The cups it loads are written to `grappa-cups/` beside it (a compiled cup that already lies in its folder stays where it is), and a `--shared` build takes them along.
- The restrictions on extensions under `run-native` apply (see [ZIG-CUPS.md](ZIG-CUPS.md)).

Set `GRAPPA_GC_STRESS=1` to collect garbage at every opportunity, in both modes. It changes no result; use it when testing a cup or a runtime change, because a value that native code forgot to root then fails at once.

Both modes share classes, metaclasses, messages, object paths, closures, collections, file I/O, object pipelines, and the garbage collector. In the interpreter, `eval` accepts computed strings and `load` accepts computed `.pn` paths. Native compilation embeds literal source imports and literal string `eval`. Open compatibility work is continuations (parked; see `NEXT_SESSION.md`); two library differences are frozen by decision — collections compare by identity and a table keeps its keys in insertion order.

Set `ORIGINAL_POTION` to the absolute path of the original executable when running the tests to compare shared fixtures.

Use `|>` for integer bitwise OR. For example, `5 |> 2` returns `7`. Infix `|` connects pipeline stages. Update legacy infix bitwise `|` expressions to use `|>`.

## Editors

`editors/vscode` and `editors/vim` are ready-to-use folders, with no build step:
colours, indentation and `grappa check` problems in the text. From the
repository root:

```sh
# VS Code (restart it afterwards)
ln -s "$PWD/editors/vscode" ~/.vscode/extensions/grappa.grappa-0.1.0

# Vim 8+, as a package
mkdir -p ~/.vim/pack/grappa/start
ln -s "$PWD/editors/vim" ~/.vim/pack/grappa/start/grappa

# Neovim, as a package
mkdir -p ~/.local/share/nvim/site/pack/grappa/start
ln -s "$PWD/editors/vim" ~/.local/share/nvim/site/pack/grappa/start/grappa
```

`:helptags ALL` then gives `:help grappa`. See [editors/vscode](editors/vscode/README.md)
for its commands and settings. `make test-editors` compares both with Grappa's
lexer.

## Relational algebra

`extend relalg` attaches relational methods to a named table, a record instance, or a tuple of records. It returns the receiver, and aliases to that receiver see the same methods. Extending a user-defined class opts in its future instances, including instances of derived classes.

```grappa
sales = ((region="north", amount=7), (region="south", amount=2),
         (region="north", amount=5))
sales extend relalg
sales sum("region", "amount", "total") say
```

This prints `((region=north, total=12), (region=south, total=2))`. A single table or instance is a one-row relation. A tuple must have the same named columns on every row. Table column names must be strings. Derived relations keep their known columns when empty.

| Method | Result |
| --- | --- |
| `select("a", "b")` or `project("a", "b")` | Tables with the requested columns in that order. A tuple of names can also be passed as one argument. |
| `filter (row): ... .` or `where (row): ... .` | Original rows for which the predicate is true under Grappa's truth rules. |
| `rename("old", "new")` | Tables with the named column replaced. |
| `join(other, "key")` and `leftjoin(other, "key")` | Equality joins. Supply a third argument for a different right key. Equal-named join keys appear once. Rename other conflicting columns first. `nil` keys never match. Left joins fill missing right values with `nil`. |
| `cross(other)` | Every pair of rows, with disjoint column names. |
| `union(other)`, `intersect(other)`, `difference(other)`, `distinct` | Set operations by named field values using Grappa equality. Keep the first matching row's identity and order. |
| `count`, `sum("amount")` | Scalar row count or numeric total. `count("group")` and `sum("group", "amount")` return grouped rows. An optional final name replaces the default `count` or `sum` column. |

Relation results carry `relalg` so they can be used in another operation. On an extended receiver, `filter`, `join`, and `count` use their relational meanings. Filtering, projection, and joins preserve duplicates. Joins emit left rows in input order and matching right rows in right input order. Grouped results follow first-seen key order. The first implementation materializes rows and uses pairwise comparisons for joins and set membership.

## Mixins

`Mixin(requires=("area", "label"))` makes a mixin. Define methods on it as on a class, and apply it with `Square extend Describable`. `extend` first checks that the class answers every required message and otherwise fails, naming the missing ones and changing nothing. The check looks at names only, not arities, and happens when `extend` runs. A message of the mixin that the class already answers is a collision: `extend` fails and names them all, unless `Mixin(overrides=("string",))` lists it. `overrides` covers builtins, `relalg` operations and a parent's methods, never the class's own methods or an earlier mixin's. A method added to the mixin later is checked against every class that took it. A class adapts a mixin by defining its own method after `extend`. Methods resolve from the class's own members, then its mixins latest first, then its parent. A class's own method also wins over a `relalg` operation on its instances. See [the Book](BOOK.md#8-classes).

## Object pipelines

`|` connects a value or cursor to left-to-right stages. `where(block)` passes through the original object on a true result. `map(block)` emits one value per input, including `nil`. `flatmap(block)` emits the values from a cursor returned by the block. `take(n)` stops after at most `n` values. `collect` returns a tuple and `count` returns the number of values. Both consume the cursor.

`items(values)` expands a tuple and snapshots its membership. Passing a tuple directly sends it as one value. Transform stages produce a one-shot cursor. Run `cursor close` to discard it explicitly. A sink closes the cursor chain on completion or error, and `take` closes upstream as soon as its limit is reached.

On Linux, `Directory(path) entries` returns a cursor that opens a directory on first demand. Each result is a `FileInfo` snapshot with `/name`, `/path`, `/kind`, `/size`, and `/modified`. Sizes are bytes for regular files, and timestamps are Unix seconds. Unavailable metadata is `nil`. Entries arrive in filesystem order.

```grappa
files = Directory(".") entries |
  where((entry): entry /kind == "file".) |
  take(5) |
  collect

files extend relalg
files select("name", "size") say
```

## Shell objects

`Path` is an immutable path value holding bytes, performing no I/O. Construct it from a string or another `Path`; its messages are `name` (the final component as a string), `parent` (a new `Path`), `join(other)`, `normalize` (lexical only, no filesystem access), and `resolve`, which takes an explicit base path or resolves against the process working directory. Relative paths stay relative until `resolve` chooses a base. Two `Path` values are equal when their bytes are equal, and a `Path` renders as its raw bytes, so it can go where a string goes: `File(path, mode)`, `Directory(path)`, a command's `cwd`, and `gitStatus`'s `directory` all accept one.

```grappa
draft = Path("notes") join("draft.txt")
draft normalize say
File(draft, "r") read(5) say
```

A `Directory` can stat and open entries relative to its own handle. `Directory stat(name)` returns the same `FileInfo` snapshot as enumeration and never follows the final symlink; `Directory open(name, mode)` returns a `File` opened through the directory, with the same mode grammar as `File`. Each call opens the directory transiently and keeps no handle, so a partial enumeration cannot leak one.

`Process(pid)` is a lazy, read-only process reference. `/pid` is the stored pid and `/start` is the kernel start identity captured by the first successful `snapshot`. `snapshot` re-reads `/proc/<pid>/stat` and returns a named table with `pid`, `name`, `state`, `parent`, and `start`; a pid that no longer resolves fails with `no such process`, and a reused pid fails with `process pid was reused`. `Process all` is a lazy cursor over every process in ascending pid order, skipping entries that vanish mid-enumeration; its snapshot tables can `extend relalg` like any named records. Launching, signaling, and reaping stay with the CLI.

```grappa
rows = Process all | take(50) | collect
rows extend relalg
rows select("pid", "name") say
```

A `File` or a command pipe endpoint is also a byte source with borrowing adapters. `lines` returns a lazy cursor of byte-accurate strings — LF split, one trailing CR dropped, a final unterminated line emitted — and `jsonLines` decodes one JSON value per line, including named tables and tuples; a malformed line fails with `invalid JSON in jsonLines at line N`, and a line over 8 MiB fails either adapter. The cursor borrows the parent handle: early `take` or `cursor close` discards read-ahead but leaves the file open, an endpoint that reads to EOF follows the stream's own close rules, and the parent keeps its position wherever the adapter's reads put it.

```grappa
file = File("log.txt", "r")
first_two = file lines | take(2) | collect
rows = File("events.jsonl", "r") jsonLines | collect
```

## Script arguments

Put launcher options such as `-I` and `--tui` before the source. With `run` and `run-native`, arguments after the file name or `-e` source go to the script as strings in the zero-indexed `ARGV` tuple. An optional leading `--` marks the start of the arguments. Use `-- --` to pass a literal `--` as the first script argument.

Read an argument with `ARGV at 0` or use `ARGV at(i)` for a computed index. Classic Potion also supports the tuple-call shorthand `ARGV(i)`.

```grappa
if (ARGV at 0 == "--help"):
  "Usage: report.pn FILE" say
. elsif (ARGV length == 1):
  ARGV at 0 say
. else:
  "Expected one file name" say
.
```

Save this as `report.pn`. Run `grappa report.pn --help` to display the script's usage or `grappa report.pn 'report draft.txt'` to pass a file name. When launching an executable made with `build`, use `./report -- --help` to pass `--help` to the script.

## Cups

`load "stats" as stats` loads a file into a fresh cup scope and binds `stats` to the cup object; bare `load "stats"` keeps the classic lobby-merge behavior. A cup is an ordinary object whose sends resolve only the names it publishes: an `export Mean, Spread` statement lists them (cup globals or top-level lowercase bindings), and a cup with no `export` publishes every cup global while its scratch locals stay private. Reading a name the cup does not export fails (`stats does not understand Hidden`), even when the importer defines a same-named lobby global: a cup miss never falls through to the lobby. A message that nothing answers fails the same way on any other receiver, except `nil`, which answers `nil`; `x ?name` asks first.

```grappa
Mean = (values):
  sum(values) / (values length)
.

sum = (values):
  total = 0
  values each(v): total = total + v.
  total
.
```

Cup units are pre-bound, so an exported function may call a helper defined later in the file, and sends to exported closures run with the cup as their receiver. Exported lowercase bindings read their live top-level slot, so later writes stay visible. Two `load … as` aliases of one path share a single cup object, and the first load of a path decides its kind for the whole process: loading bare first and then `as` wraps the bare execution (its exported view is the program globals, filtered by the export list), while a cup first means a later bare load returns the cup's result and merges nothing. Cyclic loads and missing files use the bare-load diagnostics (`cyclic source load` / `cyclic literal load` in native mode, `could not load Grappa source`).

A file with a top-level `export` may also be run directly or checked on its own: the list publishes nothing there, and the file is pre-bound as a cup is. `Main` is `true` only in the file that was run directly, so `if Main: ... .` guards its script part; it is a constant decided at bind time, not a global. `examples/cups/report.pn`, which loads `cups/stats.pn`, is a worked example in both modes, and `tests/compatibility.py::test_cups` pins all of the above.

## Compiled cups

A cup can also be a compiled shared library. `grappa build-cup stats.pn -o stats.cup` compiles a `.pn` cup into a `.cup` (default output is the source stem plus `.cup` in the current directory). A `.cup` is an ELF shared object exporting two ABI symbols; the interpreter and generated executables load it through `dlopen` with `RTLD_LOCAL | RTLD_NOW` and cache it by resolved path.

Compiled cups use the same cup rules as source cups: `load "stats" as stats` binds a cup object, bare `load "stats"` returns the cup object too, and the source's `export` list or default-all view, plus its top-level local table, carry into the loaded cup. Resolution prefers a sibling `.cup` over `.pn` for an extensionless name, so `load "stats"` uses `stats.cup` when both exist (a decoy `stats.pn` is ignored); an explicit `load "stats.cup"` or an absolute path loads exactly that file. A missing extensionless name still reports `could not load Grappa source`.

`load "NAME"`, for a plain name (no `/`), looks in these places and takes the first that answers:

1. `NAME.cup`, then `NAME.pn`, upward from the loading file and in the start folder.
2. `cups/` of each folder upward from the loading file, nearest first, then `cups/` of the start folder. The nearest of these that has the name decides.
3. Grappa's home folder, the one described under `--shared` above. Its sources are `cups/NAME.pn`, else `ext/NAME.zig`, else `core/cups/NAME.zig`, and its compiled cup is `lib/NAME.cup`.
4. The user's cups, `cups/` in `$XDG_DATA_HOME/grappa`, or in `~/.local/share/grappa` without `XDG_DATA_HOME`.

`NAME.cup` and `NAME.pn` search the same places for exactly that file (in the home, `lib/NAME.cup` and `cups/NAME.pn`). A name with `/` is looked for in the first place only.

A `cups/` with a file `cups.lock` beside it, and the user's `cups/`, hold **installed cups**: a source `NAME.pn` or `NAME.zig`, with its compiled `NAME.cup`, made by `build-cup --shared`, beside it. In step 2, a `cups/` without `cups.lock` holds files like any of your own: `NAME.cup`, else `NAME.pn`; a `NAME.zig` there is not used. A file that step 1 finds inside the home's `cups/` or an installed-cups folder is treated as a cup of that place.

For the home's cups and installed ones, the compiled cup is taken while the sources it was built from are unchanged, or when it has no source. When it is missing or out of date, a `.pn` source is loaded instead. A Zig source cannot be interpreted: an out-of-date compiled cup is used with a warning, and without one the load is an error. Either says what to run: `make` in the home folder, or `grappa install` (`grappa install --user` for the user's cups). A `.pn` of these places behaves as a compiled cup does: a bare `load` runs it as a cup and then merges what it publishes.

`build-cup --shared` with no SOURCE compiles every cup of the home into its `lib/`, which must be a writable folder: what `make` does. The Zig cups go first, then each `.pn` cup after the home cups it loads, up to four at a time. A cup that is current is not compiled again, and each one compiled is named. When one fails, its old `lib/NAME.cup` stays, the cups that load it are skipped, the others still finish, and the exit status is 1. Two sources of one name are refused before anything is compiled. A `lib/*.cup` without a source is reported and left alone.

`check` reads these `.pn` sources, not their compiled cups. A standalone `build` or `emit` does not depend on the compiled cups either: it compiles the `.pn` source in and links the Zig source as `--ext` does (an `--ext` of the same name wins). It uses a compiled cup of these places only when there is no source for the name, or when it is asked for as `NAME.cup`.

With `stats.cup` beside `report.pn`, both `grappa run report.pn -- 4 8 15 16 oops 42` and `grappa run-native report.pn -- 4 8 15 16 oops 42` load the compiled cup and print `(skipping oops)` then `(mean: 17, spread: 176)`. `grappa check` never opens a compiled cup. It checks the Grappa source beside it, or takes every word of its Zig source for a name the cup may define; with neither, as with a source that does not parse, it says nothing about names that nothing answers.

A `.cup` need not come from Grappa source. [ZIG-CUPS.md](ZIG-CUPS.md) is the guide to writing one in Zig — the two routes, the ABI token, the callback status ABI, the blessed runtime surface, and the build commands. `ext/counter.zig` is a hand-written extension against the runtime SDK: with `rt.exportCup` it exports `grappa_cup_abi` (the runtime ABI token) and `grappa_cup_init`, and registers a `Counter` class using `rt.makeClosure` with `.external` bodies, `rt.installMethod`, and `rt.argValue`. Build it by staging the runtime sources beside `counter.zig` in a temporary directory and running:

```sh
zig build-lib counter.zig -dynamic -lc -lncursesw -ltinfo -O ReleaseSafe -femit-bin=counter.cup
```

`examples/extensions/driver.pn` loads `counter.cup` (`load "counter" as c`), instantiates `Counter`, increments it twice, and survives a GC churn loop; `grappa run` and `grappa run-native` both print `true`, `10`, `11`, `11`, `12`, `12`.

The loader checks the ABI token before running any cup code; a mismatch fails with a diagnostic naming both tokens and the remedy, for example:

```
cup '.../abiv2.cup' was built for a different Grappa ABI (expected 38ff41c5, got deadbeef); rebuild it with this Grappa version
```

A library missing the token symbol reports `does not export grappa_cup_abi`, and an init failure surfaces the extension's diagnostic at the `load` site. `tests/compatibility.py::test_compiled_cups` pins the hand-written extension, source compilation, sibling preference, both execution modes, error diagnostics, and check mode.

For trusted, bundled extensions there is also a static route that links the Zig module into a generated executable instead of loading a `.cup`. `ext/counter.zig` has both the C-ABI pair (`grappa_cup_abi`, `grappa_cup_init`) and the static entry `grappa_ext_register(ctx) rt.Failure!void`, sharing one `register` body. With `counter.zig` and `driver.pn` beside each other:

```sh
grappa build driver.pn --ext counter.zig -o driver
./driver
```

prints the same `true`, `10`, `11`, `11`, `12`, `12` sequence. `--ext` is repeatable, accepts `name=PATH` (the default registry name is the file stem), and is valid for `build`, `run-native`, and `emit`; for example `grappa run-native driver.pn --ext counter.zig` and `grappa emit driver.pn --ext counter.zig`. The extension is copied beside the generated program as `ext_0.zig` and called through `rt.entryStatic`; a literal `load "counter"` resolves through `rt.loadStaticCup`, and the static registry wins over sibling `.cup` and `.pn` files. There is a single runtime copy, so no ABI token or C-ABI error shim is involved. Registration failures surface at the `load` site and a built executable exits nonzero with the message; a missing `--ext` file fails like a missing script (`grappa: PATH: FileNotFound`). `tests/compatibility.py::test_static_extensions` pins the built and `run-native` outputs, precedence over a decoy `.pn`, `name=PATH`, failure diagnostics, and `emit` output.

## Installing cups

`grappa install` puts cups into the `cups/` of a project, or with `--user` into the user's `cups/`, and records each in `cups.lock`. The project is the nearest folder upward from the current one that has a `cups.lock`, else the current folder. Grappa's home folder is not a project.

```sh
grappa install --address ~/cups regex        # cup regex of the collection in ~/cups
grappa install ~/cups#regex                  # the same
grappa install https://example.org/cups@v1#regex   # from Git, at the tag v1
grappa install tools/stats.pn                # one file
grappa install                               # restore what cups.lock lists
grappa list                                  # what is installed
grappa update                                # read every cup again
grappa remove regex
```

What to install is one of:

- `NAME`, a cup of the collection at `--address ADDRESS`, else at `GRAPPA_CUPS`. There is no default collection. A NAME that Grappa brings along needs no install, unless an address is given.
- `ADDRESS#NAME`, a cup of that collection. `ADDRESS` alone will do when it holds one cup.
- `NAME@REF` or `ADDRESS@REF#NAME`, a cup of a Git collection at a branch, a tag or a full commit id.
- A path to a `.pn` or `.zig` file.

An address with `://`, of the form `[user@]host:path`, or ending in `.git` is a Git address; any other is a local folder, whose files are taken as they are, without Git. The `@` of a REF is one after the last `/` or `:`. The system `git` reads a Git address over `https`, `http`, `ssh`, `git` or `file`. It fetches into a temporary bare repository and nothing is checked out, so no hook, filter or symbolic link of what was fetched acts; submodules are not fetched. Git may ask for credentials on a terminal, but not with `--yes` or without one. An address with a password in it is refused, since `cups.lock` is committed.

A collection holds the cup NAME as `NAME/NAME.pn`, `NAME/NAME.zig`, `NAME.pn` or `NAME.zig`, only one of them. What a cup loads by a literal name, and Grappa does not bring along, is installed from the same collection; for a single file the collection is its folder. A collection may not have symbolic links, and a source may be 16 MB at most.

Before it changes anything, `install` shows each cup with its address, commit and file, and asks. `--yes` skips the question, and is required when standard input is not a terminal. A `.pn` cup stays source. A `.zig` cup is compiled, as `build-cup --shared` does it, and so needs Zig. When anything fails, the files and `cups.lock` stay as they were. **An installed cup is not sandboxed: it can do whatever your own programs can, and a `.zig` cup is native code.**

- A name stands for one cup: the same name from another address or file is refused. `--as OTHER` installs it under another name.
- A file in `cups/` that `cups.lock` does not list is never overwritten or removed, unless it has the same contents. A new `cups.lock` makes a bare `load` run the `.pn` files already in `cups/` as cups.
- An installed source that was edited is never overwritten or removed: move your version elsewhere first.
- `remove` refuses a cup that another installed cup loads, unless both are named.
- A `cups/` that `install` creates in a project gets a `.gitignore` for `*.cup`.

Commit `cups.lock`. It has a comment line, then one line for each cup, sorted by name:

```
NAME FILE SHA256 COMMIT REF ADDRESS
```

`FILE` is the path in the collection. `COMMIT` is the full commit id and `REF` what was asked for; either is `-` when there is none. `grappa install` restores exactly the recorded commit, and `grappa update` reads each REF, or the default branch, as it is now; a cup at a full commit id stays. A relative local address is relative to the folder of `cups.lock`. After a clone, or with a new Grappa, `grappa install` fetches what is missing, checks it against the `SHA256`, and compiles what is not current, without asking. `grappa list` marks a cup that is `missing`, `edited`, `not compiled` or `old`.

## Error handling

Failures use the same path as Zig error unions: an operation that can fail keeps failing until a `catch` expression handles it, and an uncaught failure still prints `path:line:column: message` and exits nonzero. `catch` binds tighter than assignment, so the recovered value is what gets assigned:

```grappa
ratio = (100 / (ARGV at 0 integer)) catch 0
result = cli run(command) catch (err):
  log push("failed: " + err /message)
  nil
.
```

The right side is an ordinary expression. A closure receives the error record as its only argument; any other value is used as the fallback. A successful left side never evaluates the handler. Raise your own failure with `raise "message"` for a string literal or `raise(value)` for any computed value — a spaced identifier chains instead of passing, so keep the parentheses — including from inside a handler:

```grappa
retry = (n): raise(n) catch (err): err /value + 1..
```

The record exposes `/kind` (`"Runtime"`, `"Io"`, or `"Raise"`), `/message`, `/path`, `/line`, `/column`, `/value`, and `/cause` (`nil` today). TUI cancellation and out-of-memory failures are never caught: `Cancelled` and `OutOfMemory` pass through `catch`, so `q` still closes the session and reaps child processes. Both the interpreter and `run-native` produce the same records.

## External commands

On Linux, `shell` is a built-in `CLI` receiver with the `systemCLI` mixin. Send it a command name followed by its arguments.

```grappa
shell ls -l my_folder
shell cat "report draft.txt"
```

An unknown message on a `CLI` receiver launches the command. Defined methods such as `extend` and `run` use ordinary Grappa dispatch, and in command form the shell command namespace resolves ahead of incidental Grappa builtins and globals. Bare command arguments are literal words. Use quotes for empty arguments or words containing spaces or Grappa delimiters such as `,` and `|`. Use parentheses for computed arguments, as in `shell cat(ARGV at 0)`. The program receives an argument vector directly, so its argv matches Bash's for quoted names, empty arguments, `--`, and punctuation.

The command name can be a `PATH`-resolved executable name, an absolute or relative path, or a script, as in `shell /usr/bin/true`, `shell ./build.sh`, `shell true`, `shell false`, or `shell [ -f report.pn ]`. A quoted name forces command dispatch, so `shell "run" …` launches a program named `run` even though `run` is a CLI control.

Known Bash builtins such as `cd`, `read`, `printf`, `test`, `[`, `true`, and `false` run through `bash -c '<name> "$@"'` so they follow Bash's own argument handling, input, and exit status, while the child still receives the exact argv. A child terminated by a signal on a Bash-routed path reports Bash's `128+signal` exit code instead of the raw signal. Invoke `shell bash -c '…'` directly for shell expansion, byte pipes, or compound syntax.

Create a CLI receiver with options to capture output or set other defaults. `CLI()` selects interface version 1.

```grappa
tools = CLI(options=(stdout="capture", stderr="capture"))
tools extend systemCLI
result = tools cat "report draft.txt"
if (result /exitCode == 0):
  result /stdout print
.
```

Set `cwd` for the child's working directory and `env` to override its environment. An environment value of `nil` removes that variable. The runner resolves a program name using the child's effective `PATH` from its working directory.

Set `stdin`, `stdout`, or `stderr` to a `File`, `"inherit"`, or `"discard"`. For stdout and stderr, `"capture"` returns the stream as `Bytes`. `captureLimit` sets the maximum bytes per captured stream and defaults to 8 MiB. The default stream policy is inherit in headless mode and discard in TUI mode. The CLI borrows redirected files and leaves them open.

Command sends wait for the child and return a `CommandResult` with `/pid`, `/exitCode`, `/signal`, `/stdout`, and `/stderr`. A normal nonzero exit sets `/exitCode`. Termination by a signal sets `/signal` to its Linux number. Uncaptured streams are `nil`. Failed launches and capture overflow produce runtime errors.

For per-command settings, `shell run(Command(program, argv, options))` takes a command descriptor. Pass a tuple of strings as `argv`. `command argv` returns a copy of the stored tuple.

### Receiver Bash context

Each `CLI` receiver keeps its own Bash context. `cd`, `export`, `unset`, and `source` on a receiver persist its working directory and environment overrides, so later commands on the same receiver see them. The Grappa process's own working directory and environment are untouched, and separate receivers keep separate state.

```grappa
tools = CLI(options=(stdout="capture", stderr="capture"))
tools extend systemCLI
tools cd "build"
tools export "FORMAT=wide"
listing = tools ls
```

A failing state command leaves the receiver unchanged and returns Bash's exit status with its diagnostic in `/stderr`. Once a receiver holds Bash state, its bare commands run under Bash's execution rules, so functions defined by `source` resolve too. Only functions the sourced file marks with `export -f` persist on later commands; plain unexported functions do not survive the receiver's `env -0` capture.

`exit` and `read` act on the context the same way. `shell exit` (or `shell exit 3`) ends the receiver's Bash context, so later commands start fresh, and reports the status. `shell read name` reads one line from the receiver's stdin policy and exports `name` into the context, so later commands see `$name`; at end of input nothing changes and the status is 1. Cancelling an invocation — `job cancel`, or closing a TUI — kills the whole process tree it started rather than only the direct child, so a background job left behind by a sourced script does not outlive the cancellation.

### Streaming commands

Send `streaming` before a command to get a `CommandInvocation` as soon as the executable starts.

```grappa
job = shell streaming cat
job /stdin write("hello\n")
job /stdin close
chunk = job /stdout read(4096)
while (chunk != nil):
  chunk print
  chunk = job /stdout read(4096)
.
result = job wait
```

`/stdin` accepts strings and `Bytes`. `write` returns the number of bytes accepted, which can be short if the child closes its input. `/stdout` and `/stderr` read up to the requested number of bytes and return `nil` at EOF. Closing stdin sends EOF. Closing an output stream discards its queued bytes and closes that pipe.

`wait` closes stdin, reaps the child, and returns a `CommandResult`. Unread bytes from piped outputs remain available through their stream objects. The result has `Bytes` fields for streams configured with `"capture"`. `shell start(Command(program, argv, options))` starts a streaming invocation with per-command settings. Each stream defaults to a pipe, and explicit settings can capture, discard, inherit, or redirect streams to files.

Reads, writes, and waits service both output pipes on the script thread. `captureLimit` bounds the unread queue for each piped output and the full buffer for each captured output. Consume both outputs as needed or redirect one of them. `job cancel` and `job close` close the pipes and terminate and reap an active child. A controlled process that nobody references is stopped and reaped, as are any still running when the script ends. Closing the TUI also cancels a pending invocation operation.

### Git status records

`gitStatus` converts a named table to a `Command` and decodes its captured output into a tuple of named tables.

```grappa
command = gitStatus encode((directory=Directory("."), includeUntracked=true))
result = shell run(command)
if (result /exitCode == 0):
  rows = gitStatus decode(result)
  rows extend relalg
  rows select("path", "indexStatus", "worktreeStatus") say
. else:
  result /stderr print
.
```

`directory` accepts a path string or a `Directory` and defaults to the current working directory. `includeUntracked` defaults to `true` and reports individual untracked files. `paths` is an optional tuple of Git pathspec strings, passed as separate arguments after `--`. Omitted or `nil` fields use defaults. `executable` defaults to `git`.

Each row has `path`, `previousPath`, `indexStatus`, and `worktreeStatus`. Paths are relative to the repository root and preserve their original bytes. `previousPath` holds the source of a rename or copy and is `nil` for other entries. Status columns hold Git's one-character codes, including a space for an unchanged side. [Git porcelain v1 format](https://git-scm.com/docs/git-status#_porcelain_format_version_1)

The adapter checks for Git 2.11 or later with a bounded version probe at launch. The command and result expose `/format` as `git-status-v1-z`. `gitStatus decode(result)` requires a successful result from this adapter. `gitStatus decode(bytes)` reads `Bytes` already in that format. Malformed output reports the byte offset. [Git 2.11 format selection](https://github.com/git/git/blob/v2.11.0/builtin/commit.c#L134-L149)

### Commands in object pipelines

`shell pipe(command)` returns a cursor that starts the command on the first pull and uses the command adapter's output format. Git status rows can go straight through `where`, `map`, or `flatmap`.

```grappa
command = gitStatus encode((directory=Directory(".")))
changes = shell pipe(command) |
  where((row): (row at "indexStatus") != "?".) |
  take(10) |
  collect
```

For a raw `Command`, select `stdout="lines"` to get one string per line. The decoder accepts LF and CRLF and emits a final unterminated line. Use `flatmap` with a block that constructs a command from each input row when you need one invocation per row.

To feed one invocation, pass `input` and an explicit `stdin` encoder. `lines` sends each string followed by LF. `jsonLines` serializes each value as JSON, including named tables and record fields. Use `items` to send tuple members separately.

```grappa
records = items(((path="draft.txt", priority=1), (path="final.txt", priority=2)))
source = shell pipe(Command("cat"), input=records, stdin="jsonLines", stdout="lines")
lines = source | collect
source /result /exitCode say
```

The cursor services stdin and stdout together on the script thread and captures stderr separately by default. `captureLimit` bounds a decoded record and captured stderr. At EOF, the original cursor exposes the final `CommandResult` through `/result`. The pipeline requires a zero exit status by default. Pass `requireSuccess=false` to consume available rows and inspect the exit status and stderr yourself. An early stop such as `take(10)` closes the streams and reaps the child if the cursor has yet to reach EOF. In that case `/result` is `nil`. `take(0)` starts no command.

## Built-in terminal UI

Run an interpreted script with `grappa run --tui script.pn`, or launch a compiled script with `./script --tui`.

```grappa
TUI show("Press a key")
TUI on (key):
  TUI show("Received " + key)
.
```

The main thread owns the terminal and redraws the latest view. One managed data thread owns the script, objects, and key callbacks. The library copies view text across the thread boundary. Press `q` or Ctrl-C to close the session, or call `TUI close` from the script. `TUI width` and `TUI height` report the terminal dimensions. Headless execution uses one thread.

The terminal backend is wide-character `ncursesw`, linked through `pkg-config` for the interpreter and directly for compiled scripts; building requires an ncursesw installation. View text renders as wide characters, each key event is a whole UTF-8 string, and terminal resizes take effect during a session, including while a command is blocked. The terminal is restored after quitting, an interrupt, an error, and when the controlling pty disappears. The session enters through `newterm`, so a `TERM` with no terminfo entry fails cleanly.

Special keys arrive by name: `up`, `down`, `left`, `right`, `home`, `end`, `pageup`, `pagedown`, `insert`, `delete`, and `f1` onward, while Enter, Tab, and Escape stay their control-byte strings and backspace is `\b`. `TUI view` publishes a styled frame: a tuple of lines, where a line is a string or a tuple of spans and a span is a string or a `(text=…, style=…)` table. A style is space-separated tokens — `bold`, `dim`, `underline`, `reverse`, `standout`, a color name, and `on <color>` for the background — resolved to terminal colors and attributes, falling back to plain text on a colorless terminal.

`TUI table` publishes a selectable table and makes it the active view. `rows` is a tuple of rows, `columns` an optional bold header, and `selected` the initial cursor. The UI thread owns the cursor: arrow, page, home, and end keys move the highlight instantly, even while the script is busy, and post events to the same `TUI on` handler as named tables, `(select=index)` and `(activate=index)`. Because a session shows one view, a table handler records the event and re-publishes the table rather than replacing the frame.

```grappa
rows = (("alpha", "1"), ("beta", "2"), ("gamma", "3"))
TUI table((rows=rows, columns=("name", "n"), selected=0))
TUI on (event):
  if (event kind == Table):
    picked = event at "select"
    TUI table((rows=rows, columns=("name", "n"), selected=picked))
  . else:
    TUI show("key " + event)
  .
.
```
