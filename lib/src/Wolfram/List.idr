||| The first typed wrappers around Wolfram Language list functions.
|||
||| Each one converts its arguments with `toWL`, calls the WL builtin, and
||| re-establishes what the type promises: lengths are measured or checked,
||| never assumed.
module Wolfram.List

import Data.Vect
import Wolfram.FFI

%default total

%foreign "wolfram:Select"
prim__select : WLExpr -> WLExpr -> WLExpr

%foreign "wolfram:Map"
prim__map : WLExpr -> WLExpr -> WLExpr

%foreign "wolfram:Sort"
prim__sort : WLExpr -> WLExpr -> WLExpr

%foreign "wolfram:Length"
prim__length : WLExpr -> WLExpr

%foreign "wolfram:Total"
prim__total : WLExpr -> WLExpr

||| The elements satisfying the predicate (`Select`). How many there are is
||| measured, not known in advance.
export
select : Marshal a => (a -> Bool) -> Vect n a -> (p ** Vect p a)
select p xs
    = let ys : List a = fromWL (prim__select (toWL (toList xs)) (toWL p)) in
      (_ ** fromList ys)

||| `Map`: the length is kept, and checked.
export
wlMap : (Marshal a, Marshal b) => (a -> b) -> Vect n a -> Vect n b
wlMap f xs = withLengthOf "wlMap" xs (fromWL (prim__map (toWL f) (toWL (toList xs))))

||| `Sort`, ordered by the Idris `Ord` instance (WL's own canonical order
||| differs, e.g. for strings). Stable, like Data.List.sort. The length is
||| checked.
export
wlSort : (Ord a, Marshal a) => Vect n a -> Vect n a
wlSort xs = withLengthOf "wlSort" xs (fromWL (prim__sort (toWL (toList xs)) (fun2 order)))
  where
    -- WL ordering functions return 1 if the arguments are in order
    order : a -> a -> Integer
    order x y = case compare x y of
      LT => 1
      EQ => 0
      GT => -1

||| `Length`.
export
wlLength : Marshal a => List a -> Nat
wlLength xs = fromWL (prim__length (toWL xs))

||| Element types `Total` can sum the way Idris would. Fixed-width integers
||| are excluded: WL's exact sum doesn't wrap around.
public export
interface Marshal a => WLNum a where

export WLNum Integer where
export WLNum Double where

||| `Total`. For Doubles the result is WL's sum, rounded to a Double.
export
wlTotal : WLNum a => Vect n a -> a
wlTotal xs = fromWL (prim__total (toWL (toList xs)))

-- ---------------------------------------------------------------------------
-- Wrappers added from drafts mined out of WL's own documentation examples
-- (scripts/wrapper-draft.sh). The generator proposed the plain-`List`
-- shapes; the length facts below are the part it cannot know.

%foreign "wolfram:Differences"
prim__differences : WLExpr -> WLExpr

%foreign "wolfram:Union"
prim__union : WLExpr -> WLExpr -> WLExpr

%foreign "wolfram:Tally"
prim__tally : WLExpr -> WLExpr

%foreign "wolfram:Partition"
prim__partition : WLExpr -> WLExpr -> WLExpr

||| `Differences`: the differences of consecutive elements, so n + 1
||| elements give n. The length is checked.
|||
||| The mined draft could only report that the result length "always
||| differs" from the input's. That it always differs by exactly one is the
||| dependent fact, and it is what makes this total.
export
differences : WLNum a => Vect (S n) a -> Vect n a
differences xs = withLengthOf "differences" (init xs)
                   (fromWL (prim__differences (toWL (toList xs))))

||| `Union`: the elements of both lists, duplicates removed, ascending.
|||
||| Restricted to numbers, because WL orders the result canonically. That
||| agrees with Idris `Ord` for numbers but not for strings ("a" < "B" in
||| WL) -- the polymorphic trap. `wlSort` passes Idris `compare` in;
||| `Union` takes no ordering function, so the element type is restricted
||| instead.
export
wlUnion : WLNum a => List a -> List a -> List a
wlUnion xs ys = fromWL (prim__union (toWL xs) (toWL ys))

||| `Tally`: each distinct element with the number of times it occurs, in
||| order of first appearance. A WL two-element list is an Idris pair, so
||| this needs no glue.
export
tally : Marshal a => List a -> List (a, Nat)
tally xs = fromWL (prim__tally (toWL xs))

||| `Partition`: consecutive blocks of exactly k elements, dropping any
||| remainder -- so every block has length k, which the type states, while
||| how many blocks there are is measured. Blocks of 0 elements are no
||| blocks at all.
export
wlPartition : Marshal a => (k : Nat) -> List a -> List (Vect k a)
wlPartition 0 _ = []
wlPartition k xs = fromWL (prim__partition (toWL xs) (toWL k))
