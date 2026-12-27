---
title: "Object pipelines"
slug: "object-pipelines"
order: 8
layout: default

---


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

