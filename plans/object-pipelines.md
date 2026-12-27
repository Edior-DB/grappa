# Object pipelines for Grappa

Build an ordered, pull-based pipeline over the Zig runtime's existing `Value`. Each downstream stage receives the actual object and uses normal Grappa messages and field access. The sink determines whether to keep the resulting values, display them, or encode them for a file or another process. [Pipeline research](../research/pipeline-semantics.md) [PowerShell pipeline documentation](https://learn.microsoft.com/en-us/powershell/module/microsoft.powershell.core/about/about_pipelines)

The interpreter and native compiler support the core stages, a Linux directory source, and lazy CLI cursors. CLI cursors decode Git status rows or raw command lines as they arrive and can encode upstream objects into command stdin. [Current pipeline usage](../README.md#object-pipelines) [Commands in object pipelines](../README.md#commands-in-object-pipelines)

## Source and syntax

Use infix `|` between pipeline stages and allow a continuation newline after it. Parse chains left to right, binding above assignment and below comparison. Give each stage its own source span.

Use `|>` for integer bitwise OR, with the precedence of the old infix bitwise `|`. The lexer reads `|>` as one token. Prefix grouping uses `| ... .`, and `(required=N|optional=N)` uses `|` as the optional parameter separator.

An example using the directory source and ordinary Grappa block arguments:

```grappa
big = Directory(".") entries |
  where((entry): entry /kind == "file" and entry /size != nil and entry /size >= 10000.) |
  take(10) |
  collect

big extend relalg
big select("name", "size") say
```

A cursor source such as `Directory entries` supplies its elements. An ordinary value, including a tuple or table, enters the pipeline as one item. Use `items(values)` for explicit tuple expansion. A `map` block receives one object in its first parameter and emits one result. `where` passes through the original reference when its block returns a true value. `flatmap` explicitly expands a cursor returned by the block. There is no automatic conversion to text or dispatch by field name. A `nil` result travels as a value.

## Runtime contract

- A cursor has a tagged pull result for item and end, plus a failure path, and a close operation that is safe to call once or repeatedly. The sink pulls serially on the script thread. Delay resource acquisition until input is demanded, so `take(0)` acquires nothing.
- Prepare stage arguments once, left to right. Ordinary lexical closures retain their captured state across pulls. Keep the cursor's buffered values and closures visible to the existing garbage collector. Retain only the active child cursor in `flatmap`.
- Close upstream on EOF, downstream failure, explicit truncation, or cancellation. `take(n)` stops after the nth item without requesting item n+1. Check cancellation between pulls and during host I/O waits. Keep diagnostics and progress apart from the object stream, and report failures with the stage's source location.
- The core stages are `items`, `where`, `map`, `flatmap`, `take`, `collect`, and a streaming `count`. Add explicit line and JSON encoding and a terminal sink that displays objects or projections and copies display data to the UI thread. [TUI ownership](tui.md)
- `collect` returns a tuple retaining the emitted values. Use `extend relalg` on a collected tuple of uniformly named rows to run materialized relational operations. Push selection and projection into streaming stages when they can work one row at a time. Joins, grouping, and deduplication may retain input-dependent state and should expose their materialization behavior. [Relational mixin](../README.md#relational-algebra)

## External commands

The OS-specific `CLI` mixin starts each command from a `Command` descriptor. `shell pipe(command)` creates a lazy decoded source. A `flatmap` block can build a descriptor and return one command cursor per input object. `shell pipe(command, input=source, stdin="jsonLines", stdout="lines")` feeds an upstream stream to one invocation. [CLI command adapters](cli.md#arguments-and-output)

The Bash compatibility milestone extends the `shell COMMAND ARG …` form to more executable names, Bash builtins, and functions in the receiver's Bash context. A Bash byte pipeline runs inside Bash source passed to `shell bash -c` or a Bash script. Grappa decodes that invocation's stdout at the CLI boundary before it enters an object pipeline. A Bash command using a Grappa cursor as stdin receives bytes from the selected encoder. [Bash command compatibility](cli.md#bash-command-compatibility)

The cursor decodes stdout through the selected line codec or a versioned command adapter. It captures stderr separately by default. At EOF it stores a `CommandResult`, and `requireSuccess` controls whether a nonzero exit fails the sink. Conversion errors identify the command and the byte offset or input item. Closing a stage propagates upstream and stops and reaps an active child. [CLI mixin plan](cli.md) [Shell objects plan](shell-objects.md#os-processes-and-streams)

## Implementation and acceptance

1. Add a syntax node and a shared Zig cursor protocol. Implement the in-memory stages in the interpreter, then lower the same node to calls into that runtime for the optional native compiler.
2. Verify precedence, multiline parsing, the distinction between infix `|`, bitwise `|>`, prefix grouping, and optional parameters. Verify exact source diagnostics, live object identity, stable order, one `nil` item versus empty input, and preservation of nested tuples. Use an instrumented source to check zero opens with `take(0)`, exactly three pulls for `take(3)`, and close on EOF, downstream failure, and early stop.
3. Run a directory-to-record pipeline and a CLI-to-decoded-record pipeline through both execution modes. Confirm that `collect` results can adopt `relalg` and that an object still supports its own methods after passing through a stage.
4. With a large generated source, compare streaming sinks and `collect` for first-item latency and retained live objects. Verify a single runtime thread headless and exactly two during a TUI session.
