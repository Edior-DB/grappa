# Grappa compiler and pipeline plan

Implement the interpreter, optional native compiler, and shared runtime in Zig. Preserve the source language and dynamic object behavior of the existing classic Potion implementations. Use the original C implementation as the compatibility reference and the C++ rewrite as a second front-end reference. The interpreter evaluates source syntax trees directly. Native compilation is available through explicit commands. [Original grammar](~/sources/potion/potion/core/syntax.y:61) [C++ rewrite](../../potion-working/README.md)

The interpreter resolves local variables before execution, then evaluates AST nodes using shared runtime operations for dynamic values, garbage collection, and method dispatch. Closures keep the syntax tree for their bodies and the environment that owns their captured variables. Interpreted `eval` and `.pn` loading parse source at runtime. [Interpreter usage](../README.md)

## Compiler architecture

1. Parse source into a source-located AST in Zig. Port the observable language rules for source-order lexical resolution, message chains, implicit and explicit receivers, slash paths, tuples, assignments, and query sends. Annotate name binding and control flow before lowering. [Frontend compatibility evidence](../research/potion-frontend.md)
2. Lower AST functions to native control flow and explicit closure environments. Captured mutable locals share cells. Generated functions call runtime helpers for tagged values, messages, classes and object slots, named or optional arguments, and errors. Preserve operand order and the original meaning of short-circuit operations.
3. Emit Zig as the first native backend. The generated functions link with the Zig runtime and compile through `zig build-exe`. An optional script launcher can compile into a temporary or cached executable, then start that executable. The running program invokes compiled functions and runtime helpers directly. [Zig executable compilation](https://ziglang.org/intro/overview/) [Native runtime probe](../probes/README.md)
4. Grow compatibility from the original test corpus. Start with numbers, strings, tuples, tables, mutable captures, calls, message dispatch, and class and path behavior. Verify source locations on failures. AOT handles literal source imports and literal `eval`. Continuations need a separate design.

The early runtime can use stable heap object references and explicit roots for live values across allocation. Keep lifetime and garbage collection single-threaded on the thread running the script. Settle the final collection strategy through long-running closure, container, and TUI workloads. [Original runtime and collector](~/sources/potion/potion/core/gc.c:636)

## Object pipelines

Both execution modes use the pull-based infix `|` operator, explicit collection expansion, and shared cursor cleanup. The Zig runtime's `relalg` mixin operates on materialized record objects and tuples. The D track uses checked schemas and describes Saga-backed composition. [Object pipeline plan](object-pipelines.md) [Relational mixin](../README.md#relational-algebra) [Potion in D backend plan](../../potion.d/plans/saga-pattern-backend.md)

## Thread boundary and acceptance

Headless programs run on one thread. The built-in terminal UI is the scripting runtime's sole multithreaded mode. Its main thread owns terminal state and presentation. One data thread executes the script and will own its pipelines. The TUI library and shared runtime manage both loops and their message queues. [Built-in TUI plan](tui.md)

Prove the backend first by compiling a captured-local script and comparing the native result against original Potion. Add a class and message fixture and check closure aliasing, named arguments, and errors. Run the same compiled runtime with a terminal view that displays rows from an object source. Verify object identity within the data loop, bounded pulls during streaming, terminal restoration, and one-to-two-to-one OS thread counts.
