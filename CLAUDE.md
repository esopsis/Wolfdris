# Wolfdris

Idris 2 with a Wolfram Language backend. Write Idris, get dependent types,
call the Wolfram library through typed wrappers.

The name: a mix of Wolfram and Idris

## What this is

```
.idr source
    ↓  Idris 2 compiler (unmodified — elaborator, unifier, totality, dependent types)
    ↓  intermediate representation
    ↓  Wolfdris codegen  ← we write this
Wolfram Language
    ↓
Wolfram Engine / Mathematica
```

We write two things: a **code generator** and a **wrapper library**. Everything
upstream of the IR comes free from Idris.

## What this is NOT

- Not a type checker for existing WL code. Nothing you've already written
  runs here.
- Not notebooks. You write `.idr` files in a text editor.
- Not "WL with types." The Wolfram part is a library you call from Idris.

## Decisions already made — don't relitigate without new information

### Why Idris 2 and not Haskell or PureScript

Idris 2 has a **documented, supported backend seam**: `Idris.Driver` exports
`mainWithCodegens`, taking a list of `(String, Codegen)`. Four IR stages are
available to consume (see below); chez, refc, racket, gambit and JavaScript
already exist as reference implementations.

- **Haskell**: GHC has no equivalent seam. Alternative backends (GHCJS,
  Asterius) were multi-year efforts and several died. Also lazy, so the
  runtime needs thunks, forcing and correct sharing. Worse target, better
  ecosystem — not worth the trade here.
- **PureScript**: strict, pluggable backends by design, easiest target of the
  three. Rejected because its type system is too weak for the dependent-type
  goal, which is the point of the project.

### Why not the earlier "typed WL" plan

A gradual type checker over existing WL code was the previous direction. It's
achievable but fundamentally unsound — any `ToExpression`, untyped `Import` or
symbol rebinding defeats it — and a checker over existing code must use
*permissive* signatures to avoid flagging working code, which means it catches
little. Dropped in favor of the stronger guarantee.

### Which IR: named case trees

The IR is what Idris hands the backend: types and proofs erased, pattern
matching compiled to case trees. The stages, highest to lowest:

| IR | Shape | Used by |
|---|---|---|
| **Named case trees** (`NamedCExp`) | lambdas, closures, named vars, constructor apps, `case` on tags | chez, racket, gambit, JS |
| Lambda-lifted | every lambda top-level + explicit captured env | — |
| ANF | lifted, every intermediate value `let`-bound | refc |
| VM code | registers, assignments, jumps | interpreter-style backends |

**Chosen: named case trees.** WL already has what this stage assumes —
`Function` gives closures with correct capture, `If`/`Which`/`Switch` give
case analysis — and the tail-call positions WL handles natively (see Risks)
are exactly the forms this stage emits. Revisit only if we need explicit
stack control (e.g. CPS for non-tail recursion).

### Readable WL output: deferred, not ruled out

A possible later mode: emit idiomatic WL for the subset of functions where
it's achievable (first-order, non-monadic, simple types), faithful output
for everything else, with the output marking which is which. Not a goal for
steps 1–4. Recorded here so it isn't assumed impossible.

**The irreversible decision already went the right way.** Named case trees
is the highest-level IR, so more of the original program's shape survives
than in the lower IRs, which discard it. **But only partly:** by NamedCExp,
Idris has already flattened nested patterns into case trees, inlined small
functions, turned interfaces into dictionary passing, lifted
`where`/`case`/`with` blocks into separate top-level functions (`Nested`,
`CaseBlock`, `WithBlock` names), turned `Nat` into `Integer`, and turned
`IO` into explicit world-token passing. So first-order code like `sumList`
can come out close to the source; anything using `map`/`show`/`>>=` shows
dictionary plumbing, and **`IO` code will essentially never be idiomatic**.
That's why the scope is "first-order, non-monadic".

**Prerequisites already in place:**
- Equivalence checking: `scripts/test.sh` (differential vs chez) and, more
  strongly, `scripts/conformance.sh` (Idris's own suite). Running the
  conformance suite with readable mode on exercises a second emit path
  against ~100 real programs. Two translations of one function must behave
  identically, forever; these are that harness.
- ~~Emitted shapes are already half-idiomatic~~ — **no longer true after
  step 4 (2026-10-24)**: output is now full CPS with closure conversion and
  no `With` (see "CPS + closure conversion"); every function takes a
  continuation and every binding is a call to a lifted definition. That's
  far from readable. A readable mode would emit **direct style** for
  provably non-recursive, closure-free functions — which is also the
  natural performance optimisation for CPS, so the two share a hook. But
  readable direct style must still avoid `With` over bodies holding large
  values (see the WL substitution facts), and tail calls must never follow
  `;`.

**The three hooks, when we want it:**
1. `Mangle.idr` — readable mode: leave names alone where they're already
   valid, collision-free WL symbols. Catch: many locals are
   machine-generated (`{arg:0}`, `{eta:0}`), and the original user names
   aren't always in the IR, so readable arguments may need name recovery.
2. Representation — **decided (2026-10-23): keep `Con` cells as the internal
   representation** so cons and rest stay O(1). WL lists exist only at the
   boundary (paclet entry points, FFI), converted once in O(n). Making
   `List` a WL list internally would turn ordinary recursive list code
   O(n²) (`Prepend`/`Rest` copy). So readable mode does **not** get real
   lists, and the paclet marshalling work is *not* shared with it.
   `JUST`/`NOTHING` at the boundary need their own rule: `Missing[]` can't
   distinguish `Just Nothing` from `Nothing` for nested `Maybe`.
3. Un-currying — calls to top-level functions are **already** `f[a, b, k]`;
   only closures are curried (`c[a, k1]`, then `c'[b, k]`). Un-currying closures is the hard
   part: it needs proof that every call site applies all the arguments. So
   this hook is smaller than it looks, and harder.

**Before starting, measure the gap cheaply:** take 3 small programs,
hand-write the ideal WL for each, and compare with current output.

**Why deferred:** readability has no natural stopping point and is more
immediately rewarding than runtime bugs or tail calls. The failure mode is
beautiful output for pure list functions and no working `IO`. Revisit after
step 4.

**Not in scope:** types in the output. They're erased at the IR; the
generated code carries no type information and won't.

### Codegen design (step 1, implemented 2026-10-21)

Code: `src/Wolfdris/{Codegen,Emit,Mangle,Foreign}.idr`, runtime
`support/wolfram/runtime.wl`.

- **One self-contained `.wl` per program, runtime inlined.** The compiler
  reads `wolfram/runtime.wl` via Idris's `readDataFile` (found through
  `IDRIS2_DATA`, set by `scripts/wolfdris`) and pastes it at the top. No
  run-time paths, no runtime/program version skew. Paclets keep it inlined
  too, under per-paclet contexts (see "Paclets"), rather than a shared
  `Needs["WolfdrisRT`"]`: two paclets never disagree about the runtime.
- **Contexts:** generated symbols are fully qualified in `` WolfdrisGen` ``;
  the runtime lives in `` WolfdrisRT` `` (written inside
  `Begin`/`End`).
- **Shapes:** *(superseded by step 4 — see "CPS + closure conversion"
  below)* constructors `WolfdrisRT`Con[tag, fields…]` (tag = name string
  when Idris gives none); con case → `Switch` on `[[1]]`; const case →
  `Switch` on literals; missing default → crash.
- **Mangling:** our own injective `nameStr` (not `show`, which prints `DN`
  display names), then every non-`[A-Za-z0-9]` char → `$<hex>$`. Prefixes
  `f` (top-level), `v` (locals), `s` (scrutinee temps), `x` (foreign args).
- **Literals:** output is pure ASCII — strings use `\:XXXX` / `\|XXXXXX`
  for non-ASCII; `Char` is its integer code point.
- **Primitives: one SubValues table in the runtime.** Codegen emits
  `WolfdrisRT`op["Add", "Int64"][a, b]` generically; the runtime ends with
  a catch-all `op[keys__][___] := crash["not implemented: …"]`. A missing
  primitive therefore fails loudly — separate per-op symbols would stay
  unevaluated and give silent wrong answers. Ops that need no wrapping
  are inlined as plain WL instead (see "Speed").
  `BelieveMe` and `Crash` are emitted directly.
- **Foreign table** (`Foreign.idr`, keyed by full Idris name) → runtime
  function, then a `wolfram:<Fn>` spec (called without world args), else a
  **compile-time error** naming the function and its specs. Chez doesn't
  map names — it really calls the C library — and several Prelude
  foreigns (`fastPack`/`fastUnpack`/`fastConcat`, `Data.Double`, clock,
  concurrency) have no `C:` spec at all, so a C-name table was rejected.
- **`%extern` prims** (`extPrim` in `Emit.idr`, arg shapes from JS's
  `jsPrim`): `prim__codegen` → `"wolfram"`, `prim__os`, IORefs, arrays,
  `prim__getChar`; others crash at run time ("extern not implemented").
  IORefs/arrays are inert handles `Ref[id]`/`Arr[id]` into runtime-owned
  associations (never freed).
- **stdin:** `wolframscript` gives `-file` scripts no stdin stream
  (`"stdin"` can't be opened, `InputString[]` returns `EndOfFile`); all of
  stdin arrives **up front** in `$ScriptInputString`, as raw UTF-8 bytes
  one per character. The runtime decodes it once and reads lines/chars from
  that buffer. Consequence: piped input works, **interactive
  prompt-then-read programs don't**.
- **Running programs.** `executeExpr` (`--exec`, REPL `:exec`) writes
  `tmpDir/_tmp_wolfdris.wl` and runs `$WOLFDRIS_RUNNER file` (default
  `wolframscript -file`). `-o foo` writes `build/exec/foo.wl` **and** a
  launcher `build/exec/foo` (sh, uses `$WOLFDRIS_RUNNER` or the runner
  known at compile time), like other backends' executables.
  `scripts/wolfdris` sets `WOLFDRIS_RUNNER=scripts/run-wl`, which converts
  the path for Windows `wolframscript.exe`, applies `WOLFDRIS_TIMEOUT`,
  and passes program arguments in `WOLFDRIS_ARGS` (forwarded via
  `WSLENV`): **`wolframscript` silently drops script arguments starting
  with `-` and everything after them**, with no escape. The runtime
  decodes `WOLFDRIS_ARGS` (base64 of NUL-terminated UTF-8) for `getArgs`.
- **I/O and system foreigns** (`Foreign.idr` table → runtime): files with
  C stdio semantics (read-mode files loaded whole into a buffer; `readLine`
  keeps `\n`, `""` at EOF; EOF flag only set when a read hits the end;
  `fileErrno` codes as `idris_file.c`), stdin as handle 0, directories,
  exit, args, env (in-process; WSL env vars don't reach the Windows kernel
  except via `WSLENV`), clocks, errno/strerror, terminal size (0).
  Pointers: a `Ptr String` is the string; NULL is `nullPtr`.
- **Runtime heads must not be `System`` symbols.** Inside
  `Begin["WolfdrisRT`"]`, a name like `File` or `Clock` silently resolves
  to the built-in — use `FileH`, `ClockH`, etc. Check new heads with
  `Names["System`" <> name]`.
- **Crashes** match chez: compiler-generated (`NmCrash`) print the bare
  message, `idris_crash` prints `ERROR: ` + message; both on stdout, exit 1.
- **Top-level `Lazy` constants** (`MkNmFun [] (NmDelay …)`) memoise their
  forced value (`f$lazy`), like chez's `(define f (delay …))`. Other lazy
  values are not memoised (chez default; `lazy=weakMemo` is chez-only).

Semantics copied from chez (v0.8.0 `support.ss` / `Scheme/Common.idr`):
`Neg` is **not** wrapped; `Mod` is never wrapped; casts String→Int parse a
number and truncate, else 0; Int→Char yields 0 for invalid code points;
`substr` clamps offset and length; string `<` compares code points.

### CPS + closure conversion (step 4, implemented 2026-10-24)

**Problem.** WL caps non-tail recursion (`$RecursionLimit`, then the
Windows C stack: past ~50k–100k levels the kernel dies with 0xC00000FD).
Ordinary Idris library code is non-tail recursive (`[a..b]` via
`takeUntil`, `foldr`, `traverse_`/`for_`, `sort`, `zip`, `lines`, `Nat`
comparisons), so `[1..5000]` used to fail. Worse, hitting the limit does
**not** stop the program: `TerminatedEvaluation["RecursionLimit"]` comes
back as a value and evaluation carries on (→ garbage, "unmatched case").

**Decision (with the user): full CPS + our own closure conversion**, in
`Emit.idr`:
- Every function and closure takes a continuation; every call is a tail
  call (WL handles those natively). Depth is unlimited: verified 200,000+
  deep (`tests/deeprec`).
- One-pass CPS with a meta-continuation (`Obj k` / `Meta m`): no
  administrative continuations; `reify` makes a real one only when needed.
- **Closure conversion**: lambdas, thunks and continuations are lifted to
  top-level definitions taking their captured variables first; closure
  values are data, `WolfdrisRT`Clo[code, captured…]`, applied by one
  runtime rule `Clo[f_, c___][a___] := f[c, a]`.
- **No `With` in generated code.** Every binding (let, case fields,
  scrutinee, join point, effect result) is a direct call to a lifted
  definition with the values as parameters (`liftCall`).
- **Every binder gets a fresh WL symbol** (`localSym x <> "$N"`), tracked
  by the dynamic scope stack (`InScope`); captures use a whole-symbol test
  (`occursSym`).
- Result: same speed as the old direct style on our benchmark (34–38 s vs
  38–40 s), linear scaling (64,000-element `foldr`/ranges in ~7 s).
- Rejected: selective CPS (can't see recursion through closures at run
  time, e.g. `IO` `for_`); Idris's lambda-lifted IR (doesn't cover our CPS
  continuations, so two mechanisms; de Bruijn variables; reopens the IR
  decision).

