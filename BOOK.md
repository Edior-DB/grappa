# The Grappa Book

A hands-on guide to Grappa: the classic Potion language as
implemented by this repository's Zig interpreter and native compiler.
Every example in this book runs — most are lifted from the project's
passing test fixtures, and the rest were probed against the interpreter
before being written down. Where a behavior is a deliberate wart of the
language, the book says so instead of papering over it.

The interpreter runs a `.pn` script with no toolchain installed; the
optional native compiler turns the same script into a standalone
executable. The language surface is identical in both modes unless a
chapter says otherwise.

Companion document: [README](README.md) for build and usage in brief.

## Contents

1. [A first session](#1-a-first-session)
2. [Values and kinds](#2-values-and-kinds)
3. [Names: locals, globals, and messages](#3-names-locals-globals-and-messages)
4. [Blocks and functions](#4-blocks-and-functions)
5. [Control flow and truth](#5-control-flow-and-truth)
6. [Strings](#6-strings)
7. [Tuples and tables](#7-tuples-and-tables)
8. [Classes](#8-classes)
9. [Object pipelines](#9-object-pipelines)
10. [Relational algebra](#10-relational-algebra)
11. [Failures: catch and raise](#11-failures-catch-and-raise)
12. [Files and paths](#12-files-and-paths)
13. [The filesystem and other processes](#13-the-filesystem-and-other-processes)
14. [Byte streams: lines and jsonLines](#14-byte-streams-lines-and-jsonlines)
15. [Running commands](#15-running-commands)
16. [Git status records](#16-git-status-records)
17. [Cups: modules and extensions](#17-cups-modules-and-extensions)
18. [The terminal UI](#18-the-terminal-ui)
19. [Pitfalls](#19-pitfalls)
20. [Quick reference](#20-quick-reference)

## 1. A first session

Build the interpreter once (Zig 0.17, libc, ncursesw):

```sh
make
```

The `grappa` binary interprets by default. Give it a script, or `-e` for
a one-liner. `-I` prints the value of the script's last expression:

```sh
bin/grappa -I -e 'double = (x): x * 2.
double(21)'
```

prints `42`. The same script runs from a file — `report.pn`:

```grappa
double = (x): x * 2.
double(21)
```

```sh
bin/grappa -I report.pn
```

There are two execution backends, and everything in this book holds in
both:

| Command | What happens |
| --- | --- |
| `grappa script.pn`, `grappa run script.pn`, `grappa -e '…'` | Interpreted, in this process. No Zig needed at runtime. |
| `grappa run-native script.pn` | Compiles the script and runs it inside `grappa` (uses `zig` or `GRAPPA_ZIG`). |
| `grappa build script.pn -o ./tool` | Saves a native executable; `./tool -I` prints like the interpreter. |
| `grappa build --shared script.pn -o ./tool` | A small executable that uses `libgrappa.so`; its cups go to `grappa-cups/`. |
| `grappa emit script.pn` | Prints the generated Zig for inspection. |
| `grappa check script.pn` | Parses and binds only; catches syntax and name errors without running, and warns about messages that nothing answers. |
| `grappa NAME args…` | With no file `NAME` here, runs the command `grappa-NAME` from the `bin/` of Grappa's home. |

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

`Main` is `true` in the file (or `-e` text) that was run directly, and `false`
in a loaded file, a cup or an `eval` string. It lets one file be both a script
and a cup:

```grappa
greet = (who): ("hello " + who) say.

if Main:
  greet("world")
.
```

`Main` is a constant decided when the file is bound, not a global: each file
sees its own value, inside functions too. A file that assigns `Main` itself
(or takes a parameter of that name) keeps the ordinary meaning of `Main`
everywhere in that file, and `Main(...)` or `x Main` are always ordinary sends.

### The interactive session

`grappa` with no arguments, at a terminal, reads entries and shows their
values one at a time. No Zig toolchain is needed.

```text
Grappa 0.1.0 · :help for help, Ctrl-D to leave

› x = 5
= 5
› double = (n):
·   n * x
· .
= function(n)
› x = 6, double(7)
= 42
› (1, 2) at("x") + it
                 ^
  expected a number
› rows = ((name="ann", score=91), (name="bob", score=7))
= name  score
  ───────────
  ann      91
  bob       7
› :quit
```

- **One scope.** Names, globals, classes and loaded cups last. A name keeps
  one slot, so a function made earlier sees a later assignment. As in a file,
  a name a function uses before anything assigned it is a message send, not
  that later local.
- **Values.** The value of an entry is shown unless it is `nil`, and `it`
  names the last one shown (until you assign `it` yourself). `say` and `print`
  write as they always do.
- **Several lines.** An entry goes on while a block, bracket or string is
  open. An `else` belongs on the line that closes the block, `. else:`; on a
  line of its own it comes too late. A pasted block is one entry.
- **Editing.** Arrows, Ctrl-A and Ctrl-E, Alt-B and Alt-F, Ctrl-W, Ctrl-U,
  Ctrl-K, Ctrl-L, Tab to complete, Up and Down for history (kept in
  `~/.local/state/grappa/history`; an entry that starts with a space is not).
  Alt-Enter adds a line.
- **Ctrl-C** drops the entry being typed, or stops the one running and keeps
  the session. It reaches every process in the terminal's foreground group,
  those an earlier entry started included.
- **Commands.** `:help`, `:names`, `:clear` (the screen) and `:quit`.

`load` resolves from the current folder, and a file loaded once is not read
again. Tasks of the async cup move only while something awaits them, and
leaving does not wait for them. `grappa repl` reads entries from a pipe,
without prompt or colour, and exits with status 1 if one failed. `NO_COLOR`
turns colour off; under `TERM=dumb` the terminal edits the line itself.

## 2. Values and kinds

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
see [Pitfalls](#19-pitfalls).

- **`nil`** is the absence of a value. Unset fields and missing lookups
  read as `nil`, and so does an unknown message sent to `nil` itself.
- **Booleans** are `true` and `false`.
- **Integers** are 64-bit: `42`, `-1025`, `0x10` (16), and `5 |> 2` for
  bitwise OR. A number written with an exponent or a decimal point is a
  **decimal**: `1e3` is `1000.0`, `1.25 + 2` is `3.25`.
- **Strings** are byte sequences. `"ab" + "cd"` concatenates; there is no
  string repetition operator. More in [Strings](#6-strings).
- **Tuples** and **tables** are the collections; see
  [Tuples and tables](#7-tuples-and-tables).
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
NaN. `sqrt` of a negative number is a NaN (`0 sqrt` is `0.0`). Compare a
NaN with anything and you get `false`, so guard a decimal division before
relying on its result.

```grappa
(1.0 / 0, 1 % 0.0, (0.0 / 0.0) == (0.0 / 0.0), 0 sqrt)
```

is `(inf, nan, false, 0.0)`; `1 / 0` fails instead.

## 3. Names: locals, globals, and messages

A bare name is one of three things, decided in this order:

1. **A local binding** — a parameter or an assignment in the current
   function's scope chain. Assignments never shadow an existing outer
   binding from an inner scope; writing the name writes that same slot.
2. **A global** — any name starting with an uppercase letter. `Answer = 42`
   defines a global; assignments to uppercase names always write the
   globals map, whatever scope you are in.
3. **A message** — a lowercase name that resolves nowhere else becomes a
   dynamic message send to the current receiver, and it fails when nothing
   answers.

<!-- book: filesystem -->
```grappa
answer = 1
Answer = 2
(answer, Answer, nosuchname catch (e): e /message.)
```

prints `(1, 2, Lobby does not understand nosuchname)`. The lobby is the
receiver of a program's top level. Any other receiver fails the same way
(`Integer does not understand zed`), with two exceptions: `nil` answers `nil`
to a message it does not know, so a chain over an absent value ends in `nil`,
and a class may take unknown messages itself
([§8](#taking-unknown-messages)). Ask first with `?`: `x ?name` is `true` or
`false`, and `x ?name(1)` sends only when `x` answers `name`, and is `nil`
otherwise.

A lowercase name assigned later in the same file does *not* resolve
lexically from a closure defined earlier — it becomes a dynamic send.
A name assigned before the closure that references it (including the
closure's own name, for recursion) works everywhere. A cup is bound
differently, so its functions can call helpers defined later; see
[§17](#17-cups-modules-and-extensions).

## 4. Blocks and functions

A function is a block: parameters, a colon, statements, and a dot.

```grappa
make = (n):
  bump = (by:=1): n = n + by.
  (): bump(by=3).
.
next = make(10)
```

- `make(10)` calls it; `next()` calls the returned closure with no
  arguments — `13`.
- Statements inside a block are separated by newlines or commas; the
  block's value is its last statement.
- `(by:=1)` declares an optional parameter with a literal default.
  Omitted arguments take it; `bump(by=3)` overrides by name, whatever its
  place: `f(1, c=5)` sets the third parameter and leaves the second alone.
- Arguments can be positional or named: `sub(y=12, x=89)` calls
  `sub = (x, y): y - x.` and yields `-77`.
- Blocks close over their defining scope and keep it alive: `bump` writes
  the captured `n`, and both closures returned from `make` share it.

Recursion is fine — the assignment registers the name before the block's
body is evaluated:

```grappa
fact = (n): if (n < 2): 1. else: n * fact(n - 1)..
fact(10)
```

Typed parameters and defaults are literal-only constructs:

```grappa
Pair = Class (left, right): /left = left, /right = right.
```

The signature reader accepts `name=Type` annotations and `name:=literal`
defaults; defaults must be literals.

## 5. Control flow and truth

Only `nil` and `false` are falsy. Zero, the empty string, and empty
collections are all **true**:

```grappa
(if (0): "zero is true".)
(if (""): "empty string is true".)
(if (nil): "never". else: "nil is false".)
```

Conditionals and loops:

```grappa
if (ARGV length == 0):
  "no arguments" say
. elsif (ARGV at 0 == "--help"):
  "usage" say
. else:
  (ARGV at 0) say
.

i = 0
while (i < 4): i = i + 1.
```

`loop` repeats forever (escape with `return` or by failing), `break` and
`continue` work inside loops, and `return` leaves a function early.

Number iteration comes as messages, not statements:

<!-- book: many -->
```grappa
3 times (i): i say.
```

prints `0`, `1`, `2`; the expression itself yields its receiver (`3`). `to`
walks an inclusive range and yields the last iterated number (the
receiver when the range is empty):

<!-- book: many -->
```grappa
sum = 0
1 to 3 (n): sum = sum + n.
(sum, 3 to 1: nil.)
```

is `(6, 3)`.

`and`, `or`, and `not` are keywords with short-circuit semantics:
`a and b` yields `b` when `a` is truthy (else `a`); `a or b` yields `b`
when `a` is falsy (else `a`); `not x` is boolean negation. They belong in
condition positions, because their precedence is **below assignment** —
see [Pitfalls](#19-pitfalls) before writing `x = a or b`.

```grappa
ready = false
if (ready or (1 < 2)): "yes" say. else: "no" say.
if (not ready and (1 < 2)): "both" say.
```

prints `yes`, then `both`.

## 6. Strings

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
  ([§14](#14-byte-streams-lines-and-jsonlines)).
- Strings compare by bytes: `("abc" == "a" + "bc") at 0` is `true`.

`print` writes without a newline, `say` adds one, `string` renders any
value, `inspect` renders deeper structure.

`pour` fills the named slots of a string:

```grappa
"Say :this to :whom" pour(this="hello", whom="world")
```

is `Say hello to world`.

One table or object can bring the values instead, from its keys or fields:

```grappa
Invoice = Class (name, amount): /name = name, /amount = amount.
"Dear :name, you owe :(amount)EUR" pour(Invoice("Ada", 36))
```

is `Dear Ada, you owe 36EUR`.

- A slot is `:` and a name of ASCII letters, digits and `_` that does not
  start with a digit, so `12:30` and `http://` are plain text. Write
  `:(name)` when more text follows directly, or for a name with other
  letters. `::` is a plain colon.
- Values are rendered as `string` does. What was poured in is not searched
  for slots.
- A slot without a value fails (`pour: no value for :whom`), and so does a
  named argument without a slot (`pour: no slot for whom`). A table or an
  object may have more than the string uses, and a value that is there but
  `nil` is poured as `nil`.
- The string is an ordinary one and does not see local variables: write
  `pour(name=name)`.
- **`pour` does not escape.** It cannot know whether the text is meant for
  HTML, a shell or a terminal. Escape a value for its target before you
  pour it.

## 7. Tuples and tables

Two collection shapes, one literal syntax:

```grappa
items = (1, 2)
items put(index=0, value=9)
data = (name="Potion", count=2)
```

`(1, 2)` is a **tuple**; `(name="Potion", count=2)` is a **named table**.
Index and read:

```grappa
items = (1, 2)
items put(index=0, value=9)
data = (name="Potion", count=2)
(items[0], items at 0, items(0), data("name"), data at "name")
```

`(9, 9, 9, Potion, Potion)`. The bracket, `at`, and call forms all read;
`put` writes by index, `push` appends, `pop` removes the last, `remove`
and `delete` also exist — `delete` answers `nil` on a table (mutating
it) and the trimmed tuple on a tuple. `first`, `last`, `length`, and `empty` do what
their names say.

Iteration and mapping:

```grappa
doubled = (1, 2, 3) map(v): v * 2.
total = 0
(1, 2, 3) each(v): total = total + v.
sorted = (3, 1, 2) sort
backwards = (3, 1, 2) sort(false)
```

`doubled` is `(2, 4, 6)`; `total` is `6`; `sorted` is `(1, 2, 3)` —
`sort` is ascending, and `sort(false)` reverses it. Over a named table,
`map(k, v): …` takes both the key and the value:

<!-- book: many -->
```grappa
values = (a=2, b=1) map(k,v): v * 2.
```

is `(4, 2)` — values in table order. `keys` and `values` extract the two
sides as tuples.

**Equality is identity for collections.** Two tuples with the same
contents are two different objects:

<!-- book: many -->
```grappa
((1, 2) == (1, 2)) at 0
```

is `false`. Strings compare by bytes, collections by object. `clone`
makes an independent copy, and `join(", ")` renders a collection into a
string. `slice` selects a range — **inclusive on collections,
end-exclusive on strings**: `(1, 2, 3, 4) slice(0, 2)` is `(1, 2, 3)`,
while `"abcd" slice(0, 2)` is `ab`. A reversed range is empty on a string
and order-insensitive on a collection: `"abc" slice(2, 1)` is `""` and
`(1, 2, 3) slice(2, 1)` is `(2, 3)`.

A note on rendering: tuples print as `(a, b)`, tables as
`(key=value)`, and nested tuples as `((1, 2))` — a one-element tuple
still has its parens. `nil` inside a collection prints as `nil`.

## 8. Classes

A class is defined with `Class`, a constructor block, and field
assignments with the `/name` path syntax:

```grappa
Pair = Class (left, right): /left = left, /right = right.
Pair sum = (): /left + /right.
pair = Pair(7, 8)
pair sum
```

`Pair sum` defines a method on the class; `pair sum` sends it. Fields set
with `/left = left` in the constructor are readable with the path form
only: `pair /left` is `7`. The `at` and call forms read collections and
strings, not instances — `pair at "left"` fails. Inheritance names the
parent before `Class`:

```grappa
Pair = Class (left, right): /left = left, /right = right.
Pair sum = (): /left + /right.
Derived = Pair Class
Derived(7, 8) sum
```

Methods live on the class chain; `is` walks it, so a `Derived` instance
answers `is Pair` and `is Object`, and a class answers `is(Class)` and
`is(VTable)`.

Methods can also be installed on a *kind's* class — the metaclass — to
extend builtins:

<!-- book: many -->
```grappa
String details = (): (surname="Potion").
"Name" details("surname")
```

is `Potion`. The `meta` form installs with explicit metaclass intent:

<!-- book: many -->
```grappa
Color = Class
Color meta length = (): 7.
Color length
```

is `7`. User-defined classes opt into relational methods with
`extend relalg` ([§10](#10-relational-algebra)); mixins like `systemCLI`
attach whole interfaces ([§15](#15-running-commands)).

### Mixins

`Mixin` makes a set of methods that any class can take on with `extend`.
`requires` names the messages the class must already answer:

```grappa
Describable = Mixin(requires=("area", "label"))
Describable describe = (): (self label) + ": " + (self area string).
Square = Class (side): /side = side.
Square area = (): /side * /side.
Square label = (): "square".
Square extend Describable
Square(3) describe
```

is `square: 9`. A class that lacks a required message is refused and left
as it was, and the failure names everything that is missing:

```grappa
Describable = Mixin(requires=("area", "label"))
Point = Class (x): /x = x.
(Point extend Describable) catch (err): err /message string.
```

is `Describable requires: area, label`. A requirement is met by a method of
the class or of a parent, by a mixin applied earlier, by a relational
operation on a `relalg` class, or by a builtin that instances support;
globals never count. Only names are checked, not arities, and only at the
moment `extend` runs.

A mixin never replaces a message silently. When the class already answers
one of the mixin's messages, `extend` fails, names all of them, and leaves
the class as it was. A mixin that replaces a message on purpose says so in
`overrides`:

```grappa
Plain = Mixin()
Plain string = (): "a guest".
Polite = Mixin(overrides=("string",))
Polite string = (): "our guest " + /name.
Guest = Class (name): /name = name.
early = Guest("ann")
refused = (Guest extend Plain) catch (err): err /message string.
Guest extend Polite
(refused, early string)
```

is `(Plain collides with: string, our guest ann)`.

- `overrides` reaches builtins, relational operations and the methods of a
  parent. It does not reach a method of the class itself or of a mixin
  applied earlier: these always collide.
- To adapt a mixin, define the class's own method after `extend`; it wins
  over the mixin's.
- Instances made before `extend` see the new methods, as do methods added
  to the mixin afterwards. Such a late method is checked against every class
  that took the mixin, and its definition fails when it collides.
- A class's own method and its mixins win over its parent, and over
  `relalg`: a `count` defined by a class answers for its instances, while
  `count` on a tuple stays relational. `extend relalg` after a mixin that
  answers one of its operations fails, unless the mixin's `overrides` names
  it.

Only a class made with `Class` can take a mixin, and a mixin can be neither
called nor used as a parent.

### Taking unknown messages

A class that defines `doesNotUnderstand` takes every message its instances do
not answer. The method gets the name as a string, and the arguments as a
tuple, or as a table when they are all named:

```grappa
Recorder = Class: /seen = ().
Recorder doesNotUnderstand = (name, arguments):
  /seen push(name + " " + (arguments string))
  self.
r = Recorder()
r open("a", 2) close
r move(to="b")
r /seen join("; ")
```

is `open (a, 2); close (); move (to=b)`. The method is inherited, and a mixin
can bring it. The class's own methods and the builtins its instances support
come first; the globals come after, so a message named like a global still
reaches the hook. Inside the class's methods a name without a receiver is
different: there a global wins, and only a name that nothing else answers goes
to the hook. `r ?open` stays `false`. A call that mixes positional and named
arguments fails.

## 9. Object pipelines

`|` connects a source to left-to-right stages over real objects:

```grappa
big = Directory(".") entries |
  where((entry): entry /kind == "file" and entry /size != nil and entry /size >= 10000.) |
  take(10) |
  collect
```

- **Sources**: a cursor (`Directory(".") entries`, `Process all`, a
  command pipe, an adapter) supplies items on demand. An ordinary value
  enters as one item; `items(values)` expands a tuple member by member.
- **Stages**: `where(block)` passes the original object through when the
  block is true; `map(block)` emits one value per input (including
  `nil`); `flatmap(block)` emits everything from the cursor the block
  returns.
- **Limits**: `take(n)` stops after `n` items — `take(0)` pulls nothing
  and opens nothing.
- **Sinks**: `collect` returns a tuple of the emitted values; `count`
  returns how many.

The whole chain is pull-based and one-shot. Closing happens by itself at
the end, on an early `take`, or on a failure, and `cursor close` closes
it early by hand. A stored cursor cannot be re-pulled after EOF.

`|` binds below comparisons and above assignment, so a pipeline continues
nicely on the next line. `|>` is *bitwise OR* on integers, spelled
differently on purpose: `5 |> 2` is `7`.

## 10. Relational algebra

`extend relalg` attaches relational methods to a named table, a record
instance, or a tuple of uniformly-named rows, and returns the receiver:

```grappa
sales = ((region="north", amount=7), (region="south", amount=2),
         (region="north", amount=5))
sales extend relalg
sales sum("region", "amount", "total") say
```

prints `((region=north, total=12), (region=south, total=2))`.

| Method | Result |
| --- | --- |
| `select("a", "b")` / `project(…)` | the requested columns, in order |
| `filter (row): … .` / `where (row): … .` | rows for which the block is true |
| `rename("old", "new")` | one column renamed |
| `join(other, "key")`, `leftjoin(other, "key")` | equality joins; `nil` keys never match; left joins fill with `nil` |
| `cross(other)` | every pair, disjoint column names |
| `union`, `intersect`, `difference`, `distinct` | set operations by field values, first-seen order |
| `count`, `sum("amount")` | scalar totals |
| `count("group")`, `sum("group", "amount", "total")` | grouped rows in first-seen order |

Derived relations keep `relalg`, so results chain directly. Rows keep
their object identity through `filter`. Joins emit left rows in input
order; grouping follows first-seen key order.

`where`, `join`, and `count` change meaning on an extended receiver —
they are the relational operations now.

## 11. Failures: catch and raise

Operations that can fail travel the same channel; `catch` decides what
happens, and an uncaught failure prints `path:line:column: message` and
exits nonzero.

`catch` binds tighter than assignment. Its right side is a value (the
fallback) or a closure (the handler):

```grappa
ratio = (100 / (ARGV at 0 integer)) catch 0
report = (1 / 0) catch (err): ((err /kind string) + " " + (err /message string), err /line > 0, err /cause == nil).
```

`report` is `(Runtime division by zero, true, true)`. The handler's
argument is the error record: `/kind` is `"Runtime"`, `"Io"`, or
`"Raise"`; `/message`, `/path`, `/line`, `/column` locate the failure;
`/value` carries what `raise` threw (`nil` otherwise); `/cause` is
reserved. A successful left side never evaluates the right.

Raise your own failure — computed values need contiguous parentheses:

<!-- book: many -->
```grappa
a = raise "boom" catch (err): (err /value string, err /kind string).
Box = Class (code): /code = code.
b = raise(Box(42)) catch (err): err /value /code .
c = (raise 9 catch (err): raise(err /value) .) catch (err): err /value .
(a, b, c)
```

is `((boom, Raise), 42, 9)`. A closure handler can re-`raise` from
inside. Two failures are never catchable: TUI cancellation
(`Cancelled`) and out-of-memory, so closing a session still unwinds
everything.

## 12. Files and paths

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

## 13. The filesystem and other processes

`Directory(path)` is a lazy directory. Its `entries` message is a
pipeline source of `FileInfo` records in filesystem order:

```grappa
files = Directory(".") entries |
  where((entry): entry /kind == "file".) |
  take(5) |
  collect
files extend relalg
files select("name", "size") say
```

Each `FileInfo` is a snapshot: `/name`, `/path` (the directory's own
bytes joined with the name — `Directory(".")` yields `"./f.txt"`),
`/kind` (`"file"`, `"directory"`, `"symlink"`, `"other"`, or `nil`),
`/size` (bytes, regular files only), and `/modified` (Unix seconds).
Unavailable metadata is `nil`. Enumeration skips `.` and `..`, copies
every name before advancing, and states the link itself, never its
target. `Directory("missing") entries | take(0) | count` is `0` —
nothing is opened until the first real pull.

Handle-relative access goes through the directory itself:

<!-- book: filesystem -->
```grappa
entry = Directory(".") stat("f.txt")
file = Directory(".") open("f.txt", "r")
first = file read(5)
```

`stat(name)` returns the same `FileInfo` shape (never following the
final symlink) and fails `could not stat directory entry` for a missing
name; `open(name, mode)` returns a `File` with the shared mode grammar.
Both open the directory only for the duration of the call — nothing is
retained between calls.

`Process` is the handle for an OS process, in two variants of one
value: `Process(pid)` observes a process, and a child a CLI receiver
started controls it ([§15](#15-running-commands)). The observer and the
invocation were always the same OS process, so both variants are the
same class, and `CommandInvocation` survives as an alias of `Process`:

<!-- book: filesystem -->
```grappa
live = Process(pid)
snap = live snapshot
(snap at "pid", snap at "name", snap at "state", snap at "parent")
```

`snapshot` reads `/proc/<pid>/stat` and returns a named table with
`pid`, `name` (the kernel's `comm`), `state`, `parent`, and `start` (the
kernel start identity, which the `Process` value captures as `/start`
for reuse detection). A pid that no longer exists fails `no such
process`; a reused pid fails `process pid was reused`. `/pid`, `/start`,
`snapshot`, and `Process all` work on both variants. A process you did
not start has no streams and no result: `/stdin`, `/stdout`, `/stderr`,
and `/result` read as `nil` on an observed process, and the actions
fail — `wait`, `cancel`, and `close` fail `process is not controlled`.
A controlled process
that has been reaped keeps `/result` — the record survives the child —
while its `snapshot` fails `no such process` like any dead pid.
Sending a control message to an observed process fails, and `catch`
recovers it:

```grappa
p = Process(1)
note = p wait catch (err): err /message.
note
```

prints `process is not controlled`.

`Process all`
is a lazy cursor of snapshot tables in ascending pid order, skipping
processes that vanish mid-walk:

```grappa
rows = Process all | take(50) | collect
rows extend relalg
rows select("pid", "name") say
```

## 14. Byte streams: lines and jsonLines

A `File` and a command's pipe endpoints share one incremental byte
interface, and two adapters decode it lazily:

<!-- book: filesystem -->
```grappa
file = File("log.txt", "r")
first_two = file lines | take(2) | collect
rows = File("events.jsonl", "r") jsonLines | collect
```

`lines` splits on LF, drops one trailing CR (CRLF), emits a final
unterminated line, and yields byte-accurate strings — invalid UTF-8
passes through untouched. `"\n"` alone is one empty line. `jsonLines`
decodes one JSON value per line — named tables, tuples, numbers,
strings, booleans, `nil` — using the same grammar the command pipeline's
encoder writes, so what one side writes the other reads. A malformed
line fails `invalid JSON in jsonLines at line N` (counting from 1); a
line over 8 MiB fails either adapter.

`csv` decodes comma-separated rows the same way: the first row is the
header, and every later row becomes a named table keyed by its fields.
A quoted field may contain commas, line breaks, and doubled quotes;
a short row fills missing columns with `nil` and extra fields are
ignored. An unterminated quoted field fails `malformed CSV at line N`.

<!-- book: filesystem -->
```grappa
rows = File("people.csv", "r") csv | collect
rows at 1 at "score"
```

The adapters **borrow** their parent handle. Closing the cursor early
discards its read-ahead but leaves the file open (wherever the adapter's
reads positioned it); an endpoint that reaches EOF follows the stream's
own close rules. On a command invocation:

```grappa
job = shell streaming printf("one\ntwo\n")
lines = job /stdout lines | take(2) | collect
result = job wait
```

`wait` still drains and reaps; `/stdin` answers `command stdin is
write-only`.

## 15. Running commands

`shell` is a built-in command receiver. Send it a program name and its
arguments:

<!-- book: filesystem -->
```grappa
shell ls -l my_folder
shell cat "report draft.txt"
shell cat(ARGV at 0)
```

Bare words are literal arguments; quotes keep spaces, empty strings,
`--`, and punctuation; parenthesized sends compute arguments. Arguments
that begin with `--` must be quoted too — a bare `--flag` parses as a
decrement on an unbound name and fails before the command runs. Known
Bash builtins (`cd`, `read`, `printf`, `test`, `[`, `true`, `false`) run
under `bash -c` so they follow Bash's own rules; anything on `PATH`, an
absolute or relative path, or a script runs directly with the exact
argv. A quoted name forces command dispatch: `shell "run" …` launches a
program named `run`.

A command send waits and returns a `CommandResult` with `/pid`,
`/exitCode`, `/signal`, `/stdout` and `/stderr`. The last two hold what was
captured. `shell` passes a program's output on to the terminal, so there they
are `nil`; ask for `"capture"`, as `tools` does below.

**`shell` is the lobby's default `CLI`.** `CLI(options=(stdout=…, stderr=…))`
makes an independent receiver with its own options and its own Bash
context; `extend systemCLI` gives it the command words. Both spell a
program two ways: as a message (`shell ls -l`, `tools cat "…"`), which
waits and answers a `CommandResult`, or as a `Command` value handed to
`start`, which answers a Process — the controlled variant
([§13](#13-the-filesystem-and-other-processes)) — you can stream from
and wait on. The object form is the only one that yields a controlled
process, so anything that needs the streams — or a pool — uses `start`:

<!-- book: many -->
```grappa
cli = CLI()
cli extend systemCLI
job = cli start(Command("sh", ("-c", "echo hi")))
(job /stdout lines | collect)
```

<!-- book: filesystem -->
```grappa
tools = CLI(options=(stdout="capture", stderr="capture"))
tools extend systemCLI
result = tools cat "report draft.txt"
if (result /exitCode == 0):
  result /stdout print
.
```

Per-command settings travel in a `Command` descriptor: `Command(program,
argv, options)`. Options include `cwd`, `env` (a value of `nil` removes
the variable), `stdin`/`stdout`/`stderr` (`"inherit"`, `"discard"`,
`"capture"`, a `File`, or `"lines"` for decoding), and `captureLimit`
(default 8 MiB). `cwd` accepts a string or a `Path`. A descriptor does not
take the stream settings of the `CLI` that runs it: give it its own.

**Receiver Bash context.** `cd`, `export`, `unset`, and `source` persist
per receiver — later commands on the same `CLI` see them, other
receivers do not, and the Grappa process's own state never changes:

<!-- book: filesystem -->
```grappa
tools cd "build"
tools export "FORMAT=wide"
listing = tools ls
```

A failing state command leaves the receiver unchanged and returns Bash's status. `exit` and `read` act on the context too: `shell exit` ends it — later commands start fresh — and `shell read name` reads one line from the receiver's stdin and exports `name`, so later commands see `$name`. Cancelling an invocation (`job cancel`, or closing a TUI) kills the whole process tree it started, so a background job left by a sourced script does not outlive the cancellation.

**Streaming.** Send `streaming` before a command to get a controlled
Process as soon as the child starts:

<!-- book: filesystem -->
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

`wait` closes stdin, drains, and reaps, returning the same
`CommandResult`. `job cancel` (or closing the TUI) closes pipes,
terminates, and reaps the child. A controlled process that nobody
references is stopped and reaped, as are any still running when the
script ends. `job /stdout lines` borrows the pipe
([§14](#14-byte-streams-lines-and-jsonlines)). `job /process` is the
job itself — the job **is** the process
([§13](#13-the-filesystem-and-other-processes)) — so a live snapshot
works while the child runs, and after `wait` the job keeps `/result`
while its `snapshot` fails `no such process`; the result keeps only
`/pid`, since its child is already reaped.

**Pipelines.** `shell pipe(command)` is a lazy source decoding the
command's output as it arrives — Git rows or `"lines"`, with
`requireSuccess=false` to consume rows from a failing command. To feed
one invocation, pass `input` with a `stdin` encoder: `"lines"` writes
each string with a trailing LF; `"jsonLines"` serializes each value,
including named tables and record fields.

## 16. Git status records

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
helpers defined later. A name the cup does not publish fails, and never
falls through to the lobby. The first load of a path fixes its kind for the
whole process; cyclic and missing loads use the classic diagnostics.

A cup may add messages to a built-in kind, as the `text` cup does with
`String trim`, and then the whole program has them. It cannot replace one
that the program or another cup added: the `load` fails (`text collides
with: String trim`) and takes back whatever the cup had added. To adapt a
cup, define your own message after the `load`. A bare `load` of your own
`.pn` file runs it as a part of the program, which may redefine anything.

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
[ZIG-CUPS.md](ZIG-CUPS.md), the authoring guide.

`load "stats"`, a name without `/`, looks in these places and takes the
first that answers:

1. `stats.cup`, then `stats.pn`, upward from the loading file and in the
   start folder;
2. `cups/` of each folder upward from the loading file, nearest first, then
   `cups/` of the start folder;
3. Grappa's home folder (`GRAPPA_HOME`, else found from where `grappa`
   is), with its sources in `cups/`, `ext/` and `core/cups/` and its compiled
   cups in `lib/`;
4. `cups/` in the user's data folder, `$XDG_DATA_HOME/grappa` or
   `~/.local/share/grappa`.

A `cups/` with a file `cups.lock` beside it, and the user's `cups/`, hold
installed cups: `stats.pn` or `stats.zig`, with its compiled `stats.cup`
beside it (`build-cup --shared` makes it). Any other `cups/` holds your own
`stats.cup` or `stats.pn`, and a `.zig` there is not used.

`grappa install` puts a cup into the `cups/` of a project, or with `--user`
into the user's, from a collection in a folder or a Git repository, or from a
single file, with what the cup loads:

```sh
grappa install --address ~/cups regex
grappa install tools/stats.pn
grappa install https://example.org/cups@v1#regex
```

It shows what it is going to do and asks. `cups.lock` records where each cup
came from and a checksum of it: commit that file, and `grappa install` alone
restores the cups. `grappa list`, `update` and `remove` do the rest. An
installed cup is not sandboxed: install only what you would run yourself.

For a cup of the home or an installed one, the compiled file is used while
its sources are unchanged, else the `.pn` source, which then behaves like a
compiled cup however it is loaded. A Zig source cannot be interpreted: an
older compiled cup is used with a warning, and a missing one is an error. A
standalone `build` compiles or links the source into the executable.

`grappa build --shared tool.pn -o tool` makes a small executable that uses
`libgrappa.so`, the runtime built once for each Grappa version. Every cup it
loads is then a library of its own in `grappa-cups/` beside it, compiled
again only when it changes; move the two together. `grappa build-cup
--shared` makes a single cup, from Grappa or Zig source, that uses the
runtime of whatever loads it. The language behaves the same as under
`build`.

A cup file may also be run directly, or checked on its own: a top-level
`export` there publishes nothing, but the file is pre-bound as a cup is, so
its functions can call helpers defined later either way. Put the script part
under `if Main:`. An `export` inside a function, or in an `eval` string, is
still an error. A bare `load` does not pre-bind.

## 18. The terminal UI

Run with `--tui`:

```sh
grappa run --tui app.pn
./compiled-app --tui
```

<!-- book: tui -->
```grappa
TUI show("Press a key")
TUI on (key):
  TUI show("Received " + key)
.
```

The main thread owns the terminal and redraws the latest view; one data
thread runs your script, objects, and callbacks. `TUI show` coalesces —
publish once per callback with the final view. `q`, Ctrl-C, and Ctrl-D
close the session before the handler ever sees them, as does `TUI close`;
every other key arrives in the handler as a whole UTF-8 string. `TUI
width` and `TUI height` report the current size (they fail with `TUI
requires --tui` headless). Resizes take effect during a session,
including while a command is blocked, and the terminal is restored after
quitting, an interrupt, an error, or a lost pty. The session enters
through `newterm`, so a `TERM` with no terminfo entry fails cleanly.
TUI cancellation is never catchable — closing always unwinds pipelines,
files, and children.

Headless execution is one thread, a TUI session exactly two; the data
thread closes owned sources and reaps children on exit.

**Named keys.** Function and navigation keys arrive by name instead of
being ignored: `up`, `down`, `left`, `right`, `home`, `end`, `pageup`,
`pagedown`, `insert`, `delete`, and `f1` onward. Enter, Tab, and Escape
stay their control-byte strings, and backspace is `\b`.

**Styled views.** `TUI view` publishes a frame of lines, where a line is a
string or a tuple of spans and a span is a string or a `(text=…, style=…)`
table:

<!-- book: tui -->
```grappa
TUI view(("heading", ("count: ", (text="42", style="bold"))))
```

A style is space-separated tokens — `bold`, `dim`, `underline`,
`reverse`, `standout`, one of the eight color names or `default`, and `on
<color>` for the background — resolved to terminal colors and attributes,
with plain text as the fallback on a colorless terminal. An unknown token
fails `unknown style token '…'`. `TUI show` keeps publishing unstyled
frames; either message replaces the whole view.

**Tables.** `TUI table` publishes a selectable table and makes it the
active view:

<!-- book: tui -->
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

`rows` is a tuple of rows, `columns` an optional bold header, and
`selected` the initial cursor. The UI thread owns the cursor: arrows,
page, home, and end move the highlight instantly — even while your script
is busy — and post `(select=index)` events; Enter posts
`(activate=index)`. Both reach the same `TUI on` handler as named
tables. Because a session shows one view, a table handler records the
event and re-publishes the table; a `TUI show` would replace it and end
the table.

## 19. Pitfalls

These bite everyone; the fixtures guard each one.

- **`(expr)` is always a tuple.** `(a == b)` is a one-element tuple —
  index it with `at 0`, and never use parens for grouping where a value
  is expected: `x = (1 + 2)` is the tuple `(3)`. Conditions and operator
  operands, those of `and` and `or` too, unwrap one-element tuples
  automatically; assignments do not. A tuple in a variable is always true,
  even `x = (false)`.
- **A spaced identifier chains; only literals are consumed as bare
  arguments.** `p is Path` sends `is` with *no* argument and then chains
  `Path`; write `p is(Path)`. Computed arguments need contiguous
  parentheses: `raise(value)`, not `raise value`.
- **A local after a message is not its argument.** `table at key` sends
  `at` with nothing and then sends `key` to the result, quietly giving
  `nil`; write `table at(key)`. `grappa check` warns about this where it can
  tell; it stays silent when the words may be for a program, or the name is
  also a field, method or builtin such as `name`.
- **A message that nothing answers fails only when it is sent**, so a
  misspelling can hide in a branch that seldom runs; and one sent to `nil`
  never fails. `grappa check` reports it before the run: `nothing answers
  'lenght'; did you mean 'length'?` It judges the name only, not the
  receiver, and stays quiet where it cannot see every definition (a compiled
  cup without its source, a computed `load`, `eval` or `def`) and about the
  words of a command.
- **`and`/`or` bind below assignment.** `x = a or b` assigns `a` and
  discards the rest. Use them in condition positions — `if (a or b):`
  — where the unwrap applies.
- **Path syntax (`/code`) does not read named-table fields.** `/field`
  reads record instances and object fields; tables need `at "key"` or
  `table("key")`.
- **`kind` reports `Number` for every number.** Compare against
  `Number`, not `Integer` or `Double`; `integer?` and `decimal?` test
  the payload if you need the split.
- **Statements after a block-closing `.` on the same line change the
  parse.** Keep block terminators on their own lines in source files.
- **Block bodies separate with newlines or commas; a lone `.` line is a
  parse error.** The dot terminates the statement it ends.
- **Collections compare by identity; strings by bytes.**
  `((1, 2) == (1, 2)) at 0` is `false`.
- **`at` and call syntax read collections; instances read with `/field`
  only.** `pair at "left"` fails on a class instance.
- **`at` on a string answers `nil` (classic); index characters with
  `s(i)`.** `"abcd" at 0` is `nil` and `"abcd"(0)` is `a`, in range or
  not, for every index.
- **The class keyword is `Class`; lowercase `class` is an ordinary
  name.** `Color = Class` defines a class, while `(class="x")` is a
  named table whose key is the string `class` — which is what HTML
  attributes need.
- **`slice` is inclusive on collections, end-exclusive on strings.**
  `(1, 2, 3, 4) slice(0, 2)` is `(1, 2, 3)`; `"abcd" slice(0, 2)` is `ab`.
  A reversed range is empty on a string (`"abc" slice(2, 1)` is `""`) and
  order-insensitive on a collection (`(1, 2, 3) slice(2, 1)` is `(2, 3)`).
- **`<=>` subtracts left from right.** `5 <=> 3` is `-2`, the reverse of
  the usual spaceship convention.
- **A bare `--flag` is a decrement on an unbound name** —
  `unknown assignment target`. Quote any command argument beginning with
  `--`. A `#` inside a quoted argument is an argument, not a comment:
  `shell echo "# not a comment"` passes it through.
- **`sort` is ascending**; pass `false` to reverse. Any other comparator
  — `sort(0)`, `sort(2)` — fails `sort: invalid cmp type`, as classic
  rejects it.
- **`cmp` and `<=>` are not aliases.** `1 cmp 2` is `-1` (the spaceship);
  `1 <=> 2` is `1` (the difference, right minus left).
- **`3 / 2` is `1`** — integer division. Operands, not a mode, decide:
  `7 / 2.0` is `3.5`.
- **Only integers fail on a zero divisor.** `1 / 0` is `division by zero`,
  but `1.0 / 0` is `inf` and `0.0 / 0.0` is a NaN that compares `false`
  to itself; guard decimal division yourself.
- **Verify probe results on both a file and `-e`, in both execution
  modes.** Single-spelling conclusions are the classic source of false
  alarms.

## 20. Quick reference

Operators, by binding strength (tightest first):

| Operators | Notes |
| --- | --- |
| `.`, `/field`, `field(args)`, `[i]` | message, path, call, index |
| unary `-`, `not`, `**` | negation, boolean not, power |
| `*`, `/`, `%` | `3 / 2` is `1`; a decimal operand makes decimal |
| `+`, `-` | strings concatenate with `+` |
| `|>` | integer bitwise OR |
| `<`, `<=`, `>`, `>=`, `==`, `!=`, `<=>` | comparison; `5 <=> 3` is `-2` (right minus left) |
| `and`, `or` | short-circuit; **bind below `=`** |
| `\|` | object pipeline (below comparisons, above `=`) |
| `catch` | failure recovery, binds tighter than `=` |
| `=`, `+=`, `++`, `--` | assignment (rightmost bindings last) |

Builtins by receiver (all take call form unless noted):

- **anywhere**: `print`, `say`, `string`, `inspect`, `kind`, `is`, `vtable`,
  `clone`, `extend`, `def`
- **collections**: `length`, `at`, `put`, `push`, `pop`, `remove`,
  `delete`, `first`, `last`, `slice`, `reverse`, `join(sep)`, `each`,
  `map`, `filter`, `sort`, `count`, `keys`, `values`, `empty`. `delete`
  on a table answers `nil` and mutates; on a tuple it answers the
  trimmed tuple.
- **strings**: everything collections do, plus `pour`, `ord`, `chr`, `number`,
  `integer`, `decimal`, `sqrt`, `abs`, `times`, `to`, `step`, `eval`.
  `at` answers `nil` on a string — index characters with `s(i)`.
- **numbers and strings**: `cmp(other)` is the spaceship — `-1`, `0`, or
  `1` — while `<=>` stays the numeric difference (right minus left);
  `sort` accepts only a boolean comparator.
- **lobby only**: `read` (stdin), `raise`, `items`, `load`, `list`,
  `table`, and `here`, which always fails: Grappa has no continuations
- **`TUI`**: `show`, `view`, `table`, `on`, `width`, `height`, `close`
- **classes**: `Class` is the kind; a class answers `is(Class)`,
  `is(VTable)`, `name`, `meta`, `def`
- **`Path`**: `name`, `parent`, `join(other)`, `normalize`, `resolve`
- **`Directory`**: `entries`, `stat(name)`, `open(name, mode)`
- **`Process`**: `/pid`, `/start`, `snapshot`; on a controlled child
  also `/stdin`, `/stdout`, `/stderr`, `wait`, `cancel`, `close`,
  `/result` — on an observed process those fields read as `nil` and
  those actions fail `process is not controlled`; the class answers
  `all`. `CommandInvocation` is an alias of `Process` —
  `x is(CommandInvocation)` is true for both variants
- **byte sources** (`File`, command outputs): `read(n)`, `write(v)`,
  `close`, `lines`, `jsonLines`, `csv`; files add `print`
- **`File`**: constructors take `(path, mode)`
- **cursors**: `close`, `/result` on command cursors
- **CLI receivers** (`shell` is the lobby's default `CLI`): `run`,
  `start`, `pipe`, `streaming`, `argv`, plus every command name
- **`ProcessPool(n)`**: a pool of controlled processes;
  `spawn(process)`, `next(timeout)`, `drain`, `running`;
  `CommandPool` is an alias for the same class

Failure strings worth memorizing: `could not open file`, `file is
closed`, `could not open directory`, `could not stat directory entry`,
`no such process`, `process pid was reused`, `process is not
controlled`, `invalid JSON in jsonLines at line N`, `line exceeds the
byte stream buffer limit`, and the language's own diagnostics like
`division by zero`.

That's the language. `tests/compatibility.py` holds this book's
executable form.
