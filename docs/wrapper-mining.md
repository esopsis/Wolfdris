# Wrapper mining

Notes for step 5 (growing the wrapper library). Linked from `CLAUDE.md`.

## WL documentation mining

Useful for drafting wrapper types — mine what a function actually accepts and
returns, then write the Idris type by hand. Verified working.

`WolframLanguageData[name, "DocumentationExampleInputs"]` returns example
inputs grouped by doc section as `RawBoxes[Cell[BoxData[...]]]`.

```wolfram
held = Replace[cell,
  RawBoxes[Cell[BoxData[b_], ___]] :> ToExpression[b, StandardForm, HoldComplete]];
calls = Cases[held, HoldPattern[f[zz___]] :> HoldComplete[f[zz]], {0, Infinity}];
```

Then `Replace[call, HoldComplete[f[zz___]] :> <|"in" -> typeOf /@ {zz},
"out" -> typeOf[f[zz]]|>]` to evaluate and record.

On `Total`: 29 observations, ~20 clean. The rank-reduction behavior
(`Array[Int,{3,3}] -> Array[Int,{3}]`) is directly readable from the data.

**Gotchas, all hit during the prototype:**

- `RawBoxes` is `HoldAllComplete`, which shields patterns in a *downvalue*
  definition. Use `Replace` on the expression, not `toHeld[pattern] := ...`.
- `HoldPattern[f[...]]` with `f` a local variable does **not** substitute.
  Inject with `With[{f = Symbol[name]}, ...]`.
- A `RuleDelayed` RHS replaced *inside* `HoldComplete` is inserted
  unevaluated, so side effects never fire. Use `Cases` to pull matches out
  where they can evaluate.
- Examples share a global namespace and leak assignments between sections.
  Evaluate each group in a fresh context — skipping this caused most of the
  prototype's noise.
- Wrap everything in `TimeConstrained`.

Mined signatures are **systematically too narrow** — they reflect whatever the
doc examples happened to cover. Treat as drafts for human review, never as
authoritative.

## Also worth harvesting: compiler type environment

`Compile\`TypeEnvironment["Current"]` is a real object and `Compile\`TypeJoin`
exists. The compiler must have curated signatures for builtins since
`FunctionCompile` needs them — potentially useful ground truth for wrapper
types. Caveat: these are signatures over machine types (`Integer64`,
`Real64`, packed arrays), so they cover the numeric subset, not general WL.

**Status: not harvested.** The accessor API wasn't found on a first attempt;
`tenv["FunctionTypeLookup"]` and `tenv["getAbstractTypes"]` are both wrong.
Try `Names["Compile\`*"]` and reading the paclet source.

## Verified mechanics (2026-11-27)

The pipeline above is implemented in `scripts/mine-wrapper.wl`, driven by
`scripts/wrapper-draft.sh`. All three metadata sources work under plain
`wolframscript -file`, not just through MCP: `SyntaxInformation[Select]` is
`{"ArgumentsPattern" -> {_, _., _.}}`, `Length[Options[NDSolve]]` is 16, and
`WolframLanguageData[name, "DocumentationExampleInputs"]` returns in ~1.4 s.

**The shape of the example data.** Each section maps to a list of *cell
sequences*, and each sequence must be evaluated in order, because later cells
depend on earlier ones. `Flatten[Values[cells], 1]` gives the sequences.

**Five traps, each of which silently produced wrong observations.** The first
is the `HoldPattern`/local-variable one already recorded above; it bit again
even with the note in front of us. The others are new:

| Trap | What happens |
|---|---|
| `Extract[held, {1}, Hold][[1]]` | **releases the hold.** Arity was then computed from the *evaluated* result — `LinearSolve` was reported as arity 20. Use `Replace[held, HoldComplete[_[a___]] :> Hold[a]]`: `Length` of that is the arity, and `[[i]]` evaluates argument `i` alone. |
| `MatchQ[res, f[___]]` as a test for "unevaluated" | **the pattern evaluates first.** `Sort[___]` evaluates to `___`, so *everything* matched and all 36 `Sort` observations were misread as failures — which would have fabricated a `Maybe` for it. `Reverse` behaves the same way; `Total`, `Select` and `LinearSolve` do not, so the bug is silent and function-dependent. A head test is needed. |
| a head test *alone* | **still misreads a constructor-like result.** `Head[Quantity[3, "Meters"]] === Quantity` and its arguments equal its input, so an unevaluated call and a normal result are indistinguishable. Also require `(List @@ res) === args` — which correctly clears `SparseArray[{1 -> 1.}]`, whose arguments differ — and *report* the remaining ambiguity rather than concluding from it. |
| `%` | **does not work under `wolframscript -file`.** The kernel never numbers an input line (`$Line` stays 1), so `Out[]` is `Out[0]`, which is undefined — and comes back as a symbolic `Out[0]` rather than an error, poisoning the observation invisibly. Substitute the prior results explicitly, with `Rule`: a `RuleDelayed` RHS replaced inside `HoldComplete` is inserted unevaluated (the gotcha above, again). `Out` is `Protected`, so emulating a cell session by assigning `Out[i]` is not an option. |
| any sentinel in the prior-results list | **flows back in as data through `%`.** A timed-out or skipped cell's placeholder reached a later call three times over, in three different disguises (a string, a symbol, `Null`), each time producing a fake "unevaluated" observation with a domain message. Use one marker and check for it in exactly one place. |

