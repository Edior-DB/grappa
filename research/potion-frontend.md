# Potion source semantics and direct evaluation

The legacy compatibility findings apply to the Zig compiler. The direct AST interpreter and Saga suggestions below describe the earlier combined proposal.

The pipeline syntax examples describe an earlier proposal. The current Zig plan assigns infix `|` to pipelines and `|>` to bitwise OR. [Current operator plan](../plans/object-pipelines.md#source-and-syntax)

## Which original semantics matter?

### Takeaway

The original already builds a reified source tree. A direct interpreter can preserve its language shape, but several decisions about name resolution, short circuiting, constructors and calls currently live in the bytecode compiler and must move into the frontend and evaluator.

### Cited Findings

- The PEG builds `AST_CODE` from statements and `AST_EXPR` from an initial expression followed by left-to-right calls. A call carries a selector, an argument value or list, and possibly a block. Paths use `/name`, optional queries use `?name`, closures use an optional parameter list and a `: ... .` block, and `(...)` is parsed as a list, including singleton lists. Old source nodes include source location information and are themselves reified. [Grammar](~/sources/potion/potion/core/syntax.y:61) [Calls, closures, and names](~/sources/potion/potion/core/syntax.y:133) [Source node](~/sources/potion/potion/core/potion.h:433) [Source methods](~/sources/potion/potion/core/ast.c:157)
- Tree order alone is insufficient to resolve names. When the first segment of a chain is a plain message, the original compiler first searches there for a local or upvalue. An unresolved leading selector is sent to `self`; later selectors are sent to the previous result. On assignment, a leading ASCII uppercase name denotes a global, a bare lowercase name refers to an existing capture or adds a local, and a receiver-qualified assignment defines a method. Path setters are separate and guard instance field slots. Tested original examples confirmed that a prior outer binding is captured by reference and a later-defined lowercase local is not visible retroactively to the closure. [Outer name lookup](~/sources/potion/potion/core/compile.c:210) [Assignments](~/sources/potion/potion/core/compile.c:423) [Message lowering](~/sources/potion/potion/core/compile.c:761) [Shared cells](~/sources/potion/potion/core/vm.c:906)
- Original message lookup walks class and parent vtables. Lookup, zero-signature automatic invocation, and call are distinct operations. Explicit named arguments use the closure signature, class calls allocate a receiver and dispatch to its constructor, and ordinary non-closure objects can expose default `call` and `callset` behavior. [Lookup and message](~/sources/potion/potion/core/objmodel.c:403) [Default call slots](~/sources/potion/potion/core/objmodel.c:225) [VM call and argument routing](~/sources/potion/potion/core/vm.c:783)
- Class syntax is a special message in the compiler. The original discovers constructor paths, appends a synthetic `self` expression, and inherits fields and the parent constructor where appropriate. Defining instance methods after the class exists is normal in the fixtures. Compatibility can preserve class syntax through named constructor and method registrations while supporting pattern-based selection underneath. [Class compiler](~/sources/potion/potion/core/compile.c:638) [Class inheritance](~/sources/potion/potion/core/objmodel.c:252) [Constructor and method fixture](~/sources/potion/potion/test/classes/def.pn:1) [Inherited constructor fixture](~/sources/potion/potion/test/classes/sub.pn:1)
- Parenthesized literals may be tuples or tables. The original starts with a tuple and treats an assignment inside the literal as a key-value item. Bare identifier keys become string constants, while other key expressions are evaluated. `SETTABLE` goes through a table cast that preserves prior positional items as integer keys. A new literal AST should distinguish entries from lexical assignment and call arguments. [List lowering](~/sources/potion/potion/core/compile.c:882) [Table cast](~/sources/potion/potion/core/table.c:47) [Mixed-key fixture](~/sources/potion/potion/test/tables/mixedkeys.pn:1)
- `and` and `or` return operand values and skip an unneeded RHS. Only `false` and `nil` are falsey in original Potion, so integer zero is truthy. `if/elsif/else`, loops, `return`, `break`, and `continue` are compiler-recognized forms in message-shaped nodes. [Logical lowering](~/sources/potion/potion/core/compile.c:589) [Truth test](~/sources/potion/potion/core/potion.h:164) [Conditional lowering](~/sources/potion/potion/core/compile.c:605) [Loops and exits](~/sources/potion/potion/core/compile.c:707)
- Single pipe already serves three syntactic roles. Infix `|` is parsed in the bitwise precedence band, prefix `| ... .` groups expressions, and signatures use `|` for optional arguments. The current original compiler has no ordinary infix `AST_PIPE` lowering, though signature lowering recognizes that AST form. Built from local `4add461`, `potion -B -V -I -e '1 | 2'` showed an `AST_PIPE` expression but only `return 0` in bytecode and printed `Lobby`. The same executable printed `3` for `| 1 + 2 .`, `(3)` for `(1 + 2)`, `42` for `false or 42`, `5` for `0 and 5`, and rejected `1 |> 2`. [Bitwise grammar](~/sources/potion/potion/core/syntax.y:104) [Grouping tokens](~/sources/potion/potion/core/syntax.y:221) [Signature lowering](~/sources/potion/potion/core/compile.c:975) [Original operator dispatch](~/sources/potion/potion/core/compile.c:558)
- Original `here` and invocation of the returned continuation save and restore the native stack and selected registers. The fixture resumes the same captured continuation more than once. This is a stronger compatibility requirement than ending a loop or pulling the next item from a stream. [Continuation capture](~/sources/potion/potion/core/callcc.c:102) [Continuation resume](~/sources/potion/potion/core/callcc.c:18) [Repeated resume fixture](~/sources/potion/potion/test/flow/callcc.pn:1)

### Inferences

- Preserve `self` as an explicit invocation parameter. Capture lexical cells for functions, but keep the receiver and pipeline item distinct values that travel through separate invocation slots. A pipeline stage should receive the object through a documented argument position instead of silently changing selector lookup or `self`.
- Retain both `probe` and `invoke` operations across the object boundary. Define missing selector, a matched method that returns `nil`, and ambiguous pattern selection as distinguishable outcomes. This is necessary to reproduce `?name` and to produce meaningful diagnostics. 
- Choose and record compatibility behavior for the original's edge cases. For example, the default-argument fixture currently expects `sub(y=0)` to yield `1` after earlier calls, while a fresh named-argument binder that treats the explicit value as supplied would produce `0`. The VM's default fill includes a comment about overwriting named values. [Fixture](~/sources/potion/potion/test/closures/default.pn:1) [Argument handling](~/sources/potion/potion/core/vm.c:797)

### Gaps

- The probes verify leading-name use and a representative captured assignment. The interaction of name introduction in skipped branches, mutually recursive functions, lexical `self`, `eval`, and open class additions needs dedicated differential tests before claiming broad source compatibility.
- Full stack continuation compatibility would require the frontend evaluator to own resumable evaluation state, including behavior at native calls and closed streams. The original stack snapshot mechanism supplies expected semantics and a test, and is specific to its C/native execution environment.

## How can the direct D interpreter be structured?

### Takeaway

Port the language semantics from the current front half, and make the executable representation a source-located AST. Compile the D host with LDC. Let a narrow object adapter call the pattern backend from evaluated nodes.

### Cited Findings

- Original `potion_source_compile` builds a prototype that retains `tree`, while allocating signature, constant, local and upvalue tables, assembling instructions, and appending an implicit return. `potion_eval` always performs compilation before choosing JIT or bytecode VM. This identifies the replacement seam at the source semantic boundary, before opcode assembly. [Prototype creation](~/sources/potion/potion/core/compile.c:1046) [Evaluation entry](~/sources/potion/potion/core/compile.c:1289)
- `potion-working` has a readable C++ PEG-derived parser and lexer. Its execution still runs from AST through register bytecode to LLVM IR and ORC. Its parser and tests provide useful porting references. [Front-end implementation](~/sources/potion/potion-working/src/syntax.cpp:1037) [Architecture and milestones](~/sources/potion/potion-working/README.md:18)
- The local `potion.d` already builds with LDC and hosts D extensions, typed objects and checked relation graphs. Its frontend and public execution API are for a distinct graph language. Reuse build conventions, adapters, test cases and any independently useful cancellation pieces after checking their interfaces. The existing `potion-vm` remains a legacy comparator for native/bytecode scenarios. [Potion in D](~/sources/potion/potion.d/README.md:1) [Host API](~/sources/potion/potion.d/README.md:31) [BetterC legacy package scope](~/sources/potion/potion-vm/README.md:40)

### Inferences

- A useful sequence is `tokens → source AST → annotated AST → recursive evaluator`. Preserve explicit message-chain, block, call, field, construction, query, list/table and pipeline nodes. Keep immutable source spans and a file/line index. A validation and binding pass can annotate nodes with lexical slot/depth information, normalize special forms and validate loop or function use. The evaluator dispatches on each actual AST node and has no generated instruction tape or program counter.
- A function value holds its AST body plus a stable lexical frame or stable captured cells. Method invocation supplies the runtime receiver independently. An evaluation context can hold a diagnostic call stack, execution cancellation and host registry. Preserve source order when resolving capture visibility. When an assignment introduces a recursively usable local, allocate its cell before evaluating the closure RHS.
- Model ordinary interpreter control flow using an internal result such as `value | return | break | continue | error`. Loops consume their own exits, calls consume `return`, and errors carry source spans and causes through the pattern adapter. Native D exceptions can be translated at the embedding boundary. This leaves later suspension possible without introducing bytecode. Test that cleanup runs on normal completion, early stop and exceptional exit.
- Map member operations through a single facade of value construction, named/positional invocation, lookup/query, field access and assignment, and iteration. Native stages and interpreted closures should use the same runtime value identity. Backends should report failures through the facade, and the evaluator should attach the responsible span. For an early compatibility subset, map class declarations to named constructor plus receiver-constrained methods. Keep the rules declarative once structural pattern overloads can coexist with these forms.
- Preserve a parser or `--check` mode and expose a meaningful AST inspection mode in place of legacy disassembly. Use the old frontend's expected-output corpus and the original executable to guide behavior, and label excluded bytecode, C FFI, reified source internals and `here` features explicitly. If optional first-class AST values matter later, start with a stable public view and avoid allowing runtime mutation of evaluator metadata.

### Gaps

- This frontend investigation did not build a new parser or prove full Saga integration. The original C grammar couples parse actions to its allocator and value representation, and the C++ port uses its own AST and runtime types. How much shared tokenizer or corpus tooling can be cleanly lifted depends on the eventual D syntax and chosen object API.
- Tree evaluation via native D recursion should get a call-depth check in v1. An explicit tree evaluator stack can be justified later by resumability or measured depth issues. Benchmark representative pipelines and method selection before choosing trees with dynamic node classes versus compact discriminated nodes, selector caching or GC specialization.

## What surface syntax and acceptance suite are plausible?

### Takeaway

Reserve a separate `|>` token and keep the language's existing message and block forms. Agree on stream and dispatch behavior alongside parser fixtures before extending the compatibility surface.

### Cited Findings

- Legacy grouping, optional signatures and bitwise precedence already consume `|` in different contexts. `|>` is currently free to introduce as a longer token in this checkout. [Grammar](~/sources/potion/potion/core/syntax.y:104) [Punctuation](~/sources/potion/potion/core/syntax.y:221) [Optional parameters](~/sources/potion/potion/core/syntax.y:353)
- Existing fixtures exercise early return, loop condition and mutation, named arguments, nested closures, query sends, callable values and their setters, and optional/default arguments. These give observable behavior beyond parser acceptance. [Return](~/sources/potion/potion/test/flow/return.pn:1) [Loops](~/sources/potion/potion/test/flow/while.pn:1) [Named](~/sources/potion/potion/test/closures/named.pn:1) [Nested](~/sources/potion/potion/test/closures/nested.pn:1) [Queries](~/sources/potion/potion/test/objects/query.pn:1) [Callable values](~/sources/potion/potion/test/objects/call.pn:1) [Call assignment](~/sources/potion/potion/test/objects/callset.pn:1)

### Inferences

- Proposed surface example, following original closure punctuation and using a new pipeline operator:

  ```potion
  files("src") |>
    where((f): f /bytes > 1024.) |>
    take(5) |>
    map((f): f /path.) |>
    collect()
  ```

  A candidate first grammar inserts a pipeline band between existing comparison expressions and the assignment rule, keeping the existing `and/or` band where it is and constraining each RHS to a stage call. Treat `|>` as a longest-match token before `|` and `>`. Allow a newline after `|>` to continue the statement. Keep `| ... .`, optional `|`, legacy bare `|` precedence, and singleton tuple semantics in source tests even where ordinary legacy pipe execution was incomplete. The exact band is a design choice for comparison versus logical and assignment interactions, and must be tested explicitly.
- Test the first success case against a typed or structured source with two object kinds sharing one selector and one object lacking it. A stage should choose distinct patterns on object shape, preserve identity through `where`, transform only via `map`, stop calling upstream once `take` is satisfied, and materialize only at `collect`. Also distinguish a single tuple object from explicitly enumerated values, and one `nil` item from an empty stream. Include identical behavior for script and native stage implementations.
- Differential checks should compare value shape, mutation, call order and printed side effects against `potion -B -I`, not merely parser acceptance. Start with closures that share and update a captured cell, prior versus later assignments, class inheritance and constructors, querying a missing selector without eager argument evaluation, table literal keys with side effects, truthiness/short-circuiting, and loops/returns. Keep source fixture version and backend probes separate so differences are intentional and searchable.

### Gaps

- `|>` is available in the observed original checkout. The proposed example, precedence band, newline policy and stage protocol have yet to be implemented in a parser.
- A product decision remains on how strongly to pursue the original's class mutation, default-argument quirks and continuations compared with establishing the object-pipeline MVP.