**Why each piece — WL facts found the hard way (WL 15.0/15.1):**
- **`With` and `Function` application walk the substituted body,
  including values already embedded in it, whenever those values mention
  many distinct symbols.** With 1–2 distinct symbols WL skips them (some
  per-expression symbol summary); with 400 the cost was linear in the
  value's size. Generated code always has hundreds (every `lamN`/`contN`),
  so `With` over a body holding a list / continuation chain / dictionary
  made loops quadratic. Pattern substitution in a `SetDelayed` definition
  only walks its own small template: constant at any value size. Hence
  `liftCall` instead of `With`, and closures as data instead of `Function`.
  The same effect made plain CPS continuations, `IO` `for_` and ranges
  quadratic before each fix.
- **Pattern substitution doesn't respect inner scoping.** A captured value
  replaces *every* occurrence of the pattern variable in the lifted body,
  including an inner binder of the same name (`With[{5050 = …}]`). Idris's
  IR reuses local names in nested scopes → fresh symbol per binder.
- **Over-capture is not harmless.** A substring capture test matched
  `WolfdrisGen`k` inside `WolfdrisGen`k581`, so closures (e.g. `IO`
  actions) kept their enclosing continuations alive; `traverse_` became
  *exponential*. Whole-symbol test fixed it.
- Name-dependence is real and misleading: one With variable name was fast,
  another slow, same code — don't trust micro-benchmarks that use 1–2
  symbols.