**Doc examples run on the real machine.** `Sort`'s examples create a file;
others plot, deploy or fetch. Stray `Print` output and unrelated functions'
messages both reach stdout *through* `Quiet`, so
`Block[{$Output = {}, $Messages = {}}, ...]` is mandatory (the precedent is
`runtime.wl`'s own `$Messages = {}`). The miner also skips any cell mentioning
an exporting, writing, process-starting or network symbol, and skips the
`Applications`, `InteractiveExamples` and `NeatExamples` sections. Verified:
a full mining run leaves `git status` clean.

**Messages are the failure signal, and they need classifying.** An
argument-domain message (`LinearSolve::matrix`, `Sort::normal`) reports a call
the Idris type statically excludes, so it is *not* evidence that the function
is partial; a genuine-failure message (`LinearSolve::nosol`) is. `LinearSolve`'s
21 usable observations include 4 that did not evaluate: 2 with `::nosol`, 1
with only `::modp`, 1 silent. Drafting `Maybe` from the raw count would have
been right here by luck; for the next function it will not be.

**Observation counts are not stable** — 29 for `Total` in the prototype above,
25 later, 21 after the section filter. Calibrate on the *drafted type*, never
on a count.

**`fromWL` for `Double` accepts exact WL integers and rationals**
(`{1,2,3}` → `[1.0, 2.0, 3.0]`, `{3/14, 5/28}` → `[0.214…, 0.178…]`), so
widening a mixed numeric position to `Double` is safe. `Rational` has no
`Marshal` instance, so it has nowhere narrower to go.

**A mined example is not automatically a test of a widened wrapper.** WL's
examples mostly use exact integer matrices; for a singular or underdetermined
system exact and machine arithmetic genuinely disagree, and one `LinearSolve`
example is exactly inconsistent (WL returns nothing) but solvable
approximately — so the `Double` draft answers `Just …` where WL answered
nothing. Those observations are recorded as evidence, commented out, rather
than run.

## Running it on functions nobody chose (2026-11-27)

The calibration above re-derived wrappers we had already written by hand. That
proves the generator reproduces known answers; it says nothing about functions
nobody had thought about. Running it over 14 unwrapped functions found seven
bugs, all recorded in CLAUDE.md under "Growing the library with the
generator". The three that matter for anyone mining WL:

- **An `Abort[]` from a documentation example escapes `TimeConstrained` *and*
  `Quiet`.** `StringSplit`'s examples call `ImportString[…, "CSV"]`, which
  aborts on this machine; the script ends with `$Aborted` and every
  observation already gathered is lost. `CheckAbort` per cell is mandatory,
  not defensive. Note the side-effect skip list named `Import` but not
  `ImportString`, so enumerating risky symbols is not a substitute.
- **`MachineNumberQ` matters.** `MatrixRank`'s `PossibleIssues` example is a
  24-digit matrix whose last entry is `9.00000000000000000001`: rank 3 at
  that precision, rank 2 in machine reals. A `typeOf` that calls both `Real`
  loses exactly the distinction the example exists to show, and the draft is
  then tested against an answer it cannot give.
- **A matrix whose rows differ does not summarise as a nested leaf type.**
  It comes out as `List[List[Integer]|List[Integer|Rational]]`, with the
  union at row level, so any parser that expects `List[...[leaf]]` returns
  nothing for it. Treating that "unknown" as benign is what ran an exact
  Hilbert matrix against a Double wrapper.

**And the structural limit, which is not a bug.** Self-verification cannot
catch a draft inferred from too little evidence, because the observations it
is tested against are the same ones it was inferred from. `Transpose` drafted
a flat result for a function that nests, from the only two mappable
observations it had, and its generated test passed. The answer is a minimum
evidence count, not a better test.
