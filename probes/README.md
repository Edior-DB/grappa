# Zig native execution probe

The Linux probe builds a Zig executable with a native closure function and a shared mutable capture. It also exercises the main-thread UI and one-data-thread topology using a request and reply over pipes. It checks OS thread counts before startup, during the active handoff, and after joining the data thread. [Probe source](native_runtime.zig)

Run from the repository root with Zig installed.

```sh
probe_dir=$(mktemp -d)
zig build-exe probes/native_runtime.zig -lc \
    --cache-dir "$probe_dir/cache" --global-cache-dir "$probe_dir/global" \
    -femit-bin="$probe_dir/native_runtime"
"$probe_dir/native_runtime"
```

Expected output

```text
closure=(9, 12, 12) headless=1 active=2 stopped=1 roundTrip=true
```

The equivalent fixture for the original Potion interpreter is below.

```potion
n = 7
add = (x): n = n + x.
(add(2), add(3), n)
```

# Async fiber scheduler probe

`async_fiber_runtime.zig` is the Stage 0 evidence for
`plans/fibers-async.md` (26 Dec 2026): a single-threaded fiber scheduler
over the raw `std.Io.fiber.contextSwitch`, the shape the plan's gate
selects because `std.Io.Uring` does not compile on Zig 0.17.1. It starts
64 fibers on guarded 16 MiB stacks, parks each three times on a timer,
resumes a cancelled fiber, wakes a fiber waiting on another, and runs a
deep recursion on a fiber's own stack, reading the OS thread count at
every sample. [Probe source](async_fiber_runtime.zig)

Run from the repository root with Zig installed, in the project's build
mode.

```sh
probe_dir=$(mktemp -d)
zig build-exe probes/async_fiber_runtime.zig -lc -O ReleaseSafe \
    --cache-dir "$probe_dir/cache" --global-cache-dir "$probe_dir/global" \
    -femit-bin="$probe_dir/async_fiber_runtime"
"$probe_dir/async_fiber_runtime"
```

Expected output. The first line is the verdict and must appear as given;
the detail lines are measurements that vary with machine and load.

```text
fibers=64 slices=3 ok=true cancelled=true waiter=true threads=1 PROBE OK
detail: threads=1 vmSize=3MB rss=1MB
detail: threads=1 vmSize=1027MB rss=1MB
detail: threads=1 vmSize=3MB rss=2MB
detail: threads=1 vmSize=3MB rss=2MB
detail: elapsed_ms=15 ticks=6
```
