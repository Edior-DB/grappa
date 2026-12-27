# Zig interpreter, native compiler, and TUI

Grappa interprets classic Potion source by evaluating its syntax tree in Zig. The optional native backend emits Zig and builds an executable ahead of time. Both modes share the runtime and terminal UI. The separate `potion.d` track uses Saga for checked record and mixin composition. [Scripting usage](../README.md) [Potion in D backend plan](../../potion.d/plans/saga-pattern-backend.md)

## Compatibility and native execution

The classic Potion implementations already provide a grammar, AST, and source-level test suite. Their observable behavior provides a reference for the Zig compiler. The main compatibility work is source-order binding, shared captured locals, message receivers, object paths, and argument order. A direct compiler can represent control flow as native branches and compile function bodies that use runtime dispatch for dynamic object operations. [Original AST and compiler](~/sources/potion/potion/core/compile.c:1046) [C++ rewrite](~/sources/potion/potion-working/README.md) [Frontend compatibility evidence](../research/potion-frontend.md)

Using Zig 0.17.0 on Linux x86-64, `zig build-exe` produced a native ELF executable from the hand-written form of a generated closure. Both the probe and original Potion returned `(9, 12, 12)` for the equivalent shared-capture example. The compiler now generates native function bodies and closure environments from Potion source. Its tests compile and execute scripts that exercise mutable captures, classes, metaclasses, dispatch, and collection operations. [Closure probe and Potion fixture](../probes/README.md) [Compatibility tests](../tests/compatibility.py)

The interpreter and original Potion at `4add461` both exited successfully and produced byte-for-byte identical standard output for 88 of 89 fixtures. The earlier native run had the same result. `tables/slice.pn` differs in the order that the same table entries are printed because the Zig runtime uses insertion order. Both comparisons excluded two continuation fixtures and three fixtures for native extensions. [Original Potion fixtures](../../potion/test)

## Terminal UI

Use a single UI looper on the main thread and one data thread running the script. This adopts the BeOS and Haiku message-driven ownership model. Within the scripting runtime, opening the TUI is the sole feature that creates another thread. Callbacks run on the data thread and headless scripts run on the main thread. [TUI plan](../plans/tui.md) [BeOS message loops and handlers](https://www.haiku-os.org/legacy-docs/programming_the_be_operating_system.pdf#page=17)

The Zig probe exchanged an event and update with the data thread and counted one OS thread at startup, two while both roles were active, and one after join. The built-in TUI now renders a text view through a bounded event queue and copied screen snapshots. Its pseudo-terminal tests check key dispatch, OS thread counts, and restoration after a normal close, script error, or handled interrupt. [Zig probe source](../probes/native_runtime.zig) [Compatibility tests](../tests/compatibility.py)

## Scope of the first implementation

The interpreter evaluates computed source strings and loads local `.pn` modules at runtime. Native executables support literal source imports and literal string evaluation. Open compatibility work includes continuations, native extension modules, and library behavior. Infix `|` now carries live Potion values through pull-based stages in both execution modes, including from Linux directory enumeration. The remaining pipeline design includes command and terminal sinks. The Saga relational-action and pattern experiments inform the independent `potion.d` plan. [Usage and compatibility](../README.md) [Pipeline research](../research/pipeline-semantics.md) [Earlier D and Saga study](../../potion.d/research/saga-backend/earlier-scripting-study.md)
