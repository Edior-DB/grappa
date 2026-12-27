# Grappa built-in TUI plan

Ship a `TUI` module with the Zig runtime. Use the BeOS and Haiku model of a UI loop that owns its views and receives messages. Grappa uses one UI loop for the entire terminal session and one data thread to run the script in either execution mode. The TUI library and runtime manage both roles. Headless scripts run on one thread. [BeOS message loops and handlers](https://www.haiku-os.org/legacy-docs/programming_the_be_operating_system.pdf#page=17) [Haiku messaging model](https://www.haiku-os.org/files/programming_with_haiku/Programming_with_Haiku_Lesson_19.pdf#page=2)

## Thread ownership

| Thread | Owns |
| --- | --- |
| UI | The main thread owns terminal input, raw mode and screen restoration, resize handling, focus, widget state, layout, and drawing for all views. |
| Data | The second thread owns script execution, Grappa objects, application state, event callbacks, I/O adapters, and object pipelines. |

Choose TUI mode before running the script. The main thread runs the UI loop and starts one data thread. The main thread runs the script in headless mode. Each session can display multiple views. Thread creation is internal to the built-in TUI. Keep garbage collection, timers, pipelines, and adapters within the existing thread roles. Audit terminal and I/O dependencies for background workers.

## Threading invariant (normative)

The two-thread session is a hard invariant of the TUI design, adapted from the BeOS/Haiku looper model as a single UI looper for all views plus a single data thread (not a looper thread per window):

- **Headless: exactly one thread.** Outside a TUI session — interpreter, native executables, and all runtime machinery (GC, pipelines, CLI) — execution is single-threaded on the calling thread. `Context` is not thread-safe and must never be touched from more than one thread.
- **TUI session: exactly two threads.** The main (UI) thread owns terminal input, raw mode, drawing, resize, and restoration. One data thread, spawned by the session, owns script execution, Grappa objects, the GC, event callbacks, I/O adapters, and pipelines. The thread returns to one after shutdown (the data thread is joined); a startup failure spawns no thread at all.
- **Boundary.** Only copied snapshots (data → UI) and copied key/event values (UI → data) cross between the threads. No live Grappa objects, closures, or cursors reach the UI thread, and no curses calls or screen state are touched off the UI thread. Signal handlers only set atomic flags; all work happens on the two threads. Supporting processes (CLI children, the separate `run-native` compiler invocation, which exits before the script process starts) are processes, not session threads, and do not count against this invariant.
- **No new threads.** Nothing in the runtime, a future terminal backend, library views/widgets, or extension modules may create additional threads in either mode. Backend candidates that spawn their own input or worker threads (for example libvaxis's standard `Loop.start()`) are disqualified unless driven entirely from the existing UI thread. Widget *rendering* belongs to the UI thread; widget *model* state remains script-side on the data thread, published as snapshots.

Any change that alters the thread count in headless mode or during a live session fails acceptance check 1 below, regardless of other behavior.

## Terminal backend

The TUI renders through wide-character `ncursesw`. It owns keyboard input, resize handling, window drawing, and screen updates. `src/ncurses.zig` declares the small C surface with `extern` functions and variables, so neither build needs header translation or `pkg-config --cflags`. Both the interpreter and generated native builds link `-lncursesw -ltinfo`, the `pkg-config --libs ncursesw` result recorded in the Makefile and in the `zig build-exe` arguments in `src/main.zig`. [Current terminal implementation](../src/terminal.zig) [ncurses bindings](../src/ncurses.zig) [Zig C translation](https://ziglang.org/documentation/0.17.0/#C-Translation-CLI) [ncurses manual](https://invisible-island.net/ncurses/man/ncurses.3x.html)

Keep every curses call and all screen and window state on the UI thread, from initialization and input through redraw and terminal restoration. Initialize the locale before starting the script thread. Service the UI mailbox and close signal alongside terminal input using nonblocking reads or bounded waits. The data thread continues to exchange copied view snapshots and event values through the existing session boundary. The standard wide-character build fits this single-owner design. [ncurses threading and state](https://invisible-island.net/ncurses/man/curs_threads.3x.html)

Implemented in the current backend:

- **Startup.** `setlocale(LC_ALL, "")` runs before curses starts and before the data thread starts, so curses and script I/O share UTF-8. The non-tty path returns `NotATerminal` before any curses call. The session enters through `newterm(NULL, stdout, stdin)` ([tui-views.md](tui-views.md) §5), so an unknown `TERM` also fails with `NotATerminal` instead of aborting inside `initscr`; the screen is released with `delscreen` after `endwin`.
- **UI loop.** `noecho`, `raw`, `keypad(true)`, `timeout(25)`, and `curs_set(0)` configure the session. The loop polls `get_wch` with a bounded wait, then redraws when the published generation or busy flag changes. Each frame clears the screen, decodes the snapshot to `wchar_t`, and writes rows with `mvwaddwstr`; the busy/status line follows the content. `raw` matches the previous `cfmakeraw` behavior, so Ctrl-C arrives as byte 3. `get_wch` reports both timeouts and hangup as `ERR`, so a `poll` checks for `POLLHUP`/`POLLERR` and ends a session whose pty disappeared.
- **Keys.** `q`, byte 3 (Ctrl-C), and byte 4 (Ctrl-D) stop the session. Other wide characters are UTF-8 encoded and queued as one short string per key in the bounded 64-entry queue; `waitKey` returns those bytes and `TUI on` receives the whole string. The data thread still copies the value before the next poll.
- **Resize.** `KEY_RESIZE` and a `TIOCGWINSZ` check on every iteration refresh the `rows`/`columns` atomics and repaint the screen, so `TUI width`/`TUI height` follow the pty even when no `SIGWINCH` reached curses.
- **Restoration.** `endwin` runs from a defer on every exit path, including interrupts and startup failures. The session also emits `\x1b[?1049h\x1b[?25l` after `initscr` and `\x1b[?25h\x1b[?1049l` before `endwin`, keeping alternate-screen restoration ahead of any diagnostic that `main()` prints afterwards. An external SIGINT still maps to `error.Interrupted` and exit status 130.

Still open: nothing in this milestone set — function-key naming, colors and attributes, and selectable list/table views landed on 15 Dec 2026 as [the library views specification](tui-views.md); `wcwidth` supplies the display width for layout. Later candidates remain multiple simultaneous views, mouse events, scrolling buffers, and richer palettes (tui-views.md §8).

Evaluate libvaxis as a Zig-native alternative for grapheme-aware rendering. Its current package declares Zig 0.17 support, and its standard `Loop.start()` starts an input worker. A candidate integration must use a lower-level input path driven by the existing UI thread and demonstrate that its I/O backend preserves the thread count. The standard Notcurses input layer starts its own thread, which would exceed the two-thread session model. [libvaxis rendering example](https://github.com/rockorager/libvaxis#readme) [libvaxis version requirement](https://github.com/rockorager/libvaxis/blob/main/build.zig.zon) [libvaxis input loop](https://github.com/rockorager/libvaxis/blob/main/src/Loop.zig) [Notcurses input implementation](https://notcurses.com/html/in_8c_source.html#l02646)

## Messages and responsiveness

- **UI to data.** Post key actions, commands, selection changes, resize events, and close requests. Send stable IDs that the data thread resolves against its own model.
- **Data to UI.** Post copied view snapshots or updates identified by widget ID. Retain live Grappa objects, closures, and cursors on the data thread. The UI renders without invoking script callbacks. The first styled snapshot keeps the same boundary but upgrades the payload: instead of one flat byte buffer, a versioned view model of lines made of `(text, style)` spans — style names resolved to color pairs and attributes on the UI thread, with the plain-text path remaining the fallback when `has_colors` or terminfo says no. `TUI show` stays the plain entry point; a `TUI view(...)` send opts into spans.
- **Queue behavior.** Use bounded mailboxes and asynchronous wakeups. Preserve command order. Coalesce superseded redraws and resize events. Give close and cancellation signals a path through a full queue. Apply backpressure at runtime scheduling points that can still service data-side events.
- **Scheduling.** Emit cooperative checks at suitable compiled loop and call boundaries. Check cancellation between pipeline pulls and in cancellable I/O. The UI can read input, resize, and redraw while script callbacks wait to run. Report long native calls as busy work and test interactive latency under representative allocation load.
- **Terminal ownership.** Route on-screen status, logging, and errors through view updates. Explicitly redirected file or process streams remain available to scripts.

## Built-in library and lifecycle

Start with a session entry point, a text view, a selectable list or table, and a status line. Model events and handlers as ordinary Grappa values and compiled callables. When object pipelines are available, add a TUI sink that sends selected display fields and stable IDs. A selection event invokes a script action on the data thread. [Compiler and pipeline plan](compiler-and-pipelines.md)

Validate terminal availability before entering raw mode. On normal exit, an error, or a handled interrupt, post shutdown and wake both loops. The data thread cancels script work and closes owned sources and child processes. The main thread restores the terminal and joins the data thread after it exits. Terminal restoration can proceed while a native call returns to its cancellation point.

## Acceptance checks

1. Verify one OS thread in headless mode, exactly two during a live TUI session, and one after shutdown. Include runtime initialization, allocation, and repeated sessions.
2. Verify thread identity for all terminal operations and script callbacks. Route a selection into a compiled callable and return a display update.
3. Resize, navigate, and cancel while the data thread processes a long-running source. Verify queue bounds, event ordering, and responsiveness.
4. Verify terminal restoration after normal exit, an error, and a handled interrupt. Exercise shutdown with a full queue and startup without a terminal.
5. Build both execution modes with the selected backend. Test wide-character text and keyboard input, resize during a blocked command, and redraw and shutdown under a busy pipeline. Verify the one-to-two-to-one thread lifecycle with the library active and confirm terminal restoration after backend startup errors as well as normal shutdown.

The Linux Zig probe verified the one-to-two-to-one thread lifecycle and a message round trip with native closure execution on the data thread. The ncursesw backend now exercises wide-character rendering and key input, resize while a command blocks, cancellable command I/O, and terminal restoration after quit, interrupt, error, startup failure, and a pty hangup in both execution modes. The library views — named key events, styled spans with colors, a selectable table with a UI-owned cursor, and the `newterm` startup — landed per [tui-views.md](tui-views.md). [Zig probe](../probes/README.md) [Current TUI usage](../README.md#built-in-terminal-ui)
