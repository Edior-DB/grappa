---
title: "Running commands"
slug: "running-commands"
order: 12
layout: default

---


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
`/exitCode`, `/signal`, and captured `/stdout` and `/stderr`:

**`shell` is the lobby's default `CLI`.** `CLI(options=(stdout=…, stderr=…))`
makes an independent receiver with its own options and its own Bash
context; `extend systemCLI` gives it the command words. Both spell a
program two ways: as a message (`shell ls -l`, `tools cat "…"`), which
waits and answers a `CommandResult`, or as a `Command` value handed to
`start`, which answers a Process — the controlled variant
([§13](the-filesystem-and-other-processes.html)) — you can stream from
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
(default 8 MiB). `cwd` accepts a string or a `Path`.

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
terminates, and reaps the child. `job /stdout lines` borrows the pipe
([§14](the-filesystem-and-other-processes.html#14-byte-streams-lines-and-jsonlines)). `job /process` is the
job itself — the job **is** the process
([§13](the-filesystem-and-other-processes.html)) — so a live snapshot
works while the child runs, and after `wait` the job keeps `/result`
while its `snapshot` fails `no such process`; the result keeps only
`/pid`, since its child is already reaped.

**Pipelines.** `shell pipe(command)` is a lazy source decoding the
command's output as it arrives — Git rows or `"lines"`, with
`requireSuccess=false` to consume rows from a failing command. To feed
one invocation, pass `input` with a `stdin` encoder: `"lines"` writes
each string with a trailing LF; `"jsonLines"` serializes each value,
including named tables and record fields.

The full plan, including the versioned-adapter model, is
[plans/cli.md](https://github.com/Edior-DB/grappa/blob/master/plans/cli.md).

