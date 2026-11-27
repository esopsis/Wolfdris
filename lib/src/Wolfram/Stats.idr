||| Typed wrappers around Wolfram Language descriptive statistics.
|||
||| WL's statistics are partial on short input: the sample standard
||| deviation of a single point is undefined, and a quantile of nothing has
||| no value. Those are facts about length, so the types carry them and the
||| wrappers are total -- `Vect (S (S n))` is "at least two", which is
||| exactly the domain WL has.
|||
||| Drafts mined from WL's own documentation examples proposed
||| `Maybe Double` for every function here, from observations that did not
||| evaluate and carried no failure message. Those observations are the
||| short inputs. The dependent type is what removes the `Maybe`.
module Wolfram.Stats

import Data.Vect
import Wolfram.FFI

%default total

%foreign "wolfram:StandardDeviation"
prim__standardDeviation : WLExpr -> WLExpr

%foreign "wolfram:Variance"
prim__variance : WLExpr -> WLExpr

%foreign "wolfram:Correlation"
prim__correlation : WLExpr -> WLExpr -> WLExpr

%foreign "wolfram:Quantile"
prim__quantile : WLExpr -> WLExpr -> WLExpr

||| The sample variance of at least two values (`Variance`, dividing by
||| n - 1).
export
variance : Vect (S (S n)) Double -> Double
variance xs = fromWL (prim__variance (toWL (toList xs)))

||| The sample standard deviation of at least two values
||| (`StandardDeviation`, the square root of `variance`).
export
standardDeviation : Vect (S (S n)) Double -> Double
standardDeviation xs = fromWL (prim__standardDeviation (toWL (toList xs)))

||| The Pearson correlation of two series of the same length
||| (`Correlation`). Equal lengths hold by construction, which is the other
||| way WL's own examples failed.
export
correlation : Vect (S (S n)) Double -> Vect (S (S n)) Double -> Double
correlation xs ys
    = fromWL (prim__correlation (toWL (toList xs)) (toWL (toList ys)))

||| The q-quantile of a non-empty sample (`Quantile`), or Nothing if q lies
||| outside [0, 1].
|||
||| This is the one `Maybe` here that survives review: a length type cannot
||| exclude a bad q, and WL's examples do show the genuine failure
||| (`Quantile::nquan`).
export
quantile : Vect (S n) Double -> Double -> Maybe Double
quantile xs q = fromWLMaybe (prim__quantile (toWL (toList xs)) (toWL q))