**Runtime side** (`runtime.wl`): `idK`, `Clo` rule, and the backstop —
`$RecursionLimit = 10000`, a `Message` handler that `Abort[]`s on
`$RecursionLimit::reclim`, and `runMain` (`CheckAbort` → `ERROR: stack
overflow (recursion too deep)`, exit 1; `Exit` can't be called from inside
the handler under wolframscript). `$Messages = {}` unless `WOLFDRIS_DEBUG`
is set (WL messages would land in program output). `runMain` also enforces
`WOLFDRIS_TIMEOUT` with `TimeConstrained`: killing wolframscript from WSL
(`timeout`) leaves the Windows kernel running — orphaned kernels burned
CPU for hours before this. The runtime isolates its context path
(`$ContextPath = {"System`"}` while loading) so it can't redefine a
user's existing `Global`` symbols.

**Step 3 note:** Idris closures are now `Clo` data with CPS calling
convention `c[x, k]`. Handing one to a WL function (e.g. a `Select`
predicate) needs an adapter — done in step 3 as `callback[…, c][x]`
(SubValues, not `Function`; see "FFI marshalling").

### FFI marshalling (step 3, implemented 2026-10-24)

**Split (decided with the user): mechanical conversion in WL, type facts
in Idris.** The runtime converts (small, generic, trusted, fast); the
wrapper library is ordinary type-checked Idris that measures and checks.

**Runtime representations** (confirmed with `--dumpcases`, v0.8.0 — the
runtime's converters hard-code them):

| Idris | Runtime value |
|---|---|
| `Bool`, `Ordering` | integer: False 0 / True 1; LT 0, EQ 1, GT 2 |
| `Nat` (and Nat-shaped types) | `Integer` |
| `List`, `Vect` | `Con[0]` / `Con[1, x, xs]` (`_builtin.NIL`/`CONS`) |
| pairs `(a, b)` | `Con[1, a, b]`; `(a, b, c)` nests right |
| `Maybe` | `Con[0]` / `Con[1, x]` |
| `()` | `WolfdrisRT`erased` |
| `Char` | integer code point |

**Pieces:**
- `support/wolfram/runtime.wl`, "Marshalling": `toWL[desc, v]` and
  `fromWL[desc, e]` / `fromWLMaybe`, driven by a **descriptor** of the
  Idris type (`dInteger[]`, `dList[d]`, `dVect[n, d]`, `dPair[d1, d2]`,
  `dFun[d1, d2]`, `dFun2[…]`, …). `fromWL` checks the shape and crashes
  with `ERROR: fromWL: expected List Integer, got {1, 2, x} (Integer
  expected, got x)`; `Int` is range-checked, not wrapped; Doubles are
  normalised through `toDouble` (`Total` can return a bignum or exact `0`).
  Idris functions become `callback[d1, d2, c]` heads (SubValues — applying
  a `Function` would walk the captured environment every call).
- Package **`wolfram`** (`lib/`, installed into `~/.idris2` by
  `scripts/build.sh`; programs use `-p wolfram`):
  `Wolfram.FFI` — opaque `WLExpr` (with `Show`, InputForm), phantom-typed
  `Desc a`, `interface Marshal a where desc : Desc a` (instances: `Integer`,
  `Int`, `Nat`, `Double`, `String`, `Char`, `Bool`, `WLExpr`, `List`,
  `Vect n` (needs `n` at run time), pairs, `a -> b` to WL only),
  `toWL`/`fromWL`/`fromWLMaybe`, `fun2`, `withLengthOf`.
  `Wolfram.List` — `select`, `wlMap`, `wlSort`, `wlLength`, `wlTotal`.
- A wrapper is a `%foreign "wolfram:Select"` over `WLExpr` plus a few
  lines of Idris; lengths are re-established by `fromList` (measured) or
  `withLengthOf` (checked against the input, so callers don't need `n` at
  run time).
- Codegen: on the `wolfram:` path, `emitForeign` drops erased `Type`
  arguments (foreign defs keep implicits like `{0 a : Type}`). Other
  erased implicits (e.g. `{0 n : Nat}`) are **not** dropped — they'd reach
  WL as `erased` — so foreign signatures avoid them (`prim__dVect` is typed
  as a List descriptor and retyped with `believe_me`; `Desc` is phantom).
- `wlSort` always passes the Idris `compare` (as 1/0/−1): WL's canonical
  order differs (`"a" < "B"`, `-Infinity` after numbers). WL `Sort` with an
  ordering function is stable (checked on 5,000 keys), so it matches
  `Data.List.sort` exactly.
- `wlTotal` only for `Integer` and `Double` (`WLNum`): WL's exact sum
  doesn't wrap, so it would disagree with Idris `sum` on fixed-width ints.
- Deferred (agreed): WL-side handles (`WLVect n a`) that skip conversion
  between chained calls. Add when a program needs it.

**Linear algebra (step 5, first real program, 2026-10-24).**
`Wolfram.LinAlg`: `Matrix m n = Vect m (Vect n Double)`, `det`,
`linearSolve` (`Maybe`), `leastSquares`, `eigenvalues`, `roots`
(`Vect (S d) Double -> Maybe (Vect d Complex)`, Nothing if the leading
coefficient is 0). Demo + golden test: `tests/polyfit` (fit a cubic,
roots, cross-check against companion-matrix eigenvalues, linear systems).
A dimension mismatch is a compile error (checked). Patterns it set:
- **`Complex`** is the package's own record (`Wolfram.FFI`; none in base
  or contrib), runtime `Con[1, re, im]` like a pair; `fromWL` also accepts
  real numbers (imaginary part 0).
- **Unevaluated means `Nothing`.** WL signals failure by returning the call
  unevaluated (`LinearSolve` with no solution) or `$Failed`; `fromWLMaybe`'s
  shape check turns any of that into `Nothing` with no per-wrapper code.
- **A `wolfram:` spec can be a WL expression**: it's emitted as the head
  applied to the arguments, e.g.
  `"wolfram:(Module[{x}, x /. NSolve[#.x^Range[0, Length[#] - 1] == 0, x]] &)"`.
  Use it for a little WL glue instead of adding runtime functions.
- Inputs cross as nested lists (`map toList`), outputs are checked with
  `withLengthOf` against something of the promised length, so callers
  never need dimensions at run time.
- Golden output from WL numerics is rounded and sorted (root order, last
  digits aren't specified).

**Symbolic math (step 5, second program, 2026-10-25).** Idris builds
expressions, WL does the calculus. `tests/symbolic` (golden, also the
demo): derivative, antiderivative checked by `Simplify[D[F] - f] == 0`,
`Erf` results inspected by head, Taylor coefficients, `Solve`, a
user-defined `besselJ`, a PNG plot.
- **Representation (decided with the user, after comparing three): a
  generic tree with hidden constructors.** `Wolfram.Symbolic.Expr` =
  `Sym | Var | IntE | RealE | Str | App Expr (List Expr) | Raw WLExpr`,
  exported *without* constructors. Rejected: exporting the constructors
  (anything buildable, `Total[a, b]`, `Sin[1, 2, 3]`), and a closed math
  AST (every result using `Erf`, `Root`, `ConditionalExpression`… would
  come back as an opaque box, and the AST would need growing forever).
  - **Building** only through typed functions: `var`, `Num`/`Neg`/
    `Fractional`/`FromDouble`/`Abs` instances, `^` (**`infixr 10`**:
    `*` is 9 and `+` is 8 in Idris), `sin … tanh`, `exp`, `log`, `sqrt`,
    `pi`, `euler`, `imagI`. These reuse Prelude names (`sin`, `pi` are
    Double-only there); type-directed disambiguation picks ours.
  - **Inspecting** through `view : Expr -> View` (`VAdd`, `VMul`, `VPow`,
    `VFn Func`, `VRat`, …, `VOther name args` for unmodelled heads).
  - **`Wolfram.Symbolic.Unsafe.apply "BesselJ" [n, x]`** for new builders:
    one line per function, opt-in import (it round-trips through WL, so it
    needs no access to the hidden constructors).
  - Results always convert back (`fromWL` never fails for `Expr`); WL
    evaluates and canonicalises as expressions are built.
  - **Variables live in `WolfdrisVar``** so a notebook's own `x = 5`
    can't leak in; `Show` strips the context.
- **`Wolfram.Calculus`**: `simplify`, `expand`, `factor`, `wlD`,
  `integrate` (Maybe), `taylor` (exactly n+1 coefficients, Maybe),
  `solve` (Maybe; `Just []` = no solutions), `subst`, `wlN`,
  `exportPlot` (IO; the first export starts the front end, ~8 s, then
  ~0.2 s each). Failure uses a `{}` / `{result}` glue convention.
- **`SeriesCoefficient` is unsafe**: it gives `0` for `Log[x]`'s
  coefficients at 0, where there's no Taylor series. `taylor` uses
  `Series` and checks for a genuine power series.
- **A foreign returning `Bool` must give 0/1** (`Boole[...]`), not WL's
  `True`/`False` — otherwise "unmatched case" later.
- **Idris doesn't rebuild importers when only a fixity changes**: a stale
  `Unsafe.ttc` brought back the old fixity of `^` (the last import wins).
  `scripts/build.sh` now builds the package from clean.
- Symbolic paclet exports: done in paclets round 2 (a caller's `Global`x`
  is a variable named `"Global`x"`). Not yet: refined types like `Poly`.

**Data (step 5, third program, 2026-10-25).** Import CSV/JSON with WL,
every row becomes a typed record or is rejected with a reason
(`line 5: year: expected Nat, got "abc"`), aggregate with WL.
`tests/data` (golden, also the demo).
- **Records: a one-line `Marshal` instance** (decided with the user;
  automatic deriving via `%runElab` can come later):
  `desc = record4 ("region", "year", "amount", "note") MkSale (\s => (s.region, …))`.
  `recordN` (1–5) = `dFields[names, descs]` (↔ a WL `Association`, as a
  right-nested tuple on the Idris side) wrapped in `refine`, so **Idris
  builds the record** and the runtime never needs constructor tags. Extra
  keys are ignored; a missing key is an error unless the field is `Maybe`.
- **`refine : (a -> Either String b) -> (b -> a) -> Desc a -> Desc b`**
  (runtime `dRefine`, Idris closures applied as `f[x, idK]`): validated
  types like `Region` from strings; the `Left` is the error message.
- **`Marshal (Maybe a)`**: `Missing[…]`/`Null` ↔ `Nothing` (and `""` in
  text mode).
- **Error paths**: conversion errors are `{d, e}`, `fieldErr[name, inner]`,
  `indexErr[i, inner]` (list positions, since paclets round 2),
  `refineErr[msg]`; `errText` renders `item 3: address.city: missing`.
  `fromWL`'s crash message is unchanged for top-level plain mismatches.
- **`fromWLEither`** (message instead of crash) and **`fromText`** (text
  mode: integer/decimal strings convert to numbers, via `exactDecimal`).
- **WL guesses CSV types per column**: one `abc` in `year` turns the whole
  column into strings, while a clean column comes back as numbers. So
  `importCSV` imports everything as text (`"Numeric" -> False`) and the
  record's types parse it: a value means the same whatever else is in its
  column. Empty cells still come back as `Missing["NotAvailable"]` (error
  text: `no value (expected Double)`).
- `Wolfram.Data`: `importCSV` (rows as associations keyed by the
  header), `importJSON`, `validateRows` (CSV line numbers) /
  `validateItems` (JSON positions), `wlGroupBy` (Idris key function as a
  callback; first-seen order), `mean`, `median` (Nothing when empty),
  `exportBarChart`.

**WL fact found here — walking a deep list through a variable can turn
quadratic.** `While[…, x = x[[3]]]` over a 30,000-cell `Con` list
usually takes 0.2 s, but sometimes stalls for minutes: after some
kernel-internal event (not identified; it happened at random, and after
a `Pause`), every access to the variable re-evaluates the whole remaining
list. Keeping the list inside `Hold` (`h = Extract[h, {1, 3}, Hold]`)
never stalled (0.25 s per 100,000). `conToList` (also used by `pack` /
`concat`) now walks that way. ~~Checked in the speed step: generated-code-style walks never stalled in
32 runs~~ — **falsified 2026-11-26**: they do stall, roughly one attempt
in six, and it is reproducible in pure WL with no Idris involved. See
"A sporadic stall walking deep expressions".

**Differential equations (step 5, fourth program, 2026-10-30).**
`Wolfram.ODE`, `tests/ode` (golden, also the demo: pendulum, predator–prey,
exact oscillator, a blow-up, failures, a figure-eight 3-body orbit, a
plot). Decided with the user: **both input styles**, and a **partial
solution** when the solver stops early.
- `nDSolve rhs y0 t0 t1` with `rhs : Double -> Vect n Double -> Vect n
  Double` (an Idris callback, `fun2` → `callback2`), `nDSolveSym t vars
  rhs y0 t0 t1` (a symbolic system, `Vect n Expr`), both `Either String
  (Solution n)`; `dSolve` (exact, `DSolve`; `Maybe`, Nothing unless
  exactly one solution). A right-hand side of the wrong dimension doesn't
  compile (checked).
- **The first WL-side handle**: `Solution n` (constructor hidden) holds
  what `NDSolve` returned — one vector-valued `InterpolatingFunction` for
  the callback form, a list of them for the symbolic form (`odeAt`
  handles both) — as a `WLExpr`, never converted, plus `y0` to check WL's
  results against (no `n` needed at run time), `t0`, `tEnd`, `t1`.
  `sample` (Nothing outside the solved span), `table`, `domain`,
  `stopReason`, `exportSolutionPlot`.
- Runtime glue (`runtime.wl`, "Differential equations"): `odeRHS[cb][t_?
  NumericQ, y_ /; VectorQ[y, NumericQ]]` — NDSolve first evaluates the
  equations symbolically, so the callback must only fire on numbers.
  Results are `{handle, tEnd}` or an `idrisFailure`, read in Idris as
  `Either String (WLExpr, Double)` (a `Failure` from WL is a `Left`).
  `firstMessage` (`Internal`HandlerBlock`) keeps the first WL message for
  the error text, e.g. `NDSolve: Encountered non-numerical value for a
  derivative at t == 0.`; Module variables (`t$123`) print as `t`.
- **WL facts:** a blow-up (y' = y²) still returns a solution, with its
  domain ending at ~0.9999998 (`NDSolve::ndsz`); evaluating it outside the
  domain silently extrapolates (f(1.5) ≈ 4·10⁴⁸) — hence `sample`'s
  bounds check. A right-hand side giving NaN or the wrong length leaves
  `NDSolve` unevaluated. Plotting a vector-valued `InterpolatingFunction`
  as `f[t]` draws one curve: plot `Indexed[f[t], i]` per component.
  Inside one `-code`/cell, `Begin[...]` doesn't affect symbols already
  parsed — glue tests must use explicit contexts.
- **Callback cost (measured, WL 15.1):** NDSolve evaluations: pendulum
  0..20 459, Lotka–Volterra 0..100 2,720, figure eight 497 per period.
  Idris right-hand side: ~0.3 ms per evaluation for 2 variables, ~3.5 ms
  for the 12-variable 3-body (10 periods: 15.7 s; native WL: 0.3 s). This
  passes the agreed "> 10 s in callbacks" trigger, **but the cost is not
  CPS call overhead** (~270 calls ≈ 0.5 ms per evaluation): it was the
  primitive table's dispatch — fixed, see "Speed"; now ~1.4 ms per
  3-body evaluation (10 periods: 6.4 s).

### Buffers (2026-11-01)

`Data.Buffer` and `System.File.Buffer` (which `copyFile` uses): ~30
scheme/RefC-only foreigns, mapped in `Foreign.idr` to the runtime's
"Buffers" section. Semantics copied from chez v0.8.0 `support.ss`:
little-endian, **`Int` is 64-bit** (the Node backend uses 32),
`setString` copies UTF-8 bytes, `copyData` is memmove. Test:
`tests/buffers` (differential, byte for byte).
- **Storage, measured (WL 15.0):** a packed integer list in a `Module`
  variable, handle `Buf[s]` with **`Buf` HoldAll** so the symbol, not its
  value, travels through generated code (a write through one copy of the
  handle is seen through all; WL frees the list when no handle is left).
  2.7 µs per byte written vs 41 µs for a list inside an association (the
  `arrays` pattern); `ByteArray` has no in-place `Part` assignment. 8
  bytes of memory per buffer byte.
- Typed access is one generic pair per width: table entries
  `bufSet[w]`, `bufGetU[w]`, `bufGetS[w]` (a foreign table entry is
  pasted in as the head, so `bufSet[2][buf, k, v, world]` works).
- **Doubles by exact bit patterns** (`doubleBits` / `bitsDouble` via
  `fromExact`), not `ImportByteArray`; subnormals and infinities match
  chez.
- **Chez doesn't bounds-check buffers** (compiled at optimize-level 3):
  writing 8 bytes at offset 44 of a 48-byte buffer silently writes past
  the end. We crash instead (`Buffer: bytes 44..51 out of range (size
  48)`) — deliberate divergence.
- **Invalid UTF-8 → U+FFFD**, one per maximal invalid subpart, as chez's
  `utf8->string`. WL's `FromCharacterCode[…, "UTF-8"]` passes invalid
  bytes through as Latin-1 and accepts encoded surrogates (`ED A0 80`),
  so `decodeUTF8` checks the round trip and surrogates and otherwise
  decodes byte by byte (`utf8Codes`). Also used for text files now.
- **Files keep raw bytes:** a read handle holds `fbytes[h]` (loaded at
  open); its text `fbuf[h]` is decoded on first text read. `fileSize` is
  the byte count (it used to measure the decoded text, wrong for binary
  files). `readBufferData` reads from its own byte position `fbpos[h]`:
  text and buffer reads on one handle don't share a position (chez shares
  one `FILE*`; nothing in base mixes them).

### Processes (2026-11-21)

`system`, `run`, `popen`/`pclose`, `popen2`/`popen2Wait` (runtime
"Processes", `Foreign.idr`). Test: `tests/processes` (golden: cmd
commands, so not comparable with chez on Linux).
- **Shell, decided with the user: the platform's, as C's `system()`** —
  `cmd.exe /c` on Windows, `/bin/sh -c` elsewhere. Consistent with "the
  program runs on Windows", and required anyway: Idris's
  `escapeArg`/`escapeCmd` quote for the OS `isWindows` reports (`^`
  escapes), and tests branch on it. A WSL-shell override was considered
  and dropped for that reason.
- **WL quotes list arguments MSVCRT-style** (`cmd /c` then sees `\"` for
  every `"`), and a single string is a program name. So the command
  travels in an environment variable: `{"cmd", "/c", "%WOLFDRIS_CMD%"}`,
  which cmd expands and parses as if typed (quotes, `^`, pipes, `&&`,
  exit codes checked against real cmd). **cmd expands `%VAR%` only
  once**, so the runtime does that first pass itself (`cmdExpand`, cmd's
  command-line rules: defined names any case, undefined ones left as
  written, `%CD%`/`%ERRORLEVEL%`; checked against real cmd on edge cases
  like `%nope%foo%` → `%nopebar`). `%DATE%`, `%TIME%`, `%RANDOM%` are not
  supported.
- **`ReadByteArray` blocks forever on a process's stdout, even after
  EOF**; `ReadString[…, EndOfFile]` returns the raw bytes as characters.
  The child's stdin connection is an `OutputStream`, so a write pipe is
  just `fstream[h]` and `writeLine`/`closeFile` work unchanged; a read
  pipe defines `fbytes[h]` lazily (all of stdout), so the file readers
  work unchanged. PID: `p /. ProcessObject[a_] :> a["PID"]`.
- **Text-mode pipes translate `\r\n` → `\n` on Windows**, as the C
  library does for `popen(cmd, "r")` and popen2 (cmd ends lines with
  `\r\n`); `"rb"` stays raw.
- **`scripts/run-wl` strips the `\r` wolframscript adds before each
  `\n`** (`sed -u 's/\r$//'`, exit code via `PIPESTATUS`), so output is
  what the program printed; a program's own `\r\n` survives. Needed for
  test scripts that post-process output with `sed '…$'`.
- `runMain` kills processes it started on a time limit or abort.
- Limits (documented, not fixed): a `"w"` pipe's output is shown at
  `pclose` (C streams it); children get no stdin (ours was read up
  front); cmd prints non-ASCII in the OEM code page.
- **`idris2/misc/golden001` is not a process test in practice**: its
  runner (`Test.Golden`, from Idris's `test` package) uses
  `System.Concurrency` channels, which we don't support (the runner
  never compiles; the driver exits 0 anyway). Stays in the baseline with
  concurrency.

### Concurrency (2026-11-25)

`System.Concurrency` plus `Prelude.fork`/`threadWait`: all 23 primitives,
as **green threads** in one kernel (runtime "Concurrency", `Foreign.idr`,
two hooks in `Emit.idr`). Tests: `tests/concurrency` (differential — chez
here has threads, `(threaded?)` is `#t`) and `tests/concurrency_wl`
(golden, for the corners chez gets wrong).

**This is a compatibility feature, not a performance one.** Threads
interleave; they do not run at once. Four compute threads take as long as
one.

**Why not real parallelism (measured, WL 15.0.1, decided with the user).**
A kernel evaluates one expression at a time and has no in-kernel threads;
WL's only parallelism is separate kernel processes. They *can* share state
— the `Concurrency` guide lists `SetSharedVariable`, `SetSharedFunction`,
`CriticalSection`, `WithLock` — so "no shared state" would be wrong. The
reason is cost and atomicity:

| | |
|---|---|
| `LaunchKernels[2]` | 11.06 s |
| Shared-variable access | **13 731 µs** vs **600 ns** local (~23 000×) |
| Read-modify-write on a shared variable | **not atomic**: 400 increments gave 200 |
| Subkernels with no sharing declared | each gets its own copy (`{1, 1}`, master `0`) |

Idris touches `IORef`s constantly, so 13.7 ms per access is unusable, and
file handles (`fstream[h]`) and `ProcessObject`s cannot cross a process
boundary at all. Parallelism belongs in a wrapper over `ParallelMap` for
**pure** functions instead, where nothing is shared and purity is visible
in the type (`a -> b`, not `a -> IO b`) — not here.

**Design.** A suspended thread is its continuation plus the value to resume
it with; in CPS both are ordinary data (`Clo[...]`), so nothing captures a
stack. The scheduler is itself a tail call: `schedule[]` pops the ready
queue (FIFO) and applies the saved continuation.
- **No `;` before a call that continues a thread** — WL loses the tail call
  after `CompoundExpression`. All bookkeeping runs as an *argument* of the
  call that follows it (`nextReady[]` inside `resumeThread[...]`,
  `blockOn[parkWriter[...]]`), the same trick the codegen uses for effects.
- `fork` makes the child ready and returns its id; the child's terminal
  continuation is `Clo[finishThread, tid]` (main's stays `idK`). Main
  finishing **ends the program**, as in chez: its value returns through the
  tail calls to `runMain`, and queued threads are simply abandoned.
- Ready queue empty and nothing timed out ⇒ `crash["deadlock: every thread
  is blocked"]`, where chez would hang.

**Two emission paths** (`emitForeign`, `Emit.idr`):
- A **blocking** primitive is handed the continuation —
  `chanGet[ty, ch, world, k]` — because a value returned through `k` cannot
  transfer control, which is what blocking must do. These are
  `cpsForeignTable` in `Foreign.idr`.
- Everything else keeps `k[impl[...]]`, wrapped as
  `step[k, impl[...]]` in threaded programs.

**Yield points: blocking operations and effect boundaries** (decided with
the user). `step` is wrapped round every foreign and `%extern` result, and
yields when the thread's slice is up. That is what makes a thread
busy-waiting on an `IORef` work — it would otherwise spin forever where
chez makes progress (`tests/concurrency` covers it). A loop that performs
no effect can still starve the others, which is harmless: it cannot observe
another thread, so nothing is waiting on it.
- **A count, not a clock.** `AbsoluteTime[]` costs about as much as the call
  it guards, and counting keeps interleaving deterministic, which is what
  lets a threaded test be diffed against chez. `sliceLength = 200` effects.
- `step` is `If[readyQ === {} || fuel-- > 0, k[v], switchOut[k, v]]`: with
  nothing else runnable it is one comparison, and `Or` short-circuits
  before the counter is touched.
- **Emitted only when the program uses concurrency** (`UsesThreads` ref,
  set in `Codegen.idr` from `isConcurrencyForeign` over the reachable
  definitions — a foreign is only present if reachable). A program without
  threads compiles to exactly what it did before, so the hot path and
  `json_001` are untouched. Checked: `tests/hello` contains no `step` call,
  only the runtime's definition.
- Measured cost of a per-*call* check, had we gone that way: +178 ns on a
  692 ns bare tail call (a fuel counter +565 ns), i.e. ~10–14% on a real
  generated call. Rejected for that reason.
- **Preemption is possible if ever wanted:** `RunScheduledTask` does
  interrupt a running evaluation, verified mid tail-chain (flag set at
  0.3 s during a 1.81 s chain). It can only set a flag — WL cannot seize a
  continuation — so generated code would still have to check it.

**`errno` is per thread.** `lastErrno` is one global, and Idris's file code
calls `openFile` and then reads errno; a switch in between would otherwise
read another thread's. Saved and restored on every switch, so nothing else
changed.

**Timeouts fire only when nothing else can run.** No clock drives the
scheduler, so `conditionWaitTimeout` and `channelGetWithTimeout` register a
deadline and the scheduler, finding the ready queue empty, fires the
earliest instead of crashing as a deadlock. Deterministic, needs no clock
in the hot path, and it is exactly when a real timeout would matter. Idris
cannot tell a timeout from a signal (both give `()`), so the only
divergence is that a timeout never fires *early*. The timeout marker is its
own sentinel, not `Con[0]` — `Con[0]` is both `Nothing` and the empty list,
so it is a legitimate channel value.

**Deliberate divergences from chez** (its versions are wrong; the first two
are declared `partial` there):
- `channelGetNonBlocking` / `channelGetWithTimeout` return `'()` and
  `(box v)` on chez, which is not Idris's constructor representation at
  all. Ours return real `Nothing`/`Just`.
- chez's `semaphoreWait` uses `when` instead of a loop, so it can fall
  through and leave the count at **−1** (and then swallow a later post).
  Ours is a plain counting semaphore and cannot go negative.
- chez's **barrier never resets** its counter, so a second round never
  releases. Ours is reusable. (`tests/concurrency` still uses one round, so
  it can be diffed against chez.)
- `getThreadData` before `setThreadData` gives `#f` on chez, typed as the
  caller's `a` — unsound, and it surfaces later as an unmatched case. We
  crash.
- `mutexRelease` by a non-owner is "unpredictable behavior" in the docs and
  raises in chez; we crash. Mutexes are **recursive**, as documented.
- **No spurious wakeups.** Cooperative scheduling has no preemption between
  yield points, so a woken waiter really was signalled, and `IORef` access
  is atomic by construction. Safer than chez — but it can hide races chez
  exposes, so a threaded test must synchronise through channels to be
  deterministic on both.

**A harness bug this uncovered.** `scripts/conformance.sh`'s pruning ran
`find . -name run`, which finds a test's *nested cases* too
(`idris2/misc/golden001/000-hello`), judged them as tests in their own right
and `rm -rf`'d them -- so golden001 was then asked to run a case that no
longer existed (`/bin/sh: 1: cd: can't cd to 000-hello`). Pre-existing, and
invisible while golden001 failed earlier at compiling its runner. Pruning
now skips any directory with an ancestor that has a `run` file; the Runner
only looks one level down (two under `idris2/`), so it never treated one as
a test either. Note `tests after pruning` now counts those cases, so the
number is larger than the number of tests run.

**Limits (documented, not fixed):**
- **Blocking I/O blocks every thread.** Pipe reads (`procOutBytes`) read to
  EOF with no incremental form, so they cannot even be polled; a file read
  blocks once at open, then serves from memory. `sleepSec`/`sleepMicro` and
  `procWait` are the natural places to yield and do not yet.
- **A thread cannot block inside an FFI callback.** `callback`/`odeRHS`
  re-enter Idris as a nested direct-style evaluation under `idK` with no CPS
  exit (an Idris `NDSolve` right-hand side, say), so there is nothing to
  suspend.
- Paclets: scheduler state is `Block`ed inside `callIdris`, so each call
  starts with no threads and **threads still alive when the exported
  function returns are discarded** (decided with the user) — consistent
  with main returning ending a program.

### A sporadic stall walking deep expressions (2026-11-26)

**This is a Wolfram Language behaviour, not ours, and there is now a
pure-WL reproduction: [docs/repro-walk-stall.wl](docs/repro-walk-stall.wl)**
(no Idris, no packages, no runtime). It is the same pathology recorded
under "Data" as happening "at random" — now pinned down far enough to
report, though the trigger is still unidentified.

**What it is.** Walking a long chain of inert nested expressions
(`Con[1, v, rest]`, built by tail recursion) costs ~1.3 µs/cell. Sporadically
one walk instead runs ~100x slower or does not finish, while an identical
walk moments later in the same kernel is fast again. Observed in roughly a
sixth of attempts (about 9 stalls in ~55 walks, WL 15.0.1, Linux).

**What it is not** — each ruled out by measurement:
| Hypothesis | Verdict |
|---|---|
| Size threshold | No. 600k stalled while 1M was fast in the same run; 450k/500k/550k all fine |
| The binding form | No. At 75k, `Function` and `With` stalled while `Block` was fast; at 300k, `Module` and `Block` stalled while `Function` and `With` were fast |
| `With`/`Function` substituting a big value | No. Substitution alone is free (0 s); `Clo`, `SetDelayed` and lifted-definition calls are all ~1.3 µs/cell |
| Allocation churn | No. Discarding 0–4 extra chains first: only round 3 stalled, memory flat at 132 MB |
| A cold or dirty kernel | Neither. 6/6 fresh kernels fast for a single walk; stalls appear once a kernel has done several walks |
| Building the structure | No. Building is linear and fast at every size (~0.7 µs/cell) |

**Consequences for us.**
- `prelude/bind001` (12.5M `Con` cells) is the test that exposes it: it
  passed on 2026-11-23 and since 2026-11-26 cannot finish in 1200 s. With
  that many walk steps, hitting at least one stall is close to certain, so
  it will keep failing until WL changes. It stays **out of
  `conformance/baseline.txt`** so a future real regression there is not
  hidden.
- Not caused by the concurrency step, established three ways: its generated
  program emits **no `step` call**, main's runtime is equally slow
  (1206 s vs 1207 s), and main's compiler emits a **byte-identical**
  program (worktree at `f5e1c49`).
- **`conToList`'s `Hold` walk is not a known cure.** The earlier note that
  generated-code-style walks "never stalled in 32 runs" is **falsified**: a
  plain `len[chain, 0]` through a symbol stalled here, and the `Hold` form
  was merely fast on the attempts that didn't stall.
- No reliable workaround, because there is no identified trigger.
  `ClearSystemCache[]` and `Share[]` were tried but not on a stalled walk,
  so they are untested rather than ruled out.

### Wrapper draft generator (2026-11-27)

Plan item 5. Given a WL function name, mine it and write a **draft** wrapper
with the evidence behind every claim, so the mechanical part of adding a
wrapper is free and the human spends their time on the dependent facts.

```bash
scripts/wrapper-draft.sh LinearSolve            # -> build/drafts/LinearSolve/
scripts/wrapper-draft.sh Sort --no-run          # skip compiling the test
```

Three files, one per job, following `profile.sh` + `profile-prologue.wl`:
- **`scripts/mine-wrapper.wl`** — reads `SyntaxInformation`, `Options`,
  `Attributes` and the documentation examples, runs the examples, writes
  `observations.json`. Takes `WRAPPER_FN`/`WRAPPER_OUT` from the
  environment, because `wolframscript` drops `-`-leading script arguments.
- **`scripts/draft_wrapper.py`** — stdlib-only renderer (the
  `editor/vscode/gen_names.py` style): `Draft/<Name>.idr`, `Main.idr`,
  `expected`, `report.md`.
- **`scripts/wrapper-draft.sh`** — mine, draft, `idris2 --check`, then
  compile and run the generated test. Invoked through `scripts/run-wl`, so
  the `WOLFRAMSCRIPT` detection is not copied a fourth time.

**Decisions (with the user):**
- **Drafts are self-verifying.** Nearly free: typecheck 0.9 s, compile
  0.9 s, kernel 3.5 s. A draft that only looks plausible is worth much less
  than one that has been run.
- **Output is `build/drafts/<Name>/`**, already covered by the `build/`
  gitignore rule, and the module is `Draft.<Name>`, never `Wolfram.<Name>`.
  So an unreviewed wrapper cannot be committed, cannot shadow a real module,
  and promoting it means editing the module header. The script also refuses
  to write under `lib/`, `src/` or `tests/`. This is the "trusted base is
  large" warning taken seriously.
- **`List` is drafted; a `Vect` variant is emitted commented out** when the
  result matched an argument's length in *every* observation, over at least
  3 observations and 2 distinct lengths, with the counts beside it. A mined
  length coincidence is not a proof.

**Calibration — the only real test of the idea.** Re-derive the wrappers we
already wrote by hand, and compare *types*, never counts (counts are not
stable: `Total` gave 29, then 25, then 21 after the section filter):

| | drafted | hand-written | agrees? |
|---|---|---|---|
| `LinearSolve` | `List (List Double) -> List Double -> Maybe (List Double)` | `Matrix n n -> Vect n Double -> Maybe (Vect n Double)` | yes, modulo exactly the dependent facts |
| `Sort` | `Marshal a => List a -> List a`, plus a commented `Vect n a -> Vect n a` | `(Ord a, Marshal a) => Vect n a -> Vect n a` | yes; only `Ord a` is missing, and the evidence line says to add it |
| `Select` | NOT DRAFTED (argument 2 is a WL function) | `(a -> Bool) -> Vect n a -> (p ** Vect p a)` | correctly refuses; callbacks are out of scope |

The three discriminations all come from mined evidence alone: `LinearSolve`
gets `Maybe` from 2 observations carrying `LinearSolve::nosol`; `Sort` does
not, and its length is preserved 9/9 over lengths {4, 6, 10}; `Select`'s
length always differs, which is the `(p ** Vect p a)` shape.

**Design points that mattered:**
- **Structure and leaf type are inferred separately.** Taking the single
  commonest type summary per position gave `LinearSolve` the signature
  `List (List Integer) -> ... -> Maybe (List Integer)` — and an integer
  matrix makes `LinearSolve` return **rationals**, so that draft would have
  crashed `fromWL` at run time. Structure comes from the commonest nesting
  depth, the leaf type from every leaf seen at that depth.
- **Widening to `Double` is safe**, and verified: `fromWL` for `Double`
  accepts exact WL integers (`{1,2,3}` → `[1.0, 2.0, 3.0]`) and exact
  rationals (`{3/14, 5/28}` → `[0.214…, 0.178…]`). `Rational` has no
  `Marshal` instance, so it has nowhere narrower to go.
- **Different scalar families at one position mean polymorphism, not a
  mixed type.** `Sort` over integers and over strings is `Marshal a =>
  List a -> List a`, which is how `wlSort`/`select` are already written.
- **The arity drafted is the best-supported one all of whose positions
  map**, not the commonest. `Sort`'s examples use the 2-argument comparator
  form slightly more often (15 vs 12), but the comparator is a WL function.
- **Messages are classified.** An argument-domain message
  (`LinearSolve::matrix`, `Sort::normal`) reports a call the Idris type
  statically excludes, so it is *not* evidence of partiality; a
  genuine-failure message (`::nosol`) is. Both counts are printed, `Maybe`
  is drafted conservatively from any failure, and a `Maybe` with no
  genuine-failure evidence carries a WARNING (which is what `Accumulate`
  and `Variance` get).
- **A self-headed function is not concluded about.** `Quantity[3, "Meters"]`
  has head `Quantity` and arguments equal to its input, so an unevaluated
  call and an ordinary result are indistinguishable from outside: 14 of 25
  `Quantity` observations looked unevaluated and every one was a good
  result. Such a function is reported and nothing is drafted.
- **"The examples as tests" is honest about what qualifies.** Each test line
  compares the draft against WL's *own* observed answer, so `expected` is
  just `True` and byte-exact `Double` formatting never arises; a `False` is
  a real finding. Doubles are compared with a tolerance. An observation that
  used exact arithmetic where the draft uses `Double` is recorded commented
  out, not run — for a singular or underdetermined system the two genuinely
  disagree, and one `LinearSolve` example is exactly inconsistent (WL
  returns nothing) but solvable approximately, so the draft answers
  `Just …`. The generated test imports `Wolfram.FFI`, not `Wolfram`:
  the whole library would bring its own wrapper of the same function into
  scope and make the call ambiguous.

**Limits, measured:**
- **`WolframLanguageData` can hit the network.** For an uncached function it
  downloads ("Downloading data for type WolframLanguageSymbol"), repeatedly
  — `Variance` took minutes for this reason while `LinearSolve` mined in
  ~1.4 s. Mining is not reliably offline.
- Callbacks, `Assoc`/record types, options as Idris parameters, handle types
  and batch mode are all out of scope; each is reported rather than guessed.
- `Compile`TypeEnvironment` is still not harvested
  ([docs/wrapper-mining.md](docs/wrapper-mining.md)).

**WL facts found here** are in
[docs/wrapper-mining.md](docs/wrapper-mining.md) under "Verified mechanics":
five traps that each silently produced wrong observations, the worst being
that **`%` does not work under `wolframscript -file`** (`$Line` stays 1, so
`Out[]` is `Out[0]` and comes back symbolic rather than erroring) and that
**`MatchQ[res, f[___]]` is not a test for "unevaluated"** (`Sort[___]`
evaluates to `___`, so everything matches — this would have fabricated a
`Maybe` for `Sort` and `Reverse`). Also: doc examples run on the real
machine and some write files, so the miner skips cells mentioning
exporting/writing/process/network symbols and skips the `Applications`,
`InteractiveExamples` and `NeatExamples` sections; verified that a full
mining run leaves `git status` clean.

### Growing the library with the generator (2026-11-27)

Plan item 5, continued: ran `scripts/wrapper-draft.sh` over 14 functions the
library did not wrap, reviewed every draft, and promoted **14 wrappers** with
the dependent facts added by hand. New modules `Wolfram.Stats` and
`Wolfram.NumberTheory`; additions to `Wolfram.List` and `Wolfram.LinAlg`; both
registered in `Wolfram.idr` and `wolfram.ipkg`. Test: `tests/wrappers2`
(golden, 41 lines), which checks against the Idris equivalent wherever one
exists (`wlTranspose` vs `Data.Vect.transpose`, `wlUnion` vs `sort . nub`,
`primeQ` vs trial division, `factorInteger` by reconstructing the product) so
a wrong wrapper fails instead of being enshrined.

| Promoted | Type | What the draft could not know |
|---|---|---|
| `differences` | `WLNum a => Vect (S n) a -> Vect n a` | that the length always drops by exactly one |
| `wlTranspose` | `Matrix (S m) n -> Matrix n (S m)` | the whole signature — not drafted |
| `matrixRank` | `Matrix (S m) (S n) -> Nat` | non-empty |
| `norm` | `Vect (S n) Double -> Double` | non-empty |
| `wlUnion` | `WLNum a => List a -> List a -> List a` | that the result order restricts the element type |
| `tally` | `Marshal a => List a -> List (a, Nat)` | pairs — not drafted |
| `wlPartition` | `(k : Nat) -> List a -> List (Vect k a)` | that every block has exactly k — not drafted |
| `variance`, `standardDeviation` | `Vect (S (S n)) Double -> Double` | at least two values |
| `correlation` | `Vect (S (S n)) D -> Vect (S (S n)) D -> Double` | equal lengths, at least two — not drafted |
| `quantile` | `Vect (S n) Double -> Double -> Maybe Double` | non-empty; the `Maybe` is only for q outside [0, 1] |
| `primeQ`, `divisors`, `factorInteger` | `Integer -> …` | — (drafted correctly) |

Naming followed the convention: `wlTranspose`, `wlUnion`, `wlPartition` carry
the prefix because `transpose`, `union` and `partition` are declared in
`Data.Vect`/`Data.List`; the other ten names are free. `Mean` was **not**
wrapped again — `Wolfram.Data.mean` already covers it, and two wrappers for
one WL function in two modules is the kind of thing that makes a library
confusing.

**The dependent type is what removes the `Maybe`.** Drafts proposed `Maybe`
for `Norm`, `Quantile`, `StandardDeviation`, `Correlation` and `Transpose`. In
four of the five the non-evaluating observations carried **no** genuine-failure
message, because they are the short or ragged inputs — `StandardDeviation`
4/44, `Correlation` 1/8, `Transpose` 3/9 — which a `Vect`-typed signature
excludes outright. Only `Quantile` keeps its `Maybe`, for q outside [0, 1]
(`Quantile::nquan`), which no length type can carry. That is the project's
thesis in one measurement, and it is the reason to read a draft's evidence
rather than its signature.

**Self-verification cannot catch a thin-evidence draft.** `Transpose` drafted
`List (List Integer) -> Maybe (List Double)` — a flat result for a function
that nests — and **its generated test passed**, because the only two fully
mappable observations were the two degenerate ones it had inferred from (a
flat list, and `{{}}` to `{}`). The inference set and the test set are the
same data, so no amount of running the test would have found it. The fix is
an evidence threshold, not a better test: a position is not drafted from
fewer than 3 fully mappable observations at the chosen arity. Cost, measured:
the generator now refuses 6 of 18 functions (`Transpose`, `Partition`,
`Tally`, `Correlation`, `Select`, `Reverse`) where it previously drafted
confidently. `Reverse` has 0 of 4 mappable because its examples are symbolic
(`Reverse[{a, b, c}]`); `Partition` 0 of 17. Refusing is the right trade — a
wrong draft silently invalidates every proof built on it — and each report
names the evidence that is missing.

**Seven generator bugs this exposed**, none of them visible in the original
calibration against our own hand-written wrappers. That calibration only
proved the generator reproduces answers we already had; these are what showed
up on functions nobody had thought about.

| Bug | Symptom | Fix |
|---|---|---|
| One aborting doc example loses the whole run | `StringSplit`'s examples call `ImportString[…, "CSV"]`, which **aborts**; the abort escapes both `TimeConstrained` and `Quiet`, the script printed `$Aborted` and all 23 already-gathered observations were thrown away | `CheckAbort` per cell in `mine-wrapper.wl`; an aborted cell takes the same inert marker as a timed-out one. `StringSplit` now mines and verifies on 4 observations |
| `Boole` on the `fromWL` path | `ERROR: fromWL: expected Bool, got 1`. CLAUDE.md's rule that a Bool foreign must give 0/1 applies to a `%foreign` whose Idris return type **is** `Bool`; a draft returns `WLExpr`, and `conv[dBool[], True] := 1` already converts, so `Boole` pre-converted and `fromWL` rejected it | the spec is always the plain function. `PrimeQ` went from a crash to 16 verified observations |
| Widening an **argument** to Double | `FactorInteger` takes integers and rationals and does not evaluate on a real, so a position widened from `{Integer, Rational}` drafted `Double` and the test called `FactorInteger[0.375]` | widening is asymmetric: a **result** widens to Double (`fromWL` accepts exact integers and rationals), an **argument** only when a `Real` was actually observed there. 13 verified observations |
| Python float repr is not an Idris literal | `1e-10` → "Undefined name e", so `MatrixRank`'s test did not compile | `dlit`: the mantissa always carries a `.` |
| A bignum real is not a Double | `MatrixRank`'s `PossibleIssues` example is a 24-digit matrix whose last entry is `9.00000000000000000001` — rank 3 at that precision, rank 2 as machine reals, which is the entire point of the example. `typeOf` called both `Real` | `typeOf` gives `BigReal` for a non-`MachineNumberQ` real, which does not parse as an Idris scalar, so such an observation is reported but never drafted from or run |
| An unparseable input shape counted as "not widened" | a matrix whose rows differ summarises as `List[List[Integer]|List[Integer|Rational]]` — the union is at row level, not leaf level, so `parse_shape` returns None and the old `if sh and …` fell through, running WL's exact Hilbert matrix against a Double wrapper | unknown means "not a test" |
| `concrete` compared unlike with unlike | the exactness check called `concrete(…)` while the position's base was inferred with `arg=True` | both use `arg=True` |

Net effect on the 14: before, 8 self-verified (one of them, `Transpose`,
silently wrong), 2 drafted but with no qualifying test, 2 mismatches, 1 test
that did not compile and 1 mining run lost entirely. After: **10
self-verified, 4 correctly refused, 0 mismatches, 0 failures**. Observation
counts fell as the exclusions tightened (`Norm` 2→1, `StandardDeviation` 8→7, `Sort` 9→4): fewer tests, but
every remaining one is a genuine cross-check rather than a replay WL's own
answer cannot survive. Counts were already documented as unstable — calibrate
on the drafted type.

**One honest-accounting note.** `MatrixRank`'s mismatch was chased through
three wrong hypotheses (rationals, then unparseable shapes, then precision)
before the real cause showed up in WL's own example text. Each hypothesis was
a real bug and each fix stands, but the lesson is to read the mined `src` of
the failing observation first, not the inference code.

**WL facts found here** (15.0.1, Linux):
- `Divisors[0]` is **unevaluated** (0 has infinitely many divisors), so
  `divisors : Integer -> Maybe (List Integer)` and `fromWLMaybe`'s shape
  check gives `Nothing` with no hand-written guard — the "unevaluated means
  Nothing" convention doing its job.
- `FactorInteger[0]` is `{{0, 1}}` and `FactorInteger[1]` is `{{1, 1}}`, both
  perfectly representable, so `factorInteger` is total and unguarded. An
  earlier guard returning `[]` for 0 was inventing an answer WL does give.
- `Norm[{}]` is unevaluated (`Norm::nvm`), which is what `Vect (S n)` states.
- `Tally` returns `{{elem, count}, …}` and a WL two-element list **is** an
  Idris pair (`conv[dPair[d1_, d2_], {a_, b_}]`), so `List (a, Nat)` needs no
  glue.
- `Partition[list, k]` drops the remainder, so every block has exactly k
  elements; `Partition[{1,2}, 4]` is `{}`.
- `Union` takes no ordering function, unlike `Sort`, so the polymorphic trap
  cannot be dodged by passing Idris `compare` in — the element type is
  restricted to `WLNum` instead.

**Drafted, verified, not promoted:** `stringSplit : String -> String ->
List String` (4 observations). It has no natural home yet — a one-function
`Wolfram.Text` is thin — so it is left in `build/drafts/StringSplit/`.

### Finishing conformance (2026-11-27)

Build step 2 closed: **110/111**, the only failure the WL walk stall in
`prelude/bind001`. Nothing in the codegen changed. The work was one decision,
one real runtime bug and two exclusions that were not what they claimed.

**The decision (with the user): the 300 s cap is a runaway guard, not a
performance claim.** `scripts/conformance.sh` says so in its own comment --
the Idris runner has no per-test timeout, so one hang blocked a whole run for
90 minutes -- and our differential suite already uses 900 s for the same job.
`contrib/json_001` always produced **correct output**; it only exceeded that
guard. So a test that is merely slow now gets its own measured limit from
**`conformance/timeouts.txt`**, which the script prepends to that test's copy
of its `run` script (we run from our own copy of the tree, and none of those
scripts has a shebang). The default stays 300 s for the other 110, and an
explicit `WOLFDRIS_TIMEOUT` in the environment overrides the default but
**not** a per-test entry: a measured fact about one test should not be
silently overridable by a preference.

Rejected: raising the global cap (a stalled test would then burn 900 s of a
thread slot, which `bind001` demonstrably does), and optimising into the cap
-- see the next paragraph for why that was not reachable.

**`DoublePow` was the wrong lever, and this file said it was the right one.**
Plan item 4 recorded "a `DoublePow` fast path, or direct style" for
`json_001`. Counting op-table call sites in the generated program:

| sites | op |
|---|---|
| 5 | `Sub`/`Int` |
| 5 | `Add`/`Int` |
| 2 | `Mul`/`Int` |
| 1 each | `StrHead`, `StrCons`, `ShiftR`/`Bits16`, `Mod`/`Int`, `Div`/`Int` |

**Zero `Double` call sites of any kind.** The test round-trips 55,296
characters through JSON `show`/`parse` and never touches a float. Profiled on
a 500-character copy: 1.21M calls, ~2,420 per character (~134M for the real
test), the top being `Text.Lexer.Core.scan` 65k, `Prelude.== Eq Char` 28k,
`Text.Parser.Core.doParse` 17k. **No primitive appears anywhere near the
top.** It is flat CPS call overhead inside Idris's lexer and parser -- library
code we do not control. Direct style (est. 1.3--1.5x, see "Speed") from
448--494 s lands at 330--380 s, so optimising into a 300 s cap was not
reachable either. Also checked: **no `step` call sites**, so concurrency did
not regress it.

**Timing, and a correction to this file.** Measured on Linux: **325 s** in the
full run under `--threads 4`, **448 s** and **494 s** standalone. The
previously recorded 346 s (2026-11-23) is below everything measured since;
treat it as stale. That the *contended* run was the fastest rules contention
out as the cause of the spread. What does cause it is unexplained; the walk
stall is the suspect, not an established one. The 900 s limit is chosen with
that spread in mind.

**`getNProcessors` was a real divergence dressed as a host difference.**
`base/system_info001` was excluded with the reason "compares with WSL
`nproc`; Windows kernel counts differently". It failed on native Linux too --
*expected 8, given 4*. Idris's `idris2_getNProcessors` is
`sysconf(_SC_NPROCESSORS_ONLN)` on Unix and `GetSystemInfo`'s
`dwNumberOfProcessors` on Windows: both count **logical** processors. We
answered `$ProcessorCount`, which counts **physical cores** -- 4 against
`nproc`'s 8 here. The runtime now reads `/proc/cpuinfo` on Unix and
`NUMBER_OF_PROCESSORS` on Windows, memoised, with `$ProcessorCount` as the
fallback (macOS would take it today). **WL fact:** `/proc` files report size
0, so `Import["/proc/cpuinfo", "Text"]` is unreliable on them; `ReadString`
is not. The Windows path is **unverified** -- it needs the other machine.

**Two exclusions were Windows-only.** `chez/chez017` (prints `currentDir`)
and `base/system_info_os001` (expects `os == "unix"`) fail only because the
Windows machine runs the compiler in WSL and the kernel on Windows. Both pass
against a native Linux kernel, so they moved to
**`conformance/exclude-windows.txt`**, applied only when `WOLFRAMSCRIPT` ends
in `.exe` -- the same test `scripts/run-wl` uses to decide whether a path
needs converting, so the two cannot disagree about which kernel is in play.
Excluding them everywhere was hiding two real passes.

**`conformance/baseline.txt` now holds no entries.** Kept rather than deleted,
so adding one is a visible decision. `prelude/bind001` deliberately stays out
(it would hide a future real regression there), so it reports as a regression
on every run -- that is the intent, not noise to be silenced.

**The lesson worth keeping.** Three of the four items here were *recorded
wrong in this file*: the lever for `json_001`, the reason `system_info001` was
excluded, and the reason the other two were. Each had been written down once,
plausibly, and then believed. A line in this file is evidence of what someone
concluded, not of what is true -- re-measure before building on one.

### Speed (2026-10-24)

Measured on the three "too slow" conformance tests (scaled-down copies,
`scripts/profile.sh` for call counts):
- **~14 s of every run is the WL kernel starting** (`wolframscript -code 1`
  alone takes that long). Every test pays it.
- **Cost is per-call overhead, linear in the work.** Rough WL 15.1 costs
  per iteration of a CPS loop: bare tail call 1.25 µs, extra lifted call
  1.85, continuation closure 2.8, constructor + `Switch` 3.7. The tests
  make ~15 calls per list cell (bind001), ~120 per pair check (newints),
  ~2,700 per character (json_001's lexer).
- **Fixed: Int wrapping recomputed `2^63` and `2^64` on every call** —
  29 µs per Int64 op vs 1.2 µs with constants computed once per width
  (`wrapS`/`wrapU` in the runtime) plus an in-range fast path.
- **Done: unbounded primitives are inlined** (`inlineOp` in `Emit.idr`):
  Integer `+ - *`, Neg and bitwise ops on all integer types, integer/Char
  comparisons, String `==`, `StrAppend`, `StrLength`. A table call costs
  ~0.9 µs more. Every inlined form computes exactly what the runtime's
  `op` definition does; everything else still goes through the table,
  whose catch-all crashes.
- Result: newints-style work ~2× faster, json ~1.3×, bind ~1.1×; full
  newints estimated ~340 s, json_001 ~530 s; bind001 is borderline (290–330 s against the 300 s limit).
- **Fixed 2026-10-30: the `op` table's dispatch was slow for ops defined
  late** (found in the ODE step). WL tries a symbol's SubValues rules one
  by one: with 364 of them a `Double` op cost ~35 µs, the same rule in a
  symbol of its own 5.3 µs. (The earlier "~0.9 µs per table call" was
  measured on early-defined integer ops.) Now, at the end of the table,
  every `op[keys…][args] := rhs` rule moves to a fresh symbol
  (`opFn123[args] := rhs`), reached through a DownValue `op[keys…] =
  opFn123`, which WL looks up by hash; only the catch-all crash stays a
  SubValue, so a missing primitive still fails loudly. Definitions stay
  written as before. WL 15.1: Double multiply 35 → 4.8 µs, `DoubleSin`
  37 → 9.7, Int64 add 6.5 → 3.2, `Div` Integer 9.9 → 4.5, `DoublePow`
  132 → 85 (its 40-digit path is the rest). 3-body ODE callback, 10
  periods: 15.7 → 6.4 s. `scripts/profile.sh` counts ops through a
  DownValue of `op` accordingly.
- **Not done (decided with the user): direct style for non-recursive
  leaf functions** (~1.35 µs saved per call, est. 1.3–1.5× more). Do it
  together with readable mode, or when a real program needs the speed:
  it's the same hook (see "Readable WL output").

### Primary reference: the in-tree JavaScript backend

Closer to us than chez: dynamic, strict target with no tail-call guarantee,
consuming `NamedCExp`. Its `Compiler.ES.TailRec` pass (tail recursion →
loops, including mutual recursion) is the prior art for step 4.

### Why wrappers instead of accepting shallow library types

WL functions return plain lists, so any value-dependent shape information is
lost at every library call:

```
Vect 5 Int  →  Select  →  Vect ??? Int
```

Fix: wrap, measure, re-establish the invariant as a dependent pair.

```idris
select : (a -> Bool) -> Vect n a -> (p ** Vect p a)
```

This is the deal the project is making: **we reuse WL's implementations and
write the types ourselves.** Good trade — `Solve` and `NDSolve` are decades of
work we could not reproduce; a wrapper around them is a few lines.

Write wrappers lazily, as programs need them. Five wrappers is enough for a
real program. Do NOT attempt a complete typed stdlib up front.

### Wrappers check where cheap, assert only where they must

Measuring makes a fact *checked*, not asserted: `select` measures `p`.
Where a wrapper claims a shape (`Sort` keeps length `n`), check it at runtime
and crash loudly on mismatch rather than `believe_me` it. This shrinks the
trusted base toward "the marshalling is correct" instead of "every wrapper is
correct".

### Naming wrappers (decided with the user, 2026-10-30)

**A wrapper takes the WL name, first letter lowercased** (`FindRoot` →
`findRoot`, `NDSolve` → `nDSolve`, `LinearSolve` → `linearSolve`); the
user prefers short names, and a VS Code extension is to colour library
names as "built-in" (see "Plan"). **Keep the `wl` prefix only where the
plain name would clash:**
- with the Prelude or common base modules: `wlMap`, `wlSort`,
  `wlLength`, `wlGroupBy` (Data.List);
- with an Idris keyword: `wlTotal` (`total`);
- **one-letter names**: `wlD`, `wlN` — a lowercase name unknown in a
  type (`Vect n Double`) is an automatic implicit, so a global `n` or
  `d` would collide with users' signatures.

Our own helpers that aren't a WL function keep descriptive names
(`sample`, `table`, `validateRows`, `taylor`, `exportPlot`). Rejected:
capitalised names (`FindRoot` — in Idris capitals mean types and
constructors, and a capitalised name in a pattern is a constructor), a
qualified `import Wolfram as WL` (more to type), changing Idris's naming
rules (would need a compiler fork; breaks the standard library).

**Polymorphic trap:** `Sort` on `Vect n a` with opaque `a` would sort by WL's
canonical order of the tagged-constructor representation, not Idris `Ord`.
Pass the Idris comparison closure in (`Sort[list, cmp]`), or restrict such
wrappers to primitive element types.

## Known limits — accept these, don't try to fix them

- **The trusted base is large.** Every wrapper asserts a fact the checker
  cannot verify. A wrong wrapper silently invalidates every proof built on it.
  Idris's own stdlib is small and verified; ours is large and asserted.
  (Runtime checks, above, reduce but don't remove this.)
- **Shape only.** A wrapper can assert `Sort` returns the same length. It
  cannot prove the result is *sorted* — WL builtins are black boxes with no
  source to analyze. Beyond shape, it's assertion all the way down.
- **Builtin totality is asserted, not proved.** Same reason. This is what
  Idris does for its own primitives, so it's legitimate — just trust, not
  proof.
- **No signed zero.** WL has no `-0.0` (`Sign[-0.]` is `0`). Accepted
  divergence from IEEE.
- **No interactive stdin** under `wolframscript -file` (see stdin above).
- **On the Windows machine, the program runs on Windows, not in WSL.**
  `currentDir` is a Windows path, `prim__os` is `"windows"`, processor
  count is Windows' (the host's logical processors, which WSL's `nproc`
  normally reports too), WSL environment variables aren't visible, and the
  kernel's stderr is merged into stdout. None of this applies on native
  Linux, where `prim__os` is `"unix"` (see Toolchain → Linux).
- **Transcendental functions use WL's implementations**, chez uses C libm;
  they agreed on everything tested, but last-ulp differences are possible.
- **Slow.** Generated code will be far slower than chez — WL function-call
  overhead on every small Idris function. Fine: Idris orchestrates, heavy
  compute happens inside WL library calls. Don't optimize early.

## Build order

1. ✅ **Done 2026-10-21** — hello world plus 5 differential tests pass
   (`scripts/test.sh`). **Hello world end to end.** Minimal codegen, smallest possible runtime,
   one `.idr` file that compiles to `.wl` and prints. This is the real
   go/no-go checkpoint — a couple of weekends, and it proves the whole chain.
   Hidden hurdle: `putStrLn` reaches output via the prelude's `%foreign`
   declarations, which name C/Node functions. Every *reachable* foreign
   needs a spec our backend accepts, or compilation fails (that's how JS
   behaves). Either map known `C:` names (`idris2_putStr`, …) to runtime
   functions, as chez does, or attach `wolfram:` specs with `%foreign_impl`.
   API facts for this step: [docs/idris-backend-api.md](docs/idris-backend-api.md).
2. ✅ **Done 2026-11-27** — **Runtime library in WL.** The bulk of the work (see below).
   **Progress 2026-10-22:** all primitives, `Double` with IEEE semantics,
   stdin, IORefs/arrays done; 8/8 differential tests pass.
   **Conformance 2026-10-22:** Idris's own test suite runs against us
   (`scripts/conformance.sh`, [docs/conformance.md](docs/conformance.md)):
   **96/108 pass**; after step 4: **97/108**; after the speed work: **97–98/108**; after the op-table dispatch fix (2026-10-30): **99/108** (newints, bind001 now in time); after Data.Buffer (2026-11-01): **103/108**; after processes (2026-11-21): **106/108**, the same 106/108 on native
   Linux (2026-11-23, no regressions); **107/108 after concurrency
   (2026-11-25)**, `golden001` passing; **110/111 after the conformance
   close-out (2026-11-27)**, which is this step done — see "Finishing
   conformance" below. The denominator grew because three tests excluded as
   host differences turned out not to be. The one remaining failure,
   `prelude/bind001`, is a WL behaviour, not ours — see "A sporadic stall
   walking deep expressions" below.
3. ✅ **Done 2026-10-24** — **FFI + first wrappers.** Marshalling both
   directions; `Total`, `Map`, `Select`, `Length`, `Sort`. See "FFI
   marshalling".
4. ✅ **Done 2026-10-24 (before step 3)** — **Deep recursion / tail calls.**
   Full CPS + closure conversion; see "CPS + closure conversion".
5. **Grow the wrapper library** as real programs demand it. Mining notes:
   [docs/wrapper-mining.md](docs/wrapper-mining.md).
   **First program 2026-10-24:** typed linear algebra + polynomial
   fitting (`Wolfram.LinAlg`, `tests/polyfit`; see "FFI marshalling").
   **Paclets 2026-10-24:** the same code callable from WL notebooks
   (`Wolfram.Export`, `scripts/paclet.sh`; see Distribution → "Paclets").
   **Symbolic math 2026-10-25:** `Wolfram.Symbolic`, `Wolfram.Calculus`,
   `tests/symbolic` (see "Symbolic math" under FFI marshalling).
   **Data 2026-10-25:** typed records from CSV/JSON, `Wolfram.Data`,
   `tests/data` (see "Data" under FFI marshalling).
   **Paclets round 2 2026-10-30:** IO exports, records and symbolic
   expressions from notebooks (`tests/paclet2`; Distribution → Paclets).
   **Paclet archives 2026-11-27:** `scripts/paclet.sh --archive` and
   [docs/distribution.md](docs/distribution.md) — the installable
   `.paclet` file and the install doc (Distribution → Paclets, round 3).
   **ODEs 2026-10-30:** `Wolfram.ODE` (NDSolve/DSolve, the first WL-side
   handle), `tests/ode` (see "Differential equations" under FFI
   marshalling).
   **Wrapper draft generator 2026-11-27:** `scripts/wrapper-draft.sh`
   mines a WL function and writes a self-verifying draft wrapper plus a
   test, calibrated against the wrappers we wrote by hand (see "Wrapper
   draft generator").
   **Library growth 2026-11-27:** 14 wrappers promoted from mined drafts
   (`Wolfram.Stats`, `Wolfram.NumberTheory`, additions to `Wolfram.List`
   and `Wolfram.LinAlg`), `tests/wrappers2`, and seven generator bugs the
   batch exposed (see "Growing the library with the generator").

### Plan (agreed with the user, 2026-10-30), in order

1. **Wrapper rename** to the naming convention above — done 2026-10-30.
2. **Editor setup** — done 2026-11-01, working in the user's VS Code.
   The user is new to Idris (reading *Type-Driven Development with
   Idris*, written for Idris 1; the Idris 2 docs have a chapter-by-chapter
   "Updates Required" section). Atom, which the book recommends, is
   discontinued.
   - **`idris2-lsp` has no tags and no 0.8.0 branch.** Built commit
     `5d46d6e` with LSP-lib `ca77e80` (both cloned to `~/src`): the LSP
     source is identical from `8134454` (pins an Idris 25 commits before
     v0.8.0) to `800fe94` (pins one 29 after), so it builds against
     v0.8.0. `idris2 --install-with-src lsp-lib.ipkg`, then `make
     install` → `~/.idris2/bin/idris2-lsp` (reports `Idris2 API: 0.8.0`).
     ~4 min. Checking needed the full Idris history
     (`git fetch --unshallow` in `~/src/Idris2`).
   - **The server needs an `.ipkg`** found from the file's folder upward;
     our tests have none. Hence **`playground/`** (`playground.ipkg`:
     `depends = base, contrib, wolfram`), a place for the user to try
     Idris with the editor working. Open that folder, not the repo root.
   - VS Code: WSL extension, open the folder through WSL, **trust the
     folder** (Restricted Mode disables extensions), extension
     `bamboo.idris2-lsp` installed in WSL. Hover shows the full origin
     (`Wolfram.LinAlg.linearSolve : …`); case split works (Ctrl+.).
   - **`AGENTS.md` is recreated by Codex**, a copy of CLAUDE.md, when it
     imports Claude Code sessions (`~/.codex/external_agent_session_imports.json`).
     The user keeps it; `.gitignore` has it and `.claude/`.
   - Driving WSL from Git Bash: `wsl.exe … bash -c '…'` re-expands `$VARS`
     on the Linux side; write a script file and run `wsl.exe -d Ubuntu --
     bash /mnt/c/…/script.sh` (as for PowerShell).
   - **`import Wolfram`** (added 2026-11-01, user's wish: "any function at
     my fingertips") re-exports every module (`import public`) except the
     opt-in `Symbolic.Unsafe`; the topic modules still import one by one.
     The names coexist without clashes (checked in `playground/`).
3. **Highlighting extension** — done 2026-11-01, working in the user's
   VS Code. `editor/vscode/` (plain JS, no dependencies), built by
   `scripts/vscode-extension.sh` → `editor/vscode/build/
   wolfdris-highlight.vsix`, installed with `code --install-extension`
   from Windows. Rebuild and reinstall after adding wrappers.
   - **Colour decided with the user: coral red** `#E8735A` (dark themes),
     `#B4432A` (light), no italic; settings `wolfdris.highlight.*`.
     Wolfram's brand red as a mnemonic; softer than pure red so it isn't
     read as an error, and free in the default dark theme.
   - **Decorations, not a TextMate grammar**: idris2-lsp sends semantic
     tokens, which would override grammar scopes; decorations draw on top.
     `extensionKind: ["ui", "workspace"]` — it runs in the Windows UI and
     colours files in WSL windows.
   - `gen_names.py`: lowercase names after `export`/`public export` in
     `lib/src` (same line or next), **minus every name the Idris Prelude
     also declares** (read from `~/src/Idris2/libs/prelude`): `sin`,
     `exp`, `log`, `pi`, but also `euler` and `apply`. Comments and
     strings are skipped; it matches names, so a local `table` is
     coloured too. No Node in WSL: `package_vsix.py` writes the `.vsix`
     zip and manifest itself.
4. ✅ **Done 2026-11-27** — **Runtime gaps:** `Data.Buffer` — done
   2026-11-01 (see "Buffers"); processes — done 2026-11-21 (see
   "Processes"); concurrency — done 2026-11-25 (see "Concurrency";
   `golden001` passes); `json_001` — done 2026-11-27 (see "Finishing
   conformance"), and **not by optimising**: it was never slow enough to
   fail Idris, only our own guard. The `DoublePow` fast path recorded here
   as a candidate was **wrong for this test** — it calls no `Double`
   primitive at all.
5. ✅ **Done 2026-11-27** (see "Wrapper draft generator") —
   **Wrapper draft generator:** given a WL function, read
   `SyntaxInformation`, `Options` and the documentation examples (see
   [docs/wrapper-mining.md](docs/wrapper-mining.md)), run the examples
   in fresh contexts with time limits, and write a draft wrapper
   (`%foreign`, guessed signature, `Maybe` where failures were seen,
   comments with the observations) **plus the examples as tests**. A
   person reviews it and adds the dependent facts. Maybe use
   `Compile`TypeEnvironment` for numeric ground truth. Guesses are
   drafts, never trusted: mined signatures are too narrow and miss
   exactly the facts wrappers exist to state.

**Next up (as of 2026-11-27, after finishing conformance).**
Build steps 1--4 are done; step 5 (grow the wrapper library) is open-ended by
design. Choices put to the user, not yet decided:
- ✅ **Shareable v0.1** — done 2026-11-27: `scripts/paclet.sh --archive` and
  [docs/distribution.md](docs/distribution.md). See "Round 3" under
  Distribution → Paclets.
- **`Wolfram.Parallel`** — real parallelism for **pure** functions, over
  `ParallelMap`: a wrapper, not a runtime change. The measurements under
  "Concurrency" are what rule it in — a pure function shares nothing, so it
  never pays the 13.7 ms a shared access costs, and the precondition is
  visible in the type (`a -> b`, not `a -> IO b`). Unlike concurrency it
  gives real wall-clock speedup, bounded by the processor count (8 logical
  on the Linux machine). Medium effort, no plan mode. Open: amortising the
  11 s subkernel launch, getting a `Clo` across the link, and whether Wolfram
  Engine's free licence allows subkernels (this machine is Professional
  with `$MaxLicenseSubprocesses` `Infinity`) — which matters for shipping.
  **Offered three times and passed over each time**; listed for completeness,
  not recommended again unless the user raises it.
- **Direct style for non-recursive leaf functions** — the deferred
  performance hook (~1.35 µs per call, est. 1.3–1.5x) and the same hook
  readable output needs. No longer has a conformance test riding on it (see
  "Finishing conformance"), so it is now a pure performance choice. High
  effort, plan mode.
- Concurrency gaps left deliberately (see "Concurrency"): yields in
  `sleepSec`/`sleepMicro`/`procWait`, which would stop a sleeping thread
  blocking the rest.
- **Verify on the Windows machine.** The `getNProcessors` fix's Windows path
  (`NUMBER_OF_PROCESSORS`) and `conformance/exclude-windows.txt` were written
  here and have only been tested against a Linux kernel.

Smaller, noted: notebook exports of ODE solutions (`InterpolatingFunction`
back to WL), macOS support, readable WL output (still deferred). Rough
horizon estimated with the user: ~4 sessions to a complete backend (**met
2026-11-27**), ~10 to something shareable, 15–20 to a broad tool.

## The runtime is the bulk of the work

WL must host Idris's execution model:

- Tagged constructors and pattern matching on them
- Closures with correct environment capture
- Strings — source: the [Idris 2 backend cookbook](https://idris2.readthedocs.io/en/latest/backends/backend-cookbook.html),
  String section. Its warning against "diverging from the Idris
  representation" is about **nullability**: an Idris string always has a
  value, unlike host strings where NULL can be one. Its advice is a
  conversion layer between the host's strings and the runtime. For us: WL
  strings are never null, so native WL strings are fine inside the runtime;
  the conversion layer lives at the FFI boundary, where a WL call can return
  `Null`, `Missing[...]`, `$Failed` or a non-string — check and convert or
  crash there, never let it leak in as an Idris `String`. The cookbook also
  says strings are UTF-8 encoded at the FFI level, which matters only when
  marshalling bytes (e.g. `ByteArray`), not for WL's code-point strings.
  What must match beyond that is the *behavior* of the string primitives
  (`Length`, `Head`, `Tail`, `Index`, `Cons`, `Append`, `Reverse`, `Substr`).
- Primitive operations (plan below)
- `IO` and the effect world

None individually hard; a dozen-odd pieces that each must be right. Bugs here
surface as wrong answers in generated code, not clean errors.

**Namespace:** generated code and runtime live in their own context so Idris
names can't collide with `System\`` symbols (`List`, `Plus`, …). Keep runtime
data off heads with `Listable`/`Flat`/`Orderless` attributes.

### Primitives: one runtime function per (op, type)

Never emit raw WL arithmetic. Idris's primitive ops (`PrimFn`: `Add`, `Sub`,
`Mul`, `Div`, `Mod`, shifts, bitwise, comparisons, ~10 string ops, `Double`
math, casts, `BelieveMe`, `Crash`) and primitive types (`Int`, `Int8`–`Int64`,
`Bits8`–`Bits64`, `Integer`, `Double`, `Char`, `String`) are both finite.
Implemented as the `WolfdrisRT`op[...]` SubValues table in
`support/wolfram/runtime.wl` (see Codegen design). **All `PrimFn`s are
implemented as of step 2** (2026-10-22): integer arithmetic, comparisons,
shifts and bitwise ops; the 8 string ops; `Double` arithmetic, comparisons
and math; all casts. Shifts/bitwise follow chez: `ShiftL` wraps for
bounded types, `ShiftR` is arithmetic, `BAnd`/`BOr`/`BXOr` never wrap.

Behavior below verified on WL 15.0.1 (cloud) and 15.1.0 (local).

- **Fixed-width ints: compute exact, then wrap.** WL never overflows
  (`BitShiftLeft[2^62, 2]` is `2^64`).
  ```wolfram
  wrapU[n_][x_] := Mod[x, 2^n]                      (* Bits8..Bits64 *)
  wrapS[n_][x_] := Mod[x + 2^(n-1), 2^n] - 2^(n-1)  (* Int8..Int64, Int *)
  primAddInt64[a_, b_] := wrapS[64][a + b]
  ```
  `Integer` needs no wrapping.
- **Division: Euclidean, as in chez.** The remainder is always ≥ 0 — not
  truncating, not floor (they differ for negative divisors:
  `-7 div -2 = 4`, `-7 mod -2 = 1`). `Integer`/`Int`/`IntN` div is
  Euclidean then wrapped; `BitsN` div is plain quotient; `Mod` is always
  Euclidean. WL, checked against the chez code:
  `euclidMod[a_, b_] := Mod[a, Abs[b]]`,
  `euclidDiv[a_, b_] := (a - Mod[a, Abs[b]])/b`. Details:
  [docs/idris-backend-api.md](docs/idris-backend-api.md). Division by zero →
  runtime crash, not `ComplexInfinity`.
- **Double: the hard one.** WL has no IEEE special values:

  | Op | IEEE expects | WL gives |
  |---|---|---|
  | `1e308 * 10` | `Infinity` | bignum `1.0*^309` (silently leaves machine precision) |
  | `1.0 / 0.0` | `Infinity` | `ComplexInfinity` + message |
  | `0.0 / 0.0` | `NaN` | `Indeterminate` + message |
  | `sqrt(-1.0)` | `NaN` | `0. + 1.*I` |
  | `log(0.0)` | `-Infinity` | `Indeterminate` |
  | `-0.0` | signed zero | `0` |

  **As built (step 2), byte-identical to chez in `tests/doubles`:**
  - A Double is a WL machine real, or WL's own `Infinity`, `-Infinity`,
    `Indeterminate` (NaN) — not invented symbols: WL's symbolic arithmetic
    then gets ∞−∞, ∞·0, 1/∞, NaN propagation right for free.
  - Every result goes through `toDouble`; special inputs to math functions
    and all `pow` special cases (C99 rules) are handled explicitly.
  - Comparisons use **exact** values (`SetPrecision[x, Infinity]`): WL's
    `==` and `<` on machine reals have a tolerance (`0.1+0.2 == 0.3` is
    `True` in WL).
  - `pow` computes at 40 digits and rounds.
  - `show` (= chez `number->string`): shortest digits that round-trip;
    plain notation iff 1e-3 ≤ |x| < 1e10, else `d.ddde<n>` (`1e10`,
    `1.2e-4`); subnormals get chez's `|<bits>` suffix (`5e-324|1`);
    specials print `+inf.0`, `-inf.0`, `+nan.0`. Matched chez on 6000
    random bit patterns.
  - Double literals are emitted as `digits`*^exp` (backtick = machine
    precision), from the compiler's own `show`.

  **WL numeric pitfalls found (all confirmed on 15.1.0):**
  - **`N[rational]` is not correctly rounded** — it disagreed with chez's
    `exact->inexact` on 558/3000 random rationals (e.g. `N[10^-23]`). Use
    `fromExact` (exact ties-to-even via `BitLength`/`Round`, built as
    `(m 2^-52) * 2.^e2`) for every rational → Double conversion.
  - **`ImportByteArray[..., "Real64"]` gets every subnormal wrong** (the
    smallest comes back as `0``323.3`, not a machine number). Subnormals
    are built with `SetPrecision[k 2^-1074, MachinePrecision]` instead.
  - **`2.^1024.` returns a finite value** (`1.7976931348622732*^308`), not
    an overflow — hence `pow` at extended precision.
  - `SetPrecision` to subnormals emits `General::munfl` to stdout; wrap
    numeric conversions in `Quiet`.
- **String/Char: mostly free.** WL strings are Unicode code points like
  Idris's (`StringLength["aα☃"]` is 3). String primitives map to `StringTake`,
  `StringJoin`, `StringReverse` etc. with bounds checks. `Char` is an integer
  code point (`ToCharacterCode["α"]` is `{945}`).

## Testing: differential against chez

Compile the same `.idr` with chez and with Wolfdris, diff stdout. Idris 2's
own `tests/` tree has expected outputs per backend — reuse it as a free
conformance suite. This is the main answer to four-suspect debugging.

Write the primitive edge-case programs first, one per primitive type:
`minBound`/`maxBound`, overflow, negative division, NaN/Infinity propagation,
`show` output. These are the silent-wrong-answer bugs.

## Risks

- **Recursion depth is a correctness issue, not a performance one.** Idris
  code is deeply recursive and assumes tail calls don't grow the stack.
  WL *partly* handles this — its evaluator rewrites some tail calls in place,
  counting against `$IterationLimit` instead of the stack. Measured (10^5
  countdown, `$IterationLimit = Infinity`; WL 15.0.1 cloud kernel, then
  re-verified identically on local WL 15.1.0 Windows `wolframscript`):

  | Tail call form | Result |
  |---|---|
  | direct `f[k_] := f[k-1]` | ✅ |
  | inside `If` | ✅ |
  | inside `With` | ✅ |
  | inside `Which` | ✅ |
  | inside `Switch` | ✅ |
  | pure `Function` | ✅ |
  | mutual recursion | ✅ |
  | after `CompoundExpression` (`(a; f[k-1])`) | ❌ recursion limit |
  | inside `Module` | ❌ recursion limit |
  | non-tail (`1 + len[r]`) | ❌ fails at depth 1024 |
  | 100,001-deep nested `cons[...]` data | ✅ builds and re-evaluates |

  **Resolved by step 4 (CPS + closure conversion, see above).** Raising
  `$RecursionLimit` alone was unsafe: C stack per limit unit depends on
  code shape (40,000 crashed the kernel for one shape; 20,000 was clean for
  all tried), hence the backstop value 10,000.

  Correction (2026-10-23): hitting the limit does **not** reliably abort
  the whole evaluation — `TerminatedEvaluation["RecursionLimit"]` is often
  returned as a value and evaluation continues (e.g. `{1, deep, 2}` →
  `{1, TerminatedEvaluation[…], 2}`). The runtime's message handler +
  `runMain` now turn it into a clean crash.
- **Version churn.** The backend links against Idris compiler internals
  (`Core.TT`, `Compiler.Common`), which are not version-stable. Mitigations:
  pin the Idris version, keep the backend small, consume the lowest-level IR
  tolerable — simpler IRs churn less.

  **Pinned version: Idris 2 v0.8.0** (release tag, 2025-10-31). Pin release
  tags, not `main` commits: releases are roughly yearly, so upgrades are
  deliberate events, the docs (backend cookbook) match released code, and
  "build v0.8.0" is reproducible for contributors. Relevant v0.8.0 change:
  `CONS`/`NIL`/`JUST`/`NOTHING`-tagged constructors become
  `_builtin.CONS` etc., so the backend can reliably spot list/`Maybe` shapes
  for marshalling.

  **Upgrade policy:** move only to a new release, and only once the
  differential test suite passes on it. Never track `main`. Exception: a
  specific `main` fix we need — then pin that exact commit and record why
  here.

  **Verified 2026-10-21:** v0.8.0 builds cleanly under WSL Ubuntu 26.04
  with Chez Scheme 10.0.0 (see Toolchain → Setup).
- **Four-suspect debugging.** Codegen, runtime, FFI, or the Idris program
  itself. Build good tracing early; differential tests (above) localize most
  bugs.

## Toolchain

All inside WSL, from the repo (`/mnt/c/localDocs/Repos/Wolfdris`):

```bash
# one-time: Idris 2 v0.8.0 + compiler API (see Setup below)
scripts/build-idris.sh

# build the backend -> build/exec/wolfdris, and install the wolfram package
scripts/build.sh

# optional: idris2-lsp for the editor, pinned commits (~4 min)
scripts/build-lsp.sh

# compile a program -> build/exec/foo.wl (wrapper sets IDRIS2_DATA)
scripts/wolfdris --cg wolfram Foo.idr -o foo

# run it (Windows wolframscript from WSL)
"/mnt/c/Program Files/Wolfram Research/WolframScript/wolframscript.exe" -file "$(wslpath -w build/exec/foo.wl)"

# differential tests vs chez: all of tests/*/Main.idr, or name some
scripts/test.sh [name...]

# Idris 2's own test suite against us (~10 min; see docs/conformance.md)
scripts/conformance.sh [--only "chez/chez001 base/data_list001"]

# any long run: stop and report if output and CPU stop moving
scripts/watch.sh --stall 300 -- scripts/conformance.sh

# where does a slow program spend its calls? (counts per function / primitive)
scripts/profile.sh build/exec/foo.wl [args...]

# a paclet from a library program (main = Wolfram.Export.library [...])
scripts/paclet.sh Main.idr Name outdir
scripts/paclet.sh --archive --version 1.0.0 Main.idr Name dist   # + a .paclet file

# draft a wrapper for a WL function -> build/drafts/<Name>/ (gitignored)
scripts/wrapper-draft.sh LinearSolve
```

**Long runs: never wait silently.** Run long jobs under
`scripts/watch.sh` (catches *silent* hangs: no output growth, no Linux CPU,
no CPU in Wolfram kernels started by the run) *and* with
`WOLFDRIS_TIMEOUT` (catches busy infinite loops; enforced inside the
kernel). Killing wolframscript from WSL doesn't stop the Windows kernel, so
after a killed run check for orphaned `wolfram` processes — by start time,
so as not to kill a live run.

Test layout: `tests/<name>/Main.idr`, plus an optional `tests/<name>/input`
piped to both programs as stdin; the script compiles with chez and
Wolfdris, strips `\r`, diffs stdout. To add a test, add a directory.
**Golden tests:** if `tests/<name>/expected` exists, chez is skipped (it
can't run `wolfram:` foreigns), the program is compiled with `-p wolfram`,
and its output is diffed against that file. Make them self-checking where
possible (`wlSort xs == sort xs`).
Idris test-writing gotchas: float literals need a `.` (`1.0e9`, not `1e9`);
unannotated literals default to `Integer`; long tuples of overloaded
literals hit the ambiguity-depth limit — use typed lists.

**Gotchas found while building step 1:**
- The Idris driver **exits 0 when code generation fails** (type errors
  do exit nonzero). Check that the output file exists; `test.sh` does.
- `wolframscript` **merges the kernel's stderr into stdout**, so runtime
  crash messages appear in stdout (and in test diffs). Exit codes pass
  through (`Exit[3]` → 3).
- `wolframscript` output uses CRLF line endings on Windows.
- `-code` prints the final result (`Null`); `-file` doesn't.
- From PowerShell 5.1, embedded `"` in native-exe arguments get stripped;
  call `wolframscript.exe -code '...'` from bash instead.

### Setup (verified 2026-10-21)

Step-by-step for a fresh machine: [docs/new-machine.md](docs/new-machine.md).

Windows host, everything Idris runs in **WSL 2 (Ubuntu 26.04)**:

- Packages: `chezscheme build-essential git libgmp-dev` (Chez Scheme 10.0.0
  builds Idris 2 v0.8.0 fine).
- Idris: `scripts/build-idris.sh` clones v0.8.0 to `~/src/Idris2`,
  bootstraps from Chez, self-hosts, and runs `make install-api`. Installs to
  `~/.idris2` (on `PATH` via `~/.bashrc`). The source tree is readable from
  Windows at `\\wsl.localhost\Ubuntu\home\<user>\src\Idris2`.
- **Wolfram: use the Windows install from WSL** — no Linux Wolfram needed.
  `wolframscript.exe` is at
  `/mnt/c/Program Files/Wolfram Research/WolframScript/wolframscript.exe`;
  pass it Windows paths via `wslpath -w` (Linux files become
  `\\wsl.localhost\...`, which works). Local version: WL 15.1.0. The Wolfram
  MCP kernel is 15.0.0 — test generated code with `wolframscript`, not MCP.
- Build in the Linux filesystem (`~/...`), not `/mnt/c` — much faster.
- Driving WSL from PowerShell: quoting `bash -c '...'` through PowerShell
  breaks easily. Write a script file and run
  `wsl.exe -d Ubuntu -- bash /mnt/c/.../script.sh`; set `$env:WSL_UTF8='1'`
  so `wsl.exe` output isn't UTF-16.

### Linux (second machine, verified 2026-11-23)

Also builds and runs on **native Linux** (Linux Mint 22.3 / Ubuntu 24.04
base, native WL 15.0.1) — no WSL, no Windows. 20/20 differential tests and
106/108 conformance, the same tests failing as on Windows. Differences:

- **The runtime needed no changes.** It already branched on
  `$OperatingSystem`: `shellCall` uses `/bin/sh -c`, `osName[]` gives
  `"unix"`. Checked identical to Windows: stdin arrives in
  `$ScriptInputString` and not as a stream (`OpenRead["stdin"]` still
  fails), and **still as raw UTF-8 bytes, one per character**, so
  `decodeUTF8` is unchanged; `wolframscript` still drops script arguments
  starting with `-`, so `WOLFDRIS_ARGS` is still needed.
- **`prim__os` is `"unix"`**, so the Windows limits above don't apply.
- **`WOLFRAMSCRIPT` auto-detects**: `scripts/run-wl` and `scripts/test.sh`
  default to a `wolframscript` on `PATH`, else the Windows install.
  `run-wl` already skipped `wslpath` for a runner not ending in `.exe`.
- **`tests/processes` is OS-aware** instead of cmd-only: the null device,
  reading an environment variable and printing the working directory
  branch on `isWindows`, and the not-found exit code is only checked for
  being nonzero (cmd gives 1, sh 127). One `expected` serves both
  platforms, so the test now covers Linux *and* Windows.
- **`scripts/paclet.sh` and `scripts/profile.sh` had been committed
  without the executable bit** (mode 100644). On `/mnt/c` this never
  showed: WSL's DrvFs reports every file as executable. On a Linux
  filesystem the paclet tests failed with "Permission denied". Fixed with
  `git update-index --chmod=+x`; check the mode when adding a script.
- **`scripts/watch.sh` needs no change.** Its `powershell.exe` probe for
  Wolfram-kernel CPU is inert here, but `groupCpu`'s `ps -g` selects by
  *session*, and the kernel runs in the same session as the test script
  (its own process group: `wolframscript` → `WolframKernel`), so its CPU
  is already counted. On Windows the kernel is outside the Linux process
  tree, which is why the probe exists.
- Chez Scheme **9.5.8** (Ubuntu's) bootstraps v0.8.0 fine; Idris's
  `10.0.0 or greater` requirement is macOS/Apple Silicon only.
  `libgmp-dev` puts the header at
  `/usr/include/x86_64-linux-gnu/gmp.h`, not `/usr/include/gmp.h`.
- **Much faster**: the kernel starts in **3.55 s** against ~14 s for
  Windows `wolframscript.exe` from WSL, and every program run pays it.
  Full differential suite 263 s (was ~13 min), conformance 1020 s (was
  ~55 min).
- **`wolframscript` races on its own config file.** After a threaded
  conformance run, `~/.config/Wolfram/WolframScript/WolframScript.conf`
  held a duplicated `WOLFRAMSCRIPT_AUTHENTICATIONPATH` line and the
  fragment `rnel` (the tail of a `WOLFRAMSCRIPT_KERNELPATH` line) —
  interleaved writes from concurrent `wolframscript` processes. Every run
  then printed `Failed to open configuaration file at path: ...` four
  times, and because the kernel's stderr is merged into stdout **every
  test failed on output**, with the program's own output still correct
  below it. Fix: rewrite the file with one valid line per key (the valid
  keys are listed by `wolframscript -configure`); removing it entirely
  also silences the warning. Suspect this first if every test suddenly
  fails with identical extra leading lines.

## Distribution

Asymmetric, and favorably so:

- **Running compiled output**: needs only Wolfram Engine + the generated `.wl`
  + the runtime library. No Idris, no Chez Scheme, nothing to link.
- **Target: ship as a paclet** ([docs/distribution.md](docs/distribution.md)).
  Wrap generated code + runtime, expose entry
  points, and WL users call it from a normal notebook without knowing Idris
  was involved. This is the version where the project has users beyond us.
  Needs marshalling at the boundary so callers get ordinary lists and numbers,
  not tagged constructors.
- **Building from source**: needs the full Idris chain. Contributors do this;
  users don't.

### Paclets (implemented 2026-10-24)

```idris
fitEntry : Nat -> List Double -> List Double -> Either String (List Double)
main = library [ fn3 "fit" "fit[d, xs, ys] fits ..." fitEntry, ... ]
```
```bash
scripts/paclet.sh Main.idr PolyFit outdir      # outdir/PolyFit/{PacletInfo.wl, Kernel/PolyFit.wl}
```
```wolfram
PacletDirectoryLoad["outdir/PolyFit"]; Needs["PolyFit`"]; PolyFit`fit[3, xs, ys]
```
- **Exports are registered in `main`** (decided with the user):
  `Wolfram.Export` — `fn1`/`fn2`/`fn3 name usage f`, `library [...]`.
  `Marshal` picks every conversion from the real Idris types, so the
  codegen needs no type knowledge. Rejected: `%export "wolfram:…"` (Idris
  v0.8.0 has it, only JS uses it; the codegen only sees erased code, so it
  would have to read types out of the checker's state).
- **Entry points take plain lists and check them into `Vect`s**
  (`exactLength`, measuring), returning `Either String a`: `Right v` → `v`,
  `Left msg` → `Failure["IdrisError", <|"MessageTemplate" -> msg|>]`.
  Wrong arity, arguments `fromWL` rejects, `idris_crash`, `exit` and stack
  overflow give the same kind of `Failure`; the kernel carries on.
- **Library mode** (`--directive library --directive package=Name`, set by
  `paclet.sh`): the codegen prepends `$library`/`$package`,
  `BeginPackage["Name`"]; EndPackage[]`, ends with `runLibrary[main]`, and
  renames `WolfdrisGen`` → `Name`Gen``, `WolfdrisRT`` → `Name`RT`` (all
  occurrences, strings included — the runtime's own `Begin[...]` and the
  `wolfram:` specs must follow). So several Idris paclets, even built with
  different runtimes, load into one kernel (tested). The runtime then sets
  **no globals** (`$HistoryLength`, `$IterationLimit`, `$RecursionLimit`,
  `$Messages`, `$Output` options); each call runs in `callIdris`, which
  `Block`s the limits and `$Messages = {}` and catches crashes. The
  overflow handler only acts inside calls.
- Test: `tests/paclet` (driver mode in `test.sh`: `paclets` lists the
  names to build, `driver.wl` loads and calls them, output vs `expected`),
  including globals-unchanged and two-paclets-side-by-side checks.

**Round 2 (2026-10-30): records, IO and expressions from notebooks.**
`tests/paclet2` builds "SalesTools" and drives it like a notebook.
- **`IO` exports**: `fnIO1..fnIO3` (runtime `makeExportIO` →
  `callbackNIO`): apply the arguments, then run the action with the world
  token, `act[WolfdrisRT`world, idK]` (an `IO` value is its PrimIO
  function; `IORes` is erased — no codegen change was needed). Output goes
  to the notebook; crashes are still `Failure`s.
- **Records from notebook data** work through `Marshal` composition
  (`List Sale` ← a list of associations; extra keys ignored, missing
  `Maybe` fields are `Nothing`), and come back as associations.
- **Error positions**: a failing list element reports its position
  (`indexErr`), e.g. `fromWL: item 4: region: unknown region "Mars"`.
  This replaced the old `(Integer expected, got x)` suffix for lists.
- **Symbolic arguments in the caller's own symbols** (decided in the
  plan): a non-`System`` symbol from WL becomes a variable named by its
  full name (`Global`x` ↔ `Var "Global`x"`), while plain names
  (`var "x"`) stay private in `WolfdrisVar``. So `deriv[x^2 Sin[x], x]`
  answers in the notebook's `x`. A symbol with a value is substituted
  before the call, as with any WL function (`x = 5; deriv[x^2, x]` is
  `deriv[25, 5]`) — documented, not prevented. `varName` gets a
  variable's name for exports that take "the variable".

**Round 3 (2026-11-27): installable archives — "shareable v0.1".** The gap
between "works on our two machines" and "someone else can try it" was never
the generated code: it was that a paclet existed only as a *directory*, which
a recipient has to be told how to `PacletDirectoryLoad`. `scripts/paclet.sh
--archive` now also writes `Name-Version.paclet`, the single file a user
installs, and [docs/distribution.md](docs/distribution.md) is the install doc.
A recipient needs **Wolfram Engine or Mathematica and nothing else** — the
runtime is already inlined, and the installed paclet is exactly two files
(`PacletInfo.wl`, `Kernel/Name.wl`, ~40 KB for `tests/paclet`).
- **`--archive` is opt-in**, because it costs a kernel run (~4 s Linux, ~14 s
  Windows) and `scripts/test.sh` builds four paclets. Metadata comes from
  flags (`--version`, `--description`, `--creator`, `--license`,
  `--wolfram-version`), which go **before** the three positional arguments so
  they cannot be confused with the Idris options that follow them. `--creator`
  and `--license` are omitted unless given: the script has no business
  asserting who wrote someone's code or under what licence.
- **`"WolframVersion" -> "15.0+"` by default** — the versions Wolfdris is
  tested against. Earlier kernels are untested, not known to fail, and
  claiming `14.0+` is the caller's decision, not the script's.
- **No path conversion needed.** The archive step runs a generated
  `.archive-<name>.wl` placed *in the output directory*, which finds the
  paclet relative to `$InputFileName`. `scripts/run-wl` already converts the
  script path for a Windows kernel, so nothing else has to be. This avoids the
  env-var route `scripts/wrapper-draft.sh` uses (`WRAPPER_FN`/`WRAPPER_OUT`
  are not in `WSLENV`, so that path is unverified on Windows).
- **The test loads the archive, not the directory** (`tests/paclet`): a
  `paclets` line may now carry paclet.sh options
  (`PolyFit2 --archive --version 2.0.0`), and `driver.wl` extracts the archive
  and `PacletDirectoryLoad`s the extracted tree. So the shipping path is
  exercised end to end without `PacletInstall` writing into the user's
  `$UserBasePacletsDirectory` — a test has no business doing that. The
  extraction happens **before** the `$ContextPath` baseline is taken, because
  `ExtractArchive` loads `ArchiveTools`` contexts of its own.

**WL paclet facts (15.0.1), each verified here:**
- Installing a **higher** version replaces the installed one (`PacletFind`
  then shows only the new one). Installing the **same** version gives
  `$Failed` and `PacletInstall::samevers`; bump the version or pass
  `ForceVersionInstall -> True`.
- A **`PacletDirectoryLoad`ed paclet counts as installed** for that
  same-version check, so a `PacletInstall` in the same kernel fails — and
  `PacletUninstall` cannot remove it (`PacletUninstall::nodelete`, not in the
  standard repository). `PacletDirectoryUnload` or a new kernel.
- `PacletInstall`'s `"InstallLocation"` does **not** take a directory path
  (`$Failed`), so there is no sandboxed install; extracting the archive is the
  only way to load one without touching the user's repository.
- An archive extracts to `Name-Version/`, not `Name/`.
- `PacletObject[File["…paclet"]]` reads the metadata straight out of the
  archive, which is what the test asserts.

## Conventions

### Working on this project (the user's standing preferences)

Moved here from Claude Code's per-machine memory on 2026-11-21, ahead of a
move to another machine.
- **Claude does the coding; the user reviews at checkpoints** and makes
  the design calls.
- **Before every new step, phase or question put to the user, state the
  recommended effort level and whether to use plan mode** (yes/no and
  why). Plan mode for design-heavy steps (representations, codegen
  structure, FFI, concurrency) or when new information challenges a
  recorded decision; not for toolchain, tests or routine wrappers. Effort:
  medium for mechanical work, high for codegen/runtime, xhigh/max only for
  a specific hard bug or design problem. Claude can't set its own effort;
  the user changes it in the picker. After an approved plan, record the
  decisions here.
- **Subagents are pre-authorised** for any Wolfdris work.
- **Git:** commit on a new branch named after the step, stage files by
  name (never `git add -A`), then ask before fast-forwarding `main`. The
  user does all pushes to GitHub.
- **Long jobs: never wait silently.** Every long run gets a timeout that
  really stops it (`WOLFDRIS_TIMEOUT`; WSL's `timeout` leaves the Windows
  kernel running), a stall watchdog (`scripts/watch.sh`) and a stated
  expected duration; check proactively if it overruns. Before killing
  "orphaned" `wolfram` processes, check by start time which run they
  belong to.
- The README must keep saying that all code and docs were generated by an
  LLM (Claude).

### General

- Wolfram Language unless specified otherwise.
- Append design decisions to this file as they're made. Its value is that it
  accumulates — every session starts cold from what's written here.
- Reference material for later build steps goes in `docs/` and is linked
  from here, to keep this file focused.
