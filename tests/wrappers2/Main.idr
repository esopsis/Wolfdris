module Main

import Data.List
import Data.Vect
import Wolfram

-- Golden test (wolfram only): see `expected`.
--
-- Wrappers promoted from mined drafts. Where an Idris equivalent exists the
-- test checks against it rather than against recorded output, so a wrong
-- wrapper fails rather than being enshrined.

approx : Double -> Double
approx x = floor (x * 1000000.0 + 0.5) / 1000000.0

-- Idris references to check the WL answers against.
diffsL : List Integer -> List Integer
diffsL (x :: y :: rest) = (y - x) :: diffsL (y :: rest)
diffsL _ = []

tallyL : Eq a => List a -> List (a, Nat)
tallyL [] = []
tallyL (x :: xs) = (x, 1 + cast (length (filter (== x) xs)))
                     :: tallyL (filter (/= x) xs)

chunks : Nat -> List a -> List (List a)
chunks 0 _ = []
chunks k xs = case splitAt k xs of
  (blk, rest) => if length blk == k then blk :: chunks k (assert_smaller xs rest) else []

trialPrime : Integer -> Bool
trialPrime n = n > 1 && not (any (\d => n `mod` d == 0) factorsToTry)
  where
    factorsToTry : List Integer
    factorsToTry = filter (\d => d * d <= n) (map cast [2 .. integerToNat n])

ipow : Integer -> Nat -> Integer
ipow _ 0 = 1
ipow b (S k) = b * ipow b k

m23 : Matrix 2 3
m23 = [[1.0, 2.0, 3.0], [4.0, 5.0, 6.0]]

sample : Vect 8 Double
sample = [2.0, 4.0, 4.0, 4.0, 5.0, 5.0, 7.0, 9.0]

main : IO ()
main = do
  -- Transpose: against Data.Vect.transpose
  printLn (wlTranspose m23)
  printLn (wlTranspose m23 == transpose m23)
  printLn (wlTranspose (wlTranspose m23) == m23)
  -- MatrixRank
  printLn (matrixRank m23)
  printLn (matrixRank (the (Matrix 3 3) [[1.0,2.0,3.0],[2.0,4.0,6.0],[1.0,1.0,1.0]]))
  -- Norm: against the definition
  printLn (norm (the (Vect 3 Double) [3.0, 4.0, 0.0]))
  printLn (approx (norm sample) == approx (sqrt (sum (map (\x => x * x) sample))))
  -- Differences: n + 1 in, n out, and against the Idris version
  printLn (differences (the (Vect 5 Integer) [1, 4, 9, 16, 25]))
  printLn (toList (differences (the (Vect 5 Integer) [1, 4, 9, 16, 25]))
             == diffsL [1, 4, 9, 16, 25])
  printLn (differences (the (Vect 2 Double) [1.5, 0.25]))
  -- Union: against sort . nub
  printLn (wlUnion (the (List Integer) [3, 1, 2, 3]) [5, 1, 4])
  printLn (wlUnion (the (List Integer) [3, 1, 2, 3]) [5, 1, 4]
             == sort (nub ([3, 1, 2, 3] ++ [5, 1, 4])))
  printLn (wlUnion (the (List Double) []) [])
  -- Tally: first-appearance order, against the Idris version
  printLn (tally (the (List Integer) [7, 3, 7, 7, 1, 3]))
  printLn (tally (the (List Integer) [7, 3, 7, 7, 1, 3]) == tallyL [7, 3, 7, 7, 1, 3])
  printLn (tally (the (List String) ["b", "a", "b"]))
  -- Partition: every block has exactly k elements
  printLn (wlPartition 3 (the (List Integer) [1 .. 8]))
  printLn (map toList (wlPartition 3 (the (List Integer) [1 .. 8]))
             == chunks 3 [1 .. 8])
  printLn (wlPartition 0 (the (List Integer) [1, 2, 3]))
  printLn (wlPartition 4 (the (List Integer) [1, 2]))
  -- Statistics
  printLn (approx (variance sample))
  printLn (approx (standardDeviation sample))
  printLn (approx (standardDeviation sample * standardDeviation sample)
             == approx (variance sample))
  printLn (approx (correlation sample (map (\x => 2.0 * x + 1.0) sample)))
  printLn (approx (correlation sample (map (\x => negate x) sample)))
  printLn (map approx (quantile sample 0.5))
  printLn (map approx (quantile sample 0.0))
  printLn (quantile sample 1.5)
  printLn (quantile sample (-0.5))
  -- Number theory: against trial division
  printLn (map primeQ (the (List Integer) [1, 2, 3, 4, 17, 91, 97]))
  printLn (map primeQ (the (List Integer) [1, 2, 3, 4, 17, 91, 97])
             == map trialPrime [1, 2, 3, 4, 17, 91, 97])
  printLn (filter primeQ (the (List Integer) [1 .. 40]) == filter trialPrime [1 .. 40])
  printLn (divisors 36)
  printLn (divisors 36 == Just (filter (\d => 36 `mod` d == 0) [1 .. 36]))
  printLn (divisors (-12))
  -- 0 has infinitely many divisors; WL leaves Divisors[0] unevaluated
  printLn (divisors 0)
  -- but FactorInteger does answer for 0 and 1, so those are not guarded
  printLn (factorInteger 0)
  printLn (factorInteger 1)
  printLn (factorInteger 360)
  printLn (product (map (\(p, e) => ipow p e) (factorInteger 360)) == 360)
  printLn (factorInteger 97)
