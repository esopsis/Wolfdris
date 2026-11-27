||| Typed wrappers around Wolfram Language integer functions.
module Wolfram.NumberTheory

import Wolfram.FFI

%default total

%foreign "wolfram:PrimeQ"
prim__primeQ : WLExpr -> WLExpr

%foreign "wolfram:Divisors"
prim__divisors : WLExpr -> WLExpr

%foreign "wolfram:FactorInteger"
prim__factorInteger : WLExpr -> WLExpr

||| Whether n is prime (`PrimeQ`).
|||
||| The spec is the plain function, not `Boole[PrimeQ[#]] &`: `fromWL`
||| converts WL's True/False itself (the runtime's
||| `conv[dBool[], True] := 1`). CLAUDE.md's rule that a Bool-returning
||| foreign must give 0/1 is about a `%foreign` whose Idris return type is
||| `Bool` directly, which bypasses the marshalling; wrapping this one in
||| `Boole` pre-converts to 1 and `fromWL` then rejects it.
export
primeQ : Integer -> Bool
primeQ n = fromWL (prim__primeQ (toWL n))

||| The positive divisors of n, ascending (`Divisors`), or Nothing for 0.
||| A negative n has the same divisors as its absolute value.
|||
||| 0 has infinitely many divisors and WL leaves `Divisors[0]` unevaluated,
||| which `fromWLMaybe`'s shape check turns into Nothing on its own -- the
||| "unevaluated means Nothing" convention, so there is no hand-written
||| guard here inventing an answer.
export
divisors : Integer -> Maybe (List Integer)
divisors n = fromWLMaybe (prim__divisors (toWL n))

||| The prime factorisation of n as (prime, exponent) pairs, ascending
||| (`FactorInteger`). A WL two-element list is an Idris pair, so this needs
||| no glue. For negative n the first pair is (-1, 1); 0 gives [(0, 1)] and
||| 1 gives [(1, 1)], which are WL's own answers.
|||
||| The argument is `Integer`, not `Double`: `FactorInteger` takes integers
||| and rationals and does not evaluate on a real. A draft mined from WL's
||| examples widened this position to `Double` and its generated test then
||| called `FactorInteger[0.375]`.
export
factorInteger : Integer -> List (Integer, Nat)
factorInteger n = fromWL (prim__factorInteger (toWL n))
