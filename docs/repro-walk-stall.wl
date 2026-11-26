(* A minimal reproduction of the sporadic deep-expression walk stall.
   Pure Wolfram Language: no Idris, no packages, no Wolfdris runtime.
   See "A sporadic stall walking deep expressions" in CLAUDE.md.

   Build a chain of inert 3-ary expressions by tail recursion, then walk it
   counting cells. The walk costs ~1.3 us/cell normally. Sporadically -- in
   roughly a sixth of attempts on WL 15.0.1, Linux -- one walk instead runs
   ~100x slower or does not finish, while an identical walk moments later is
   fast again.

   Run it a few times, and run the variants: the stall does not follow the
   size, the binding form, the amount of allocation churn, or memory use.
   A fresh kernel doing a single walk has never stalled here (6/6 fast).   *)

$IterationLimit = Infinity;
ClearAll[Con, mk, len];
mk[0, acc_] := acc;
mk[n_, acc_] := mk[n - 1, Con[1, n, acc]];
len[c_, k_] := Switch[c[[1]], 0, k, 1, len[c[[3]], k + 1]];

walk[c_] := TimeConstrained[Round[First[AbsoluteTiming[len[c, 0]]], 0.001], 30, "STALL"];

Print["n       via symbol   in Function   in With   in Module   in Block"];
Do[
  Module[{chain = mk[n, Con[0]]},
    Print[n, "   ",
      walk[chain], "   ",
      TimeConstrained[Round[First[AbsoluteTiming[Function[c, len[c, 0]][chain]]], 0.001], 30, "STALL"], "   ",
      TimeConstrained[Round[First[AbsoluteTiming[With[{c = chain}, len[c, 0]]]], 0.001], 30, "STALL"], "   ",
      TimeConstrained[Round[First[AbsoluteTiming[Module[{c = chain}, len[c, 0]]]], 0.001], 30, "STALL"], "   ",
      TimeConstrained[Round[First[AbsoluteTiming[Block[{c = chain}, len[c, 0]]]], 0.001], 30, "STALL"]];
  ],
  {n, {75000, 150000, 300000, 600000}}];
