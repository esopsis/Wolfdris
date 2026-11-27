(* ==== Wolfdris runtime ==== *)
(* Inlined into every generated program by the Wolfdris compiler.
   Semantics follow the Idris 2 chez backend (support/chez/support.ss and
   src/Compiler/Scheme/Common.idr in Idris 2 v0.8.0). *)

(* Library mode (a paclet loaded into someone's kernel; the codegen sets
   WolfdrisRT`$library first): no global settings, no Exit. Each call from
   WL runs in callIdris, which sets the limits locally and turns crashes
   into Failure objects. Script mode (a program run by wolframscript) sets
   everything globally. *)
If[!TrueQ[WolfdrisRT`$library],
  $HistoryLength = 0;
  (* Tail calls in If/With/Switch/Function count against $IterationLimit
     instead of growing the stack, so it must be unlimited. *)
  $IterationLimit = Infinity;
  (* Without this, wolframscript prints non-ASCII as \[Name] escapes. *)
  SetOptions[$Output, CharacterEncoding -> "UTF-8"]];

Begin["WolfdrisRT`"];
(* With only System` on the path, every name below is created in
   WolfdrisRT`. Otherwise a name that already exists elsewhere on the path
   (say a user's Global`op) would be picked up and redefined. *)
WolfdrisRT`$savedContextPath = $ContextPath;
$ContextPath = {"System`"};

(* ---- Values ---- *)
(* Con[tag, fields...] is a constructor value; Con has no definitions, so
   it stays inert. *)
unit = Con[0];

(* Like chez's blodwen-error-quit: the message on stdout, then exit 1.
   crashRaw is for compiler-generated crashes (NmCrash: impossible cases,
   holes); crash is idris_crash, which chez prefixes with "ERROR: ". *)
crashRaw[msg_String] := If[TrueQ[$library], Throw[msg, idrisCrash],
  WriteString[$Output, msg <> "\n"]; Exit[1]];
crashRaw[msg_] := crashRaw[ToString[msg]];
crash[msg_String] := crashRaw["ERROR: " <> msg];
crash[msg_] := crash[ToString[msg]];

(* ---- Continuations and the entry point ---- *)
(* Generated code is in continuation-passing style (see Emit.idr): every
   call is a tail call, so Idris recursion depth doesn't grow WL's stack. *)
idK = Function[{v}, v];

(* Closures and continuations are data: Clo[code, captured...], where code is
   a lifted top-level definition taking the captured values first (see the
   CPS notes in Emit.idr for why not Function). Applying one is a tail call. *)
Clo[f_, c___][a___] := f[c, a];

(* Backstop for anything that still nests too deeply. Hitting
   $RecursionLimit doesn't stop evaluation on its own: TerminatedEvaluation
   comes back as a value and the program carries on with garbage. So a
   message handler aborts, and runMain turns that into a clean crash.
   (Exit doesn't work from inside the handler under wolframscript.) 10000
   is about half the largest limit measured to fail cleanly for every code
   shape tried; past ~40000 some shapes overflow the C stack and the kernel
   dies instead. *)
recursionLimit = 10000;
overflowed = False;
inCall = False;
(* In library mode, only overflows inside Idris code are ours *)
overflowHandler[Hold[Message[$RecursionLimit::reclim | $RecursionLimit::reclim2, ___], _]] :=
  If[!TrueQ[$library] || inCall, overflowed = True; Abort[]];
Internal`AddHandler["Message", overflowHandler];
If[!TrueQ[$library],
  $RecursionLimit = recursionLimit;
  (* WL's own messages would end up in the program's output (wolframscript
     merges stderr into stdout); set WOLFDRIS_DEBUG to see them. *)
  If[!StringQ[Environment["WOLFDRIS_DEBUG"]], $Messages = {}]];

(* WOLFDRIS_TIMEOUT (seconds) is enforced here, inside the kernel: killing
   wolframscript from WSL (e.g. with `timeout`) leaves the Windows kernel
   running. *)
timeLimit[] := With[{t = Environment["WOLFDRIS_TIMEOUT"]},
  If[StringQ[t] && StringMatchQ[t, DigitCharacter ..], FromDigits[t], Infinity]];

SetAttributes[runMain, HoldAll];
runMain[main_] := CheckAbort[
  TimeConstrained[main;, timeLimit[], killProcs[]; crash["time limit exceeded"]],
  killProcs[];
  If[overflowed, crash["stack overflow (recursion too deep)"], crashRaw["aborted"]]];

(* Library mode: running main registers the exports (Wolfram.Export). *)
SetAttributes[runLibrary, HoldAll];
runLibrary[main_] := callIdris[main;];

(* Run Idris code called from WL: the limits generated code needs, WL's
   messages hidden (as in script mode), and crashes, exit and overflows as
   a Failure, so the caller's kernel survives. A user's abort still
   aborts. *)
SetAttributes[callIdris, HoldAll];
(* The scheduler state is Block'ed too, so each call from WL starts with no
   threads and any still alive when the call returns are discarded -- as
   main returning ends a program. threadCount is deliberately *not* reset,
   so thread ids stay unique across calls. *)
callIdris[e_] := Block[{$IterationLimit = Infinity, $RecursionLimit = recursionLimit,
    $Messages = {}, inCall = True, overflowed = False,
    readyQ = {}, curThread = 0, fuel = sliceLength, timedWaiters = {}},
  CheckAbort[
    Catch[e, idrisCrash, idrisFailure[#1] &],
    If[overflowed, idrisFailure["stack overflow (recursion too deep)"], Abort[]]]];
idrisFailure[msg_String] := Failure["IdrisError",
  <|"MessageTemplate" -> StringDelete[msg, StartOfString ~~ "ERROR: "]|>];

(* ---- Integer types ---- *)
signedBits = <|"Int" -> 64, "Int8" -> 8, "Int16" -> 16, "Int32" -> 32, "Int64" -> 64|>;
unsignedBits = <|"Bits8" -> 8, "Bits16" -> 16, "Bits32" -> 32, "Bits64" -> 64|>;
intTypes = Join[{"Integer"}, Keys[signedBits], Keys[unsignedBits]];

(* Constants computed once per width: computing 2^63 on every call made
   each Int op ~25x slower (29 us vs 1.2 us on 15.1). Values already in
   range skip Mod. *)
Scan[With[{n = #, h = 2^(# - 1), m = 2^#},
    wrapS[n][x_] := If[-h <= x < h, x, Mod[x + h, m] - h];
    wrapU[n][x_] := If[0 <= x < m, x, Mod[x, m]]] &,
  {8, 16, 32, 64}];
wrap["Integer"] = Identity;
KeyValueMap[(wrap[#1] = wrapS[#2]) &, signedBits];
KeyValueMap[(wrap[#1] = wrapU[#2]) &, unsignedBits];

(* Euclidean division: the remainder is always >= 0. *)
euclidMod[a_, b_] := Mod[a, Abs[b]];
euclidDiv[a_, b_] := (a - Mod[a, Abs[b]])/b;

divByZero[] := crash["division by zero"];

Do[With[{t = t, w = wrap[t]},
    op["Add", t][a_, b_] := w[a + b];
    op["Sub", t][a_, b_] := w[a - b];
    op["Mul", t][a_, b_] := w[a b];
    (* chez does not wrap Neg *)
    op["Neg", t][a_] := -a;
    op["Mod", t][a_, b_] := If[b == 0, divByZero[], euclidMod[a, b]]],
  {t, intTypes}];

Do[With[{t = t, w = wrap[t]},
    op["Div", t][a_, b_] := If[b == 0, divByZero[], w[euclidDiv[a, b]]]],
  {t, Join[{"Integer"}, Keys[signedBits]]}];

(* chez: ShiftL wraps for bounded types; ShiftR is an arithmetic shift and
   the bitwise ops act on the (two's complement) value, none of them wrap. *)
Do[With[{t = t, w = wrap[t]},
    op["ShiftL", t][a_, b_] := w[BitShiftLeft[a, b]];
    (* Floor, not BitShiftRight: BitShiftRight[-1, 3] is 0, chez's ash gives -1 *)
    op["ShiftR", t][a_, b_] := Floor[a / 2^b];
    op["BAnd", t][a_, b_] := BitAnd[a, b];
    op["BOr", t][a_, b_] := BitOr[a, b];
    op["BXOr", t][a_, b_] := BitXor[a, b]],
  {t, intTypes}];

Do[With[{t = t},
    op["Div", t][a_, b_] := If[b == 0, divByZero[], Quotient[a, b]]],
  {t, Keys[unsignedBits]}];

(* ---- Comparisons (return Int 0/1) ---- *)
Do[With[{t = t},
    op["LT", t][a_, b_] := Boole[a < b];
    op["LTE", t][a_, b_] := Boole[a <= b];
    op["EQ", t][a_, b_] := Boole[a == b];
    op["GTE", t][a_, b_] := Boole[a >= b];
    op["GT", t][a_, b_] := Boole[a > b]],
  {t, Join[intTypes, {"Char"}]}];

(* Strings compare by code point, like chez's string<? *)
strCmp[a_String, b_String] := Module[{x = ToCharacterCode[a], y = ToCharacterCode[b], i},
  i = SelectFirst[Range[Min[Length[x], Length[y]]], x[[#]] =!= y[[#]] &, None];
  If[i === None, Sign[Length[x] - Length[y]], Sign[x[[i]] - y[[i]]]]];

op["LT", "String"][a_, b_] := Boole[strCmp[a, b] < 0];
op["LTE", "String"][a_, b_] := Boole[strCmp[a, b] <= 0];
op["EQ", "String"][a_, b_] := Boole[a === b];
op["GTE", "String"][a_, b_] := Boole[strCmp[a, b] >= 0];
op["GT", "String"][a_, b_] := Boole[strCmp[a, b] > 0];

(* ---- Strings (Char is an integer code point) ---- *)
op["StrLength"][s_] := StringLength[s];
op["StrHead"][s_] := If[s === "", crash["strHead: empty string"],
  First[ToCharacterCode[StringTake[s, 1]]]];
op["StrTail"][s_] := If[s === "", crash["strTail: empty string"], StringDrop[s, 1]];
op["StrIndex"][s_, i_] := If[0 <= i < StringLength[s],
  First[ToCharacterCode[StringTake[s, {i + 1}]]],
  crash["strIndex: index out of range"]];
op["StrCons"][c_, s_] := FromCharacterCode[c] <> s;
op["StrAppend"][a_, b_] := a <> b;
op["StrReverse"][s_] := StringReverse[s];
(* chez string-substr: clamps offset and length *)
op["StrSubstr"][off_, len_, s_] := With[{l = StringLength[s], b = Max[0, off]},
  If[b > l, "", StringTake[s, {b + 1, Min[l, b + Max[0, len]]}]]];

(* ---- Casts ---- *)
intString[x_Integer] := If[x < 0, "-" <> IntegerString[-x], IntegerString[x]];

(* The exact rational value of a decimal string like "-12.5e-3", or None
   if it isn't one. *)
decimalRegex = RegularExpression["([+-]?)([0-9]*)\\.?([0-9]*)(?:[eE]([+-]?[0-9]+))?"];
exactDecimal[s_String] := If[
  !StringMatchQ[s, decimalRegex] || !StringContainsQ[s, DigitCharacter] ||
    StringMatchQ[s, RegularExpression["[+-]?\\.?[eE].*"]],
  None,
  First[StringCases[s, decimalRegex :>
    If["$1" === "-", -1, 1] *
      FromDigits["$2" <> "$3"] / 10^StringLength["$3"] *
      10^If["$4" === "", 0, ToExpression["$4"]]]]];

(* chez cast-string-int: parse a number (truncated), 0 if it isn't one. *)
parseNumber[s_String] := Replace[exactDecimal[s], None -> 0];

validChar[c_] := 0 <= c <= 16^^d7ff || 16^^e000 <= c <= 16^^10ffff;

Do[With[{from = from, to = to, w = wrap[to]},
    op["Cast", from, to][x_] := w[x]],
  {from, intTypes}, {to, intTypes}];

Do[With[{t = t, w = wrap[t]},
    op["Cast", t, "String"][x_] := intString[x];
    op["Cast", "String", t][s_] := w[IntegerPart[parseNumber[s]]];
    op["Cast", "Char", t][c_] := w[c];
    op["Cast", t, "Char"][x_] := If[validChar[x], x, 0];
    op["Cast", t, "Double"][x_] := toDouble[x];
    op["Cast", "Double", t][x_] := If[nanQ[x] || infQ[x],
      crash["cast: Double is not finite"], w[IntegerPart[ex[x]]]]],
  {t, intTypes}];

op["Cast", "Char", "String"][c_] := FromCharacterCode[c];

(* ---- Double ---- *)
(* A Double is a machine real, or Infinity, -Infinity, or Indeterminate for
   NaN. WL doesn't do IEEE overflow, NaN or rounding on its own (e.g.
   1.*^308 * 10. is a bignum, 2.^1024. comes out finite), so every result
   goes through toDouble. Comparisons use exact values: WL's Equal and Less
   have a tolerance for machine reals. There is no signed zero. *)
nanQ[x_] := x === Indeterminate;
infQ[x_] := x === Infinity || x === -Infinity;
ex[x_Real] := SetPrecision[x, Infinity];
ex[x_] := x;

(* Exact rational -> nearest double, ties to even. Don't use N[r]: it is not
   correctly rounded (it disagreed with chez's exact->inexact on 558 of 3000
   random rationals; this agreed on all). Normal results are built as
   (m 2^-52) * 2^e2, which is exact in machine arithmetic. Subnormals use
   SetPrecision of the exactly representable value, which was bit-exact for
   all 2022 tested; ImportByteArray gets every subnormal wrong. *)
fromExact[r_] := Module[{a = Abs[r], e2, m},
  Which[
    a == 0, 0.,
    (* k == 2^52 correctly rolls into the smallest normal *)
    a < 2^-1022, Sign[r] Quiet[SetPrecision[Round[a 2^1074] 2^-1074, MachinePrecision]],
    True,
      (* e2 = Floor[Log2[a]], from bit lengths (exact Log is slow) *)
      e2 = BitLength[Numerator[a]] - BitLength[Denominator[a]];
      If[a < 2^e2, e2--];
      m = Round[a 2^(52 - e2)];
      If[m == 2^53, m = 2^52; e2++];
      If[e2 + 1023 >= 2047, Sign[r] Infinity,
        Sign[r] (N[m] * 2.^-52) * 2.^e2]]];

toDouble[r_] := Which[
  Head[r] === Real && MachineNumberQ[r], r,
  infQ[r] || nanQ[r], r,
  MatchQ[r, _Integer | _Rational], fromExact[r],
  Head[r] === Real, fromExact[SetPrecision[r, Infinity]],
  Head[r] === Overflow, Infinity,
  Head[r] === Underflow, 0.,
  True, Indeterminate];  (* ComplexInfinity, Complex, other directions *)

op["Add", "Double"][a_, b_] := toDouble[Quiet[a + b]];
op["Sub", "Double"][a_, b_] := toDouble[Quiet[a - b]];
op["Mul", "Double"][a_, b_] := toDouble[Quiet[a b]];
op["Div", "Double"][a_, b_] := Which[
  nanQ[a] || nanQ[b], Indeterminate,
  ex[b] == 0, If[ex[a] == 0, Indeterminate, Sign[a] Infinity],
  True, toDouble[Quiet[a / b]]];
op["Neg", "Double"][a_] := toDouble[-a];

Do[With[{o = First[p], f = Last[p]},
    op[o, "Double"][a_, b_] := If[nanQ[a] || nanQ[b], 0, Boole[f[ex[a], ex[b]]]]],
  {p, {{"LT", Less}, {"LTE", LessEqual}, {"EQ", Equal}, {"GTE", GreaterEqual}, {"GT", Greater}}}];

(* Unary math: IEEE results for special inputs, then compute and convert. *)
op["DoubleExp"][a_] := Which[nanQ[a] || a === Infinity, a, a === -Infinity, 0.,
  True, toDouble[Quiet[Exp[a]]]];
op["DoubleLog"][a_] := Which[nanQ[a] || a === Infinity, a, a === -Infinity, Indeterminate,
  ex[a] < 0, Indeterminate, ex[a] == 0, -Infinity, True, toDouble[Quiet[Log[a]]]];
op["DoubleSqrt"][a_] := Which[nanQ[a] || a === Infinity, a, a === -Infinity, Indeterminate,
  ex[a] < 0, Indeterminate, True, toDouble[Quiet[Sqrt[a]]]];
Do[With[{o = First[p], f = Last[p]},
    op[o][a_] := If[nanQ[a] || infQ[a], Indeterminate, toDouble[Quiet[f[a]]]]],
  {p, {{"DoubleSin", Sin}, {"DoubleCos", Cos}, {"DoubleTan", Tan}}}];
Do[With[{o = First[p], f = Last[p]},
    op[o][a_] := If[nanQ[a] || infQ[a] || Abs[ex[a]] > 1, Indeterminate,
      toDouble[Quiet[f[a]]]]],
  {p, {{"DoubleASin", ArcSin}, {"DoubleACos", ArcCos}}}];
op["DoubleATan"][a_] := Which[nanQ[a], a, a === Infinity, N[Pi/2], a === -Infinity, -N[Pi/2],
  True, toDouble[Quiet[ArcTan[a]]]];
op["DoubleFloor"][a_] := If[nanQ[a] || infQ[a], a, toDouble[Floor[ex[a]]]];
op["DoubleCeiling"][a_] := If[nanQ[a] || infQ[a], a, toDouble[Ceiling[ex[a]]]];

(* pow, following the C99/IEEE special cases. Finite results are computed
   at 40 digits and rounded: machine Power gets overflow wrong. *)
intValuedQ[x_] := Head[x] === Real && FractionalPart[ex[x]] == 0;
op["DoublePow"][a_, b_] := Which[
  !nanQ[b] && ex[b] == 0, 1.,
  !nanQ[a] && ex[a] == 1, 1.,
  nanQ[a] || nanQ[b], Indeterminate,
  b === Infinity, Which[Abs[ex[a]] > 1, Infinity, Abs[ex[a]] < 1, 0., True, 1.],
  b === -Infinity, Which[Abs[ex[a]] < 1, Infinity, Abs[ex[a]] > 1, 0., True, 1.],
  a === Infinity, If[ex[b] < 0, 0., Infinity],
  a === -Infinity, Which[ex[b] < 0, 0., intValuedQ[b] && OddQ[Round[ex[b]]], -Infinity,
    True, Infinity],
  ex[a] == 0, If[ex[b] < 0, Infinity, 0.],
  intValuedQ[b], toDouble[Quiet[SetPrecision[a, 40]^Round[ex[b]]]],
  ex[a] < 0, Indeterminate,
  True, toDouble[Quiet[SetPrecision[a, 40]^SetPrecision[b, 40]]]];

(* chez number->string for flonums: the shortest digits that round-trip;
   plain notation when 1e-3 <= |x| < 1e10, otherwise d.ddde<n>;
   subnormals get chez's "|<bits of precision>" suffix. *)
showDouble[x_] := Which[
  x === Infinity, "+inf.0",
  x === -Infinity, "-inf.0",
  nanQ[x], "+nan.0",
  ex[x] == 0, "0.0",
  True, If[ex[x] < 0, "-", ""] <> showPositive[Abs[ex[x]]]];

showPositive[a_] := Module[{e, n = 1, m, ds, k, ee, d, s},
  e = RealDigits[a, 10, 1][[2]];  (* a = 0.d... * 10^e *)
  While[n < 17 && ex[fromExact[Round[a 10^(n - e)] 10^(e - n)]] != a, n++];
  m = Round[a 10^(n - e)];
  ds = IntegerDigits[m];
  ee = Length[ds] + e - n;        (* now a ~ 0.ds * 10^ee *)
  ds = Drop[ds, -LengthWhile[Reverse[ds], # == 0 &]];
  k = Length[ds];
  d = StringJoin[ToString /@ ds];
  s = Which[
    -2 <= ee <= 0, "0." <> StringRepeat["0", -ee] <> d,
    1 <= ee <= 10 && ee >= k, d <> StringRepeat["0", ee - k] <> ".0",
    1 <= ee <= 10, StringTake[d, ee] <> "." <> StringDrop[d, ee],
    True, StringTake[d, 1] <> If[k > 1, "." <> StringDrop[d, 1], ""] <>
      "e" <> intString[ee - 1]];
  If[a < 2^-1022, s <> "|" <> ToString[BitLength[a 2^1074]], s]];

(* chez cast-string-double *)
parseDouble[s_String] := Switch[s,
  "+inf.0", Infinity,
  "-inf.0", -Infinity,
  "+nan.0" | "-nan.0", Indeterminate,
  _, Replace[exactDecimal[s], {None -> 0., r_ :> toDouble[r]}]];

op["Cast", "Double", "String"][x_] := showDouble[x];
op["Cast", "String", "Double"][s_] := parseDouble[s];

(* Data.Double constants (zero-argument foreigns) *)
doubleNaN[] := Indeterminate;
doubleInf[] := Infinity;
doubleEpsilon[] := $MachineEpsilon;
doubleUnitRoundoff[] := $MachineEpsilon/2;

(* ---- Anything else ---- *)
op[keys__][___] := crash["not implemented: " <> StringRiffle[{keys}, " "]];

(* Dispatch. WL tries an op's SubValues one by one, so an op defined late
   cost ~30 us just to be found (364 rules). Each rule moves to a symbol of
   its own, reached through a DownValue op[keys] = sym, which WL looks up
   by hash (~0.6 us). Keys without a rule stay unevaluated and reach the
   catch-all above. *)
Scan[Replace[#, Verbatim[RuleDelayed][Verbatim[HoldPattern][HoldPattern[op[ks__String][as___]]], rhs_] :>
    With[{s = Unique["opFn"]}, op[ks] = s; s[as] := rhs]] &,
  Most[SubValues[op]]];
SubValues[op] = {Last[SubValues[op]]};

(* ---- Foreign functions (see src/Wolfdris/Foreign.idr) ---- *)
putStr[s_, _] := (WriteString[$Output, s]; unit);
putChar[c_, _] := (WriteString[$Output, FromCharacterCode[c]]; unit);

(* ---- Pointers and errno ---- *)
(* A Ptr String is the string itself; NULL is the symbol nullPtr. *)
isNullPtr[p_] := Boole[p === nullPtr];
nullPtrConst[] := nullPtr;
getString[p_] := p;
freePtr[_, _] := unit;

lastErrno = 0;
setErrno[e_] := (lastErrno = e);
getErrno[_] := lastErrno;
strerrors = <|0 -> "Success", 1 -> "Operation not permitted", 2 -> "No such file or directory",
  13 -> "Permission denied", 17 -> "File exists", 20 -> "Not a directory",
  21 -> "Is a directory", 39 -> "Directory not empty"|>;
strerror[e_, _] := Lookup[strerrors, e, "Unknown error " <> intString[e]];

(* ---- Files ---- *)
(* Handles are inert FileH[h]. Files opened for reading are loaded whole as
   bytes, fbytes[h]; text reads use fbuf[h], the bytes decoded as UTF-8 on
   first use, with C stdio semantics (fpos[h] is the next character;
   feofFlag[h] is only set once a read hits the end). Buffer reads
   (readBufferData) take raw bytes from fbpos[h]: text and buffer reads on
   one handle keep separate positions (chez shares one FILE*; nothing in
   base mixes them). Handles 0, 1, 2 are stdin, stdout, stderr. *)

(* wolframscript gives -file scripts no readable stdin stream: all of stdin
   arrives up front in $ScriptInputString, as raw UTF-8 bytes one per
   character. So interactive (prompt-then-read) programs aren't possible. *)
stdinBuf := stdinBuf = If[StringQ[$ScriptInputString],
  With[{bytes = ToCharacterCode[$ScriptInputString]},
    If[bytes === {} || Max[bytes] < 256,
      Quiet[FromCharacterCode[bytes, "UTF-8"]], $ScriptInputString]],
  ""];
fbuf[0] := fbuf[0] = stdinBuf;
fbytes[0] := fbytes[0] = If[StringQ[$ScriptInputString],
  With[{codes = ToCharacterCode[$ScriptInputString]},
    If[codes === {} || Max[codes] < 256, codes, ToCharacterCode[$ScriptInputString, "UTF-8"]]],
  {}];
fpos[0] = 1;
fbpos[0] = 0;
fileCount = 2;

atEnd[h_] := fpos[h] > StringLength[fbuf[h]];

(* getline: up to and including the next "\n"; "" at end of input *)
readLineH[h_] := Module[{b = fbuf[h], p = fpos[h], rest, nl},
  If[atEnd[h], feofFlag[h] = True; "",
    rest = StringDrop[b, p - 1];
    nl = StringPosition[rest, "\n", 1];
    If[nl === {},
      fpos[h] = StringLength[b] + 1; feofFlag[h] = True; rest,
      fpos[h] = p + nl[[1, 1]]; StringTake[rest, nl[[1, 1]]]]]];
(* fread: up to n characters; NULL if none *)
readCharsH[n_, h_] := Module[{k},
  If[atEnd[h], feofFlag[h] = True; nullPtr,
    k = Min[n, StringLength[fbuf[h]] - fpos[h] + 1];
    If[k < n, feofFlag[h] = True];
    fpos[h] += k;
    StringTake[fbuf[h], {fpos[h] - k, fpos[h] - 1}]]];
(* fgetc: a code point, or -1 at end *)
readCharH[h_] := If[atEnd[h], feofFlag[h] = True; -1,
  fpos[h]++; First[ToCharacterCode[StringTake[fbuf[h], {fpos[h] - 1}]]]];

(* idris2_getStr: the next line without its "\n" *)
getStr[_] := StringDelete[readLineH[0], "\n" ~~ EndOfString];
getChar[_] := Max[readCharH[0], 0];

readFileBytes[name_] := With[{bytes = Quiet[ReadByteArray[name]]},
  Which[bytes === EndOfFile, {},
        Head[bytes] === ByteArray, Normal[bytes],
        True, $Failed]];
(* UTF-8 bytes -> string. Invalid sequences become U+FFFD, one per maximal
   invalid subpart (Unicode's recommended practice), as chez's utf8->string
   does; WL's own decoder passes invalid bytes through as Latin-1. *)
decodeUTF8[{}] := "";
decodeUTF8[bytes_List] := With[{s = Quiet[FromCharacterCode[bytes, "UTF-8"]]},
  (* WL also decodes encoded surrogates (ED A0 80), which UTF-8 forbids *)
  If[StringQ[s] && Quiet[ToCharacterCode[s, "UTF-8"]] === bytes
      && NoneTrue[ToCharacterCode[s], 16^^D800 <= # <= 16^^DFFF &], s,
    FromCharacterCode[utf8Codes[bytes]]]];
(* the byte ranges allowed after each lead byte (the first continuation
   byte's range is narrower for E0, ED, F0, F4) *)
utf8Lead[b_] := Which[
  b <= 16^^7F, {},
  16^^C2 <= b <= 16^^DF, {{16^^80, 16^^BF}},
  b == 16^^E0, {{16^^A0, 16^^BF}, {16^^80, 16^^BF}},
  b == 16^^ED, {{16^^80, 16^^9F}, {16^^80, 16^^BF}},
  16^^E1 <= b <= 16^^EF, {{16^^80, 16^^BF}, {16^^80, 16^^BF}},
  b == 16^^F0, {{16^^90, 16^^BF}, {16^^80, 16^^BF}, {16^^80, 16^^BF}},
  b == 16^^F4, {{16^^80, 16^^8F}, {16^^80, 16^^BF}, {16^^80, 16^^BF}},
  16^^F1 <= b <= 16^^F3, {{16^^80, 16^^BF}, {16^^80, 16^^BF}, {16^^80, 16^^BF}},
  True, None];
utf8Codes[bytes_] := Module[{n = Length[bytes], i = 1, b, need, j, ok, cp},
  Flatten[Reap[While[i <= n,
    b = bytes[[i]]; need = utf8Lead[b];
    Which[
      need === {}, Sow[b]; i++,
      need === None, Sow[16^^FFFD]; i++,
      True,
        j = 0; ok = True;
        While[ok && j < Length[need],
          If[i + j + 1 <= n && need[[j + 1, 1]] <= bytes[[i + j + 1]] <= need[[j + 1, 2]], j++, ok = False]];
        If[ok,
          cp = BitAnd[b, Switch[Length[need], 1, 16^^1F, 2, 16^^0F, 3, 16^^07]];
          Do[cp = 64 cp + BitAnd[bytes[[i + m]], 16^^3F], {m, Length[need]}];
          Sow[cp]; i += Length[need] + 1,
          Sow[16^^FFFD]; i += j + 1]]]][[2]]]];

openFile[name_, mode_, _] := Module[{m = StringDelete[mode, "b"], h, s},
  Which[
    StringStartsQ[m, "r"],
      Which[
        DirectoryQ[name], setErrno[21]; nullPtr,
        !FileExistsQ[name], setErrno[2]; nullPtr,
        True, s = readFileBytes[name];
          If[s === $Failed, setErrno[13]; nullPtr,
            h = ++fileCount; fbytes[h] = s; fbpos[h] = 0; fpos[h] = 1; fname[h] = name;
            With[{k = h}, fbuf[k] := fbuf[k] = decodeUTF8[fbytes[k]]];
            FileH[h]]],
    StringStartsQ[m, "w" | "a"],
      If[!DirectoryQ[DirectoryName[ExpandFileName[name]]], setErrno[2]; nullPtr,
        s = Quiet[If[StringStartsQ[m, "a"], OpenAppend, OpenWrite][name, BinaryFormat -> True]];
        If[Head[s] =!= OutputStream, setErrno[13]; nullPtr,
          h = ++fileCount; fstream[h] = s; fname[h] = name; FileH[h]]],
    True, setErrno[22]; nullPtr]];

closeFile[FileH[h_], _] := (If[Head[fstream[h]] === OutputStream, Close[fstream[h]]]; unit);

writeLine[FileH[1], s_, _] := (WriteString[$Output, s]; 1);
(* wolframscript merges the kernel's stderr into stdout anyway *)
writeLine[FileH[2], s_, _] := (WriteString[Streams["stderr"], s]; 1);
writeLine[FileH[h_], s_, _] := If[Head[fstream[h]] === OutputStream,
  BinaryWrite[fstream[h], ToCharacterCode[s, "UTF-8"]]; 1, 0];

readLine[FileH[h_], _] := readLineH[h];
readChars[n_, FileH[h_], _] := readCharsH[n, h];
readChar[FileH[h_], _] := readCharH[h];
seekLine[FileH[h_], _] := (readLineH[h]; 0);
fileEOF[FileH[h_], _] := Boole[TrueQ[feofFlag[h]]];
fileError[FileH[_], _] := 0;
fileErrno[_] := Switch[lastErrno, 2, 2, 13, 3, 17, 4, _, lastErrno + 5];
flushFile[FileH[_], _] := 0;
fileSize[FileH[h_], _] := If[ListQ[fbytes[h]], Length[fbytes[h]],
  If[StringQ[fname[h]], Replace[Quiet[FileByteCount[fname[h]]], Except[_Integer] -> -1], -1]];
fileIsTTY[FileH[_], _] := 0;
removeFile[name_, _] := If[FileExistsQ[name] && !DirectoryQ[name],
  Quiet[DeleteFile[name]]; 0, setErrno[2]; -1];
stdinFile[] := FileH[0];
stdoutFile[] := FileH[1];
stderrFile[] := FileH[2];

(* ---- Directories ---- *)
(* Paths are those of the Windows kernel process (relative paths work). *)
currentDir[_] := Directory[];
changeDir[d_, _] := If[DirectoryQ[d], SetDirectory[d]; 0, setErrno[2]; -1];
createDir[d_, _] := Which[
  FileExistsQ[d], setErrno[17]; -1,
  !DirectoryQ[DirectoryName[ExpandFileName[d]]], setErrno[2]; -1,
  True, Quiet[CreateDirectory[d]]; 0];
removeDir[d_, _] := (Quiet[DeleteDirectory[d]]; unit);
dirCount = 0;
openDir[d_, _] := If[DirectoryQ[d],
  dirCount++; dentries[dirCount] = Join[{".", ".."}, FileNameTake /@ FileNames["*", d]];
  Dir[dirCount],
  setErrno[2]; nullPtr];
dirEntry[Dir[i_], _] := If[dentries[i] === {}, nullPtr,
  With[{e = First[dentries[i]]}, dentries[i] = Rest[dentries[i]]; e]];
closeDir[Dir[_], _] := unit;

(* ---- System ---- *)
exit[code_, _] := If[TrueQ[$library],
  Throw["the program exited with code " <> ToString[code], idrisCrash], Exit[code]];
(* argv: {script, args...}. wolframscript drops arguments starting with "-",
   so scripts/run-wl passes them in WOLFDRIS_ARGS (base64 of NUL-terminated
   UTF-8 strings; "-" for none). Otherwise fall back to $ScriptCommandLine. *)
decodeArgs["-"] = {};
decodeArgs[enc_String] := With[{bytes = Normal[BaseDecode[enc]]},
  With[{ends = Flatten[Position[bytes, 0]]},
    FromCharacterCode[#, "UTF-8"] & /@
      MapThread[Take[bytes, {#1 + 1, #2 - 1}] &, {Prepend[Most[ends], 0], ends}]]];
argv := argv = With[{enc = Environment["WOLFDRIS_ARGS"]},
  If[StringQ[enc] && enc =!= "",
    Prepend[decodeArgs[enc], First[$ScriptCommandLine, "main"]],
    $ScriptCommandLine]];
argCount[_] := Length[argv];
getArg[n_, _] := If[0 <= n < Length[argv], argv[[n + 1]], ""];
getEnv[v_, _] := Replace[Environment[v], $Failed -> nullPtr];
getEnvPair[n_, _] := With[{env = Normal[GetEnvironment[]]},
  If[0 <= n < Length[env], env[[n + 1, 1]] <> "=" <> env[[n + 1, 2]], nullPtr]];
setEnv[v_, val_, overwrite_, _] := (
  If[overwrite =!= 0 || Environment[v] === $Failed, SetEnvironment[v -> val]]; 0);
unsetEnv[v_, _] := (SetEnvironment[v -> None]; 0);
unixTime[_] := UnixTime[];
getPID[_] := $ProcessID;
(* Sleeping yields: with other threads runnable they get the time, and the
   sleeper is resumed once its deadline passes (fireTimeout waits for it
   when nothing else can run). Alone, this is just Pause as before. *)
sleepUs[us_, k_] := If[readyQ === {},
  ackUnitAfter[Pause[us/10^6], k],
  blockOn[parkSleeper[us, k]]];
ackUnitAfter[_, k_] := k[unit];
parkSleeper[us_, k_] := addTimed[us, k, unit, "sleep", 0];
sleepSec[s_, _, k_] := sleepUs[s*10^6, k];
sleepMicro[us_, _, k_] := sleepUs[us, k];
(* idris2_getNProcessors is sysconf(_SC_NPROCESSORS_ONLN) on Unix and
   GetSystemInfo's dwNumberOfProcessors on Windows: both count *logical*
   processors.  $ProcessorCount counts physical cores -- 4 against nproc's 8
   on the Linux machine -- so this used to answer a different question from
   every other backend.  /proc files report size 0, so Import is unreliable
   on them; ReadString is not.  Memoised, and $ProcessorCount remains the
   fallback wherever the platform's own count can't be read (macOS, say). *)
logicalCPUs[] := logicalCPUs[] = Quiet@Module[{n = $Failed},
  If[$OperatingSystem === "Windows",
    With[{e = Environment["NUMBER_OF_PROCESSORS"]},
      If[StringQ[e] && StringMatchQ[e, DigitCharacter ..], n = FromDigits[e]]],
    With[{t = Check[ReadString["/proc/cpuinfo"], $Failed]},
      If[StringQ[t],
        n = Length[StringCases[t,
              StartOfLine ~~ "processor" ~~ (" " | "\t") .. ~~ ":"]]]]];
  If[IntegerQ[n] && n > 0, n, $ProcessorCount]];
nProcessors[_] := logicalCPUs[];
termSetup[_] := unit;
termZero[_] := 0;

(* ---- Clocks (System.Clock); OSClock is ClockH[seconds, nanoseconds] ---- *)
toClock[t_] := With[{s = Floor[t]}, ClockH[s, Floor[(t - s) 10^9]]];
clockUtc[_] := toClock[AbsoluteTime[TimeZone -> 0] - AbsoluteTime[{1970}, TimeZone -> 0]];
clockMonotonic[_] := toClock[SessionTime[]];
clockCpu[_] := toClock[TimeUsed[]];
clockZero[_] := ClockH[0, 0];
clockValid[_, _] := 1;
clockSecond[ClockH[s_, _], _] := s;
clockNanosecond[ClockH[_, ns_], _] := ns;

(* %extern primitives (see extPrim in src/Wolfdris/Emit.idr). IORefs and
   arrays are handles into runtime-owned associations; nothing is freed. *)
refs = <||>; refCount = 0;
newIORef[v_] := (refCount++; refs[refCount] = v; Ref[refCount]);
readIORef[Ref[i_]] := refs[i];
writeIORef[Ref[i_], v_] := (refs[i] = v; unit);

arrays = <||>; arrCount = 0;
newArray[n_, v_] := (arrCount++; arrays[arrCount] = ConstantArray[v, Max[n, 0]]; Arr[arrCount]);
arrayGet[Arr[i_], k_] := If[0 <= k < Length[arrays[i]], arrays[i][[k + 1]],
  crash["arrayGet: index out of bounds"]];
arraySet[Arr[i_], k_, v_] := If[0 <= k < Length[arrays[i]],
  arrays[[Key[i], k + 1]] = v; unit,
  crash["arraySet: index out of bounds"]];

(* ---- Buffers (Data.Buffer, System.File.Buffer) ---- *)
(* A buffer is a packed list of byte values in a Module variable s, handed
   around as Buf[s]. Buf is HoldAll, so the symbol, not its value, travels
   through generated code, and a write through any copy of the handle is
   seen through all of them; WL frees the list once no handle is left.
   (Measured per byte written: 2.7 us; a list inside an association, like
   arrays above, 41 us; ByteArray has no in-place Part assignment.)
   Layout as chez: little-endian, Int is 64 bits; an offset out of range
   crashes. *)
SetAttributes[Buf, HoldAll];
newBuffer[n_, _] := Module[{b}, b = ConstantArray[0, Max[n, 0]]; Buf[b]];
bufferSize[Buf[s_]] := Length[s];
bufCheck[size_, k_, w_] := If[k < 0 || w < 0 || k + w > size,
  crash["Buffer: bytes " <> intString[k] <> ".." <> intString[k + w - 1]
    <> " out of range (size " <> intString[size] <> ")"]];

(* w-byte integers: unsigned, signed (two's complement); set wraps *)
bufUnsigned[Buf[s_], k_, w_] := (bufCheck[Length[s], k, w];
  FromDigits[Reverse[s[[k + 1 ;; k + w]]], 256]);
bufGetU[w_][b_, k_, _] := bufUnsigned[b, k, w];
bufGetS[w_][b_, k_, _] := With[{u = bufUnsigned[b, k, w]}, If[u >= 2^(8 w - 1), u - 2^(8 w), u]];
bufSet[w_][Buf[s_], k_, v_, _] := (bufCheck[Length[s], k, w];
  s[[k + 1 ;; k + w]] = Reverse[IntegerDigits[Mod[v, 2^(8 w)], 256, w]]; unit);

(* Doubles as their exact IEEE bit patterns: ImportByteArray[..., "Real64"]
   gets subnormals wrong (see Double above). There is no signed zero. *)
doubleBits[x_] := Which[
  x === Infinity, 16^^7FF0000000000000,
  x === -Infinity, 16^^FFF0000000000000,
  nanQ[x], nanBits,
  True, With[{r = SetPrecision[x, Infinity]}, If[r == 0, 0, finiteBits[r]]]];
(* e2 = Floor[Log2[a]] from bit lengths, as in fromExact *)
finiteBits[r_] := Module[{a = Abs[r], e2, sign = If[r < 0, 2^63, 0]},
  e2 = BitLength[Numerator[a]] - BitLength[Denominator[a]];
  If[a < 2^e2, e2--];
  If[e2 < -1022, sign + a 2^1074,
    sign + (e2 + 1023) 2^52 + (a 2^(52 - e2) - 2^52)]];
bitsDouble[b_] := Module[{sign = If[b >= 2^63, -1, 1], e = BitAnd[BitShiftRight[b, 52], 2047],
    m = BitAnd[b, 2^52 - 1]},
  Which[e == 2047, If[m == 0, sign Infinity, Indeterminate],
    e == 0, fromExact[sign m 2^-1074],
    True, fromExact[sign (2^52 + m) 2^(e - 1075)]]];
nanBits = 16^^7FF8000000000000;
bufGetDouble[b_, k_, _] := bitsDouble[bufUnsigned[b, k, 8]];
bufSetDouble[b_, k_, v_, w_] := bufSet[8][b, k, doubleBits[v], w];

(* Strings as UTF-8 bytes *)
stringByteLength[str_] := Length[ToCharacterCode[str, "UTF-8"]];
bufSetString[Buf[s_], k_, str_, _] := With[{bytes = ToCharacterCode[str, "UTF-8"]},
  bufCheck[Length[s], k, Length[bytes]];
  If[bytes =!= {}, s[[k + 1 ;; k + Length[bytes]]] = bytes]; unit];
bufGetString[Buf[s_], k_, n_, _] := (bufCheck[Length[s], k, n];
  decodeUTF8[s[[k + 1 ;; k + n]]]);

(* The right-hand side is taken before the assignment, so an overlapping
   copy within one buffer behaves like memmove *)
bufCopy[Buf[src_], start_, n_, Buf[dst_], loc_, _] := (
  bufCheck[Length[src], start, n]; bufCheck[Length[dst], loc, n];
  If[n > 0, dst[[loc + 1 ;; loc + n]] = src[[start + 1 ;; start + n]]]; unit);

(* fread / fwrite of raw bytes *)
readBufferData[FileH[h_], Buf[s_], off_, max_, _] := Module[{bytes = fbytes[h], p, k},
  If[!ListQ[bytes], 0,
    p = fbpos[h]; k = Max[0, Min[max, Length[bytes] - p]];
    If[k < max, feofFlag[h] = True];
    bufCheck[Length[s], off, k];
    If[k > 0, s[[off + 1 ;; off + k]] = bytes[[p + 1 ;; p + k]]];
    fbpos[h] = p + k; k]];
writeBufferData[FileH[h_], Buf[s_], off_, n_, _] := (bufCheck[Length[s], off, n];
  With[{bytes = s[[off + 1 ;; off + n]]}, Which[
    h == 1, WriteString[$Output, decodeUTF8[bytes]]; n,
    h == 2, WriteString[Streams["stderr"], decodeUTF8[bytes]]; n,
    Head[fstream[h]] === OutputStream, BinaryWrite[fstream[h], bytes, "UnsignedInteger8"]; n,
    True, 0]]);

(* ---- Processes (system, popen, popen2) ---- *)
(* Commands run in the platform's shell, as C's system() does: cmd.exe on
   Windows, /bin/sh elsewhere (Idris's escapeArg quotes for the OS that
   prim__os reports). Given a list, RunProcess/StartProcess quote each
   argument MSVCRT-style, so cmd would see \" for every "; the command
   travels in an environment variable instead, which cmd expands and then
   parses exactly as if it had been typed. Children start in the current
   directory with the current environment (setEnv changes the kernel's). *)
shellCall[cmd_] := If[$OperatingSystem === "Windows",
  With[{env = Association[GetEnvironment[]]},
    {{"cmd", "/c", "%WOLFDRIS_CMD%"}, Append[env, "WOLFDRIS_CMD" -> cmdExpand[cmd, env]]}],
  {{"/bin/sh", "-c", cmd}, Association[GetEnvironment[]]}];
(* cmd expands %VAR% only once, so a command that arrives in a variable
   would keep its own %VAR%s: do that first pass here, by cmd's
   command-line rules. A defined name (any case) is replaced; an undefined
   one is left as written and scanning resumes at its closing %, which may
   open the next name. %CD% and %ERRORLEVEL% are cmd's dynamic variables;
   %DATE%, %TIME% and %RANDOM% are not supported. *)
cmdExpand[cmd_, env_] := Module[{vars, chars = Characters[cmd], n, i = 1, j, out = {}, name},
  vars = Join[KeyMap[ToUpperCase, env], <|"CD" -> Directory[], "ERRORLEVEL" -> "0"|>];
  n = Length[chars];
  While[i <= n,
    If[chars[[i]] =!= "%", AppendTo[out, chars[[i]]]; i++; Continue[]];
    j = FirstPosition[chars[[i + 1 ;;]], "%", {0}][[1]];
    If[j == 0, out = Join[out, chars[[i ;;]]]; Break[]];
    name = StringJoin[chars[[i + 1 ;; i + j - 1]]];
    If[name =!= "" && KeyExistsQ[vars, ToUpperCase[name]],
      AppendTo[out, vars[ToUpperCase[name]]]; i += j + 1,
      out = Join[out, chars[[i ;; i + j - 1]]]; i += j]];
  StringJoin[out]];

(* system: the child's output goes to ours (wolframscript merges stderr
   anyway); -1 if it can't start. The child gets no stdin: ours arrived up
   front and was read by the runtime. *)
system[cmd_, _] := With[{c = shellCall[cmd]},
  With[{a = Quiet[RunProcess[c[[1]], All, ProcessEnvironment -> c[[2]], ProcessDirectory -> Directory[]]]},
    If[!AssociationQ[a], -1,
      WriteString[$Output, a["StandardOutput"]]; WriteString[$Output, a["StandardError"]];
      a["ExitCode"]]]];

(* Pipes: a process handle is an ordinary FileH[h] with proc[h] its
   process. Reading side: fbytes[h] is all of the child's stdout, read on
   first use, so the file readers work unchanged. Writing side: fstream[h]
   is the child's stdin (an OutputStream), so writeLine and closeFile work
   unchanged. ReadByteArray blocks forever on a process stream, even after
   EOF; ReadString[..., EndOfFile] gives the raw bytes as characters. *)
startedProcs = {};
procStart[cmd_] := With[{c = shellCall[cmd]},
  With[{p = Quiet[StartProcess[c[[1]], ProcessEnvironment -> c[[2]], ProcessDirectory -> Directory[]]]},
    If[Head[p] === ProcessObject, AppendTo[startedProcs, p]]; p]];
procOutBytes[p_] := Replace[Quiet[ReadString[ProcessConnection[p, "StandardOutput"], EndOfFile]],
  {s_String :> ToCharacterCode[s], _ -> {}}];
(* A text-mode pipe on Windows reads "\r\n" as "\n", as the C library does
   for popen(cmd, "r") and popen2 (cmd ends its lines with "\r\n") *)
textPipeBytes[p_] := With[{b = procOutBytes[p]},
  If[$OperatingSystem === "Windows", SequenceReplace[b, {13, 10} -> 10], b]];
procInClose[p_] := Quiet[Close[ProcessConnection[p, "StandardInput"]]];
procWait[p_] := (While[ProcessStatus[p] === "Running", Pause[0.005]];
  Replace[ProcessInformation[p, "ExitCode"], Except[_Integer] -> -1]);
(* on a time limit or abort: don't leave children running *)
killProcs[] := Scan[If[ProcessStatus[#] === "Running", Quiet[KillProcess[#]]] &, startedProcs];
pipeReader[h_, p_, binary_] := (fbpos[h] = 0; fpos[h] = 1;
  With[{k = h, q = p},
    fbytes[k] := fbytes[k] = If[binary, procOutBytes[q], textPipeBytes[q]];
    fbuf[k] := fbuf[k] = decodeUTF8[fbytes[k]]]);

popen[cmd_, mode_, _] := Module[{p = procStart[cmd], h},
  If[Head[p] =!= ProcessObject, setErrno[2]; nullPtr,
    h = ++fileCount; proc[h] = p; fname[h] = cmd;
    If[StringStartsQ[mode, "r"],
      procInClose[p]; pipeReader[h, p, StringContainsQ[mode, "b"]]; procMode[h] = "r",
      fstream[h] = ProcessConnection[p, "StandardInput"]; procMode[h] = "w"];
    FileH[h]]];
(* Close the child's stdin, drain its stdout (a "w" pipe's output is shown
   now: C would have streamed it), wait, give the exit code. *)
pclose[FileH[h_], _] := With[{p = proc[h]},
  If[Head[p] =!= ProcessObject, -1,
    procInClose[p];
    If[procMode[h] === "w", WriteString[$Output, decodeUTF8[procOutBytes[p]]], fbytes[h]];
    procWait[p]]];

(* popen2: an input and an output handle over one process. The handler is
   NULL, so popen2Wait waits by pid. *)
popen2[cmd_, _] := Module[{p = procStart[cmd], pid, hin, hout},
  If[Head[p] =!= ProcessObject, setErrno[2]; nullPtr,
    pid = Replace[p, ProcessObject[a_Association] :> Lookup[a, "PID", 0]];
    hin = ++fileCount; proc[hin] = p; procMode[hin] = "w";
    fstream[hin] = ProcessConnection[p, "StandardInput"];
    hout = ++fileCount; proc[hout] = p; procMode[hout] = "r"; pipeReader[hout, p, False];
    procByPid[pid] = {p, hout};
    Popen2H[pid, FileH[hin], FileH[hout]]]];
popen2ChildPid[Popen2H[pid_, _, _], _] := pid;
popen2ChildHandler[_, _] := nullPtr;
popen2FileIn[Popen2H[_, i_, _], _] := i;
popen2FileOut[Popen2H[_, _, o_], _] := o;
popen2WaitByPid[pid_, _] := Replace[procByPid[pid], {
  {p_, hout_} :> (procInClose[p]; fbytes[hout]; procWait[p]),
  _ -> -1}];
popen2WaitByHandler[_, _] := -1;

osName[] := Switch[$OperatingSystem, "Windows", "windows", "MacOSX", "darwin", _, "unix"];

(* Idris List <-> WL list, iteratively so long lists don't hit the
   recursion limit. Nil is Con[0], cons is Con[1, head, tail].
   The rest of the list is only ever held, never evaluated: walking it
   through a plain variable (x = x[[3]]) sometimes turns quadratic, as
   every access re-evaluates the whole remaining list (seen on 15.1: a
   30,000-element walk stalled for minutes at random, while a held walk
   stayed at ~0.25 s per 100,000 elements). Returns $Failed if l isn't a
   proper list. *)
conToList[l_] := Module[{h = Hold[l]},
  Replace[
    Reap[While[MatchQ[h, Hold[Con[1, _, _]]],
      Sow[Extract[h, {1, 2}]]; h = Extract[h, {1, 3}, Hold]]],
    {r_, s_} :> If[MatchQ[h, Hold[Con[0]]], Join @@ s, $Failed]]];
listToCon[xs_List] := Fold[Con[1, #2, #1] &, Con[0], Reverse[xs]];

(* ---- Marshalling: Idris values <-> plain WL (Wolfram.FFI) ---- *)
(* Conversion is driven by a descriptor of the Idris type, built by the
   wolfram package: dInteger[], dInt[], dNat[], dDouble[], dString[],
   dChar[], dBool[], dComplex[], dExpr[] (any WL expression, passed as is), dList[d],
   dVect[n, d], dPair[d1, d2], dFun[d1, d2], dFun2[d1, d2, d3]. Runtime
   shapes (see CLAUDE.md): Bool is 0/1, Nat an Integer, List/Vect/pairs are
   Con[0] / Con[1, x, y], Char a code point. *)
idDescQ[d_] := MatchQ[d, dInteger[] | dInt[] | dNat[] | dDouble[] | dString[] | dExpr[]];

descName[d_] := Replace[d, {
  dInteger[] -> "Integer", dInt[] -> "Int", dNat[] -> "Nat", dDouble[] -> "Double",
  dString[] -> "String", dChar[] -> "Char", dBool[] -> "Bool", dExpr[] -> "WLExpr",
  dComplex[] -> "Complex", dSym[] -> "Expr",
  dMaybe[e_] :> "Maybe " <> descArg[e],
  dFields[ns_, _] :> "a record with fields " <> StringRiffle[ns, ", "],
  dRefine[e_, __] :> descName[e],
  dList[e_] :> "List " <> descArg[e],
  dVect[n_, e_] :> "Vect " <> IntegerString[n] <> " " <> descArg[e],
  dPair[a_, b_] :> "(" <> descName[a] <> ", " <> descName[b] <> ")",
  dFun[a_, b_] :> descArg[a] <> " -> " <> descName[b],
  dFun2[a_, b_, c_] :> descArg[a] <> " -> " <> descArg[b] <> " -> " <> descName[c],
  dFunN[as_List, r_] :> StringRiffle[Append[descArg /@ as, descName[r]], " -> "],
  dEither[e_] :> "Either String " <> descArg[e],
  _ :> ToString[d, InputForm]}];
descArg[d : (dList | dVect | dFun | dFun2 | dFunN | dEither | dMaybe)[___]] := "(" <> descName[d] <> ")";
descArg[d_] := descName[d];

exprString[e_] := ToString[e, InputForm];
shortForm[e_] := With[{s = ToString[e, InputForm]},
  If[StringLength[s] > 60, StringTake[s, 57] <> "...", s]];

(* Idris -> WL. Values come from type-checked Idris code, so a mismatch
   here is a bug in the wrapper library or the runtime. *)
toWL[d_?idDescQ, v_] := v;
toWL[dChar[], c_] := FromCharacterCode[c];
toWL[dBool[], b_] := b === 1;
toWL[(dList[d_] | dVect[_, d_]), v_] := toWLList[d, conToList[v]];
toWL[dPair[d1_, d2_], Con[1, a_, b_]] := {toWL[d1, a], toWL[d2, b]};
(* Wolfram.FFI's Complex record is Con[1, re, im], like a pair *)
toWL[dComplex[], Con[1, a_, b_]] := Complex[a, b];
(* Idris closures become WL functions. Heads with SubValues, not Function:
   applying a Function walks its body, which holds the closure and all it
   captures (see "CPS + closure conversion" in CLAUDE.md). *)
toWL[dFun[d1_, d2_], c_] := callback[d1, d2, c];
toWL[dFun2[d1_, d2_, d3_], c_] := callback2[d1, d2, d3, c];
toWL[dFunN[ds_List, dr_], c_] := callbackN[ds, dr, c];
(* Either String a: Left is Con[0, msg], Right is Con[1, v]. A Left
   becomes the same Failure a crash gives. *)
toWL[dEither[_], Con[0, msg_]] := idrisFailure[msg];
toWL[dEither[d_], Con[1, v_]] := toWL[d, v];
toWL[d_, v_] := crash["toWL: can't convert to " <> descName[d] <> ": " <> shortForm[v]];
toWLList[_, $Failed] := crash["toWL: not a list"];
toWLList[d_?idDescQ, xs_] := xs;
toWLList[d_, xs_] := Map[toWL[d, #] &, xs];

callback[d1_, d2_, c_][x_] := toWL[d2, c[fromWL[d1, x], idK]];
callback2[d1_, d2_, d3_, c_][x_, y_] := toWL[d3, c[fromWL[d1, x], idK][fromWL[d2, y], idK]];
(* n arguments at once, f[x1, ..., xn]; applying the curried closure one
   argument at a time *)
callbackN[ds_, dr_, c_][xs___] /; Length[{xs}] == Length[ds] :=
  toWL[dr, Fold[#1[#2, idK] &, c, MapThread[fromWL, {ds, {xs}}]]];

(* ---- Exports (Wolfram.Export): Idris functions callable from WL ---- *)
(* exportSpec[name, usage, arity, callbackN[...]] for each export, defined
   in the paclet's context ($package, set by the codegen) *)
defineExports[specs_List] := (Scan[defineExport[$package, #] &, specs]; unit);
makeExport[name_, usage_, ds_List, dr_, c_] := exportSpec[name, usage, Length[ds], callbackN[ds, dr, c]];
(* IO exports: apply the arguments, then run the resulting action with the
   world token (an IO value is its PrimIO function; IORes is erased) *)
makeExportIO[name_, usage_, ds_List, dr_, c_] := exportSpec[name, usage, Length[ds], callbackNIO[ds, dr, c]];
callbackNIO[ds_, dr_, c_][xs___] /; Length[{xs}] == Length[ds] :=
  toWL[dr, Fold[#1[#2, idK] &, c, MapThread[fromWL, {ds, {xs}}]][world, idK]];
defineExport[ctx_, exportSpec[name_, usage_, n_, cb_]] := With[{s = Symbol[ctx <> name]},
  Unprotect[s]; ClearAll[s];
  s[args___] := callExport[name, n, cb, {args}];
  MessageName[s, "usage"] = usage;];
callExport[name_, n_, cb_, args_List] := If[Length[args] =!= n,
  idrisFailure[name <> " expects " <> ToString[n] <> " argument" <> If[n == 1, "", "s"]
    <> ", got " <> ToString[Length[args]]],
  callIdris[cb @@ args]];

(* WL -> Idris, checking the shape: WL results are where wrong types get
   in, so a mismatch crashes (fromWL) or gives Nothing (fromWLMaybe). *)
conv[dInteger[], e_Integer] := e;
conv[dInt[], e_Integer] /; -2^63 <= e < 2^63 := e;
conv[dNat[], e_Integer] /; e >= 0 := e;
conv[dDouble[], e : (_Real | _Integer | _Rational | Infinity | -Infinity | Indeterminate)] := toDouble[e];
conv[dString[], e_String] := e;
conv[dChar[], e_String] /; StringLength[e] == 1 := First[ToCharacterCode[e]];
conv[dBool[], True] := 1;
conv[dBool[], False] := 0;
conv[dExpr[], e_] := e;
conv[dList[d_], e_List] := listToCon[convList[d, e]];
conv[dVect[n_, d_], e_List] /; Length[e] == n := listToCon[convList[d, e]];
conv[dPair[d1_, d2_], {a_, b_}] := Con[1, conv[d1, a], conv[d2, b]];
conv[dEither[_], Failure[_, a_Association]] := Con[0, ToString[Lookup[a, "MessageTemplate", "failure"]]];
conv[dEither[d_], e_] := Con[1, conv[d, e]];
(* real numbers are complex numbers with imaginary part 0 *)
conv[dComplex[], Complex[a_, b_]] := Con[1, conv[dDouble[], a], conv[dDouble[], b]];
conv[dComplex[], e_] := Con[1, conv[dDouble[], e], 0.];
(* Maybe: Missing[...] and Null are Nothing (and "" in text mode) *)
toWL[dMaybe[_], Con[0]] := Missing[];
toWL[dMaybe[d_], Con[1, v_]] := toWL[d, v];
conv[dMaybe[_], Missing[___] | Null] := Con[0];
conv[dMaybe[_], ""] /; TrueQ[textMode] := Con[0];
conv[dMaybe[d_], e_] := Con[1, conv[d, e]];

(* Records (Wolfram.FFI's recordN): an Association with these keys, as a
   right-nested tuple (a, (b, c)) on the Idris side; dRefine then builds
   the record with an Idris function, so the runtime never needs a
   record's constructor tag. Extra keys are ignored; a missing key is an
   error unless the field is a Maybe. Errors inside a field carry its name:
   fieldErr[name, inner]. *)
toWL[dFields[names_List, ds_List], v_] :=
  AssociationThread[names, MapThread[toWL, {ds, untuple[Length[ds], v]}]];
conv[dFields[names_List, ds_List], a_Association] :=
  tupleCon[MapThread[convField[a], {names, ds}]];
convField[a_][name_, d_] := Which[
  KeyExistsQ[a, name],
    Catch[conv[d, a[name]], convFail, Throw[fieldErr[name, #1], convFail] &],
  MatchQ[d, dMaybe[_]], Con[0],
  True, Throw[fieldErr[name, missingErr], convFail]];
tupleCon[{v_}] := v;
tupleCon[{v_, rest__}] := Con[1, v, tupleCon[{rest}]];
untuple[1, v_] := {v};
untuple[n_, Con[1, a_, b_]] := Prepend[untuple[n - 1, b], a];

(* refine (Wolfram.FFI): convert as d, then apply an Idris function giving
   Either String b; a Left is a conversion error with that message. to
   converts back. *)
toWL[dRefine[d_, _, to_], v_] := toWL[d, to[v, idK]];
conv[dRefine[d_, from_, _], e_] := With[{r = from[conv[d, e], idK]},
  If[r[[1]] === 0, Throw[refineErr[r[[2]]], convFail], r[[2]]]];

(* Text mode (fromText, for CSV): numbers may arrive as strings. Strict
   patterns, so "12abc" is still an error. *)
conv[d : (dInteger[] | dInt[] | dNat[]), e_String] /;
    TrueQ[textMode] && StringMatchQ[e, RegularExpression["[+-]?[0-9]+"]] :=
  conv[d, ToExpression[e]];
conv[dDouble[], e_String] /; TrueQ[textMode] && exactDecimal[e] =!= None :=
  toDouble[exactDecimal[e]];

conv[d_, e_] := Throw[{d, e}, convFail];
(* A failing element carries its position: indexErr[i, inner] *)
convList[d_, e_] := MapIndexed[convItem[d], e];
convItem[d_][x_, {i_}] := Catch[conv[d, x], convFail, Throw[indexErr[i, #1], convFail] &];

(* The message for a conversion error: a path of field names, then what
   went wrong *)
(* an empty CSV cell comes in as Missing[...] *)
errText[{d_, Missing[___]}] := "no value (expected " <> descName[d] <> ")";
errText[{d_, e_}] := "expected " <> descName[d] <> ", got " <> shortForm[e];
errText[fieldErr[n_, i_fieldErr]] := n <> "." <> errText[i];
errText[fieldErr[n_, missingErr]] := n <> ": missing";
errText[fieldErr[n_, i_]] := n <> ": " <> errText[i];
errText[refineErr[m_]] := m;
errText[indexErr[i_, inner_]] := "item " <> ToString[i] <> ": " <> errText[inner];

(* Wolfram.Symbolic's Expr: Sym 0 [name] | Var 1 [name] | IntE 2 | RealE 3
   | Str 4 | App 5 [head, args] | Raw 6 [WL atom]. Every WL expression
   converts, so this never fails. The program's variables live in
   WolfdrisVar`, so a user's own x = 5 can't leak in. *)
toWL[dSym[], e_] := symToWL[e];
conv[dSym[], e_] := symFrom[e];
symToWL[Con[0, name_]] := namedSymbol[name];
(* A plain name is the program's own variable (private context); a
   qualified one (Global`x) is a caller's symbol, e.g. from a notebook *)
symToWL[Con[1, name_]] := Which[
  StringMatchQ[name, RegularExpression["[A-Za-z$][A-Za-z0-9$]*"]], Symbol["WolfdrisVar`" <> name],
  StringMatchQ[name, RegularExpression["([A-Za-z$][A-Za-z0-9$]*`)+[A-Za-z$][A-Za-z0-9$]*"]], Symbol[name],
  True, crash["not a valid variable name: " <> name]];
symToWL[Con[2 | 3 | 4 | 6, v_]] := v;
(* WL evaluates (and canonicalises) the expression as it's built *)
symToWL[Con[5, h_, args_]] := symToWL[h] @@ Map[symToWL, conToList[args]];
(* A bare name is a System` symbol if there is one *)
namedSymbol[name_String] := If[StringFreeQ[name, "`"] && Names["System`" <> name] =!= {},
  Symbol["System`" <> name], Symbol[name]];
symFrom[e_Integer] := Con[2, e];
symFrom[e_Real] := Con[3, toDouble[e]];
symFrom[e_String] := Con[4, e];
(* System` symbols are Sym; anything else is a variable: ours by its plain
   name, a caller's (Global`x) by its full name *)
symFrom[e_Symbol] := With[{c = Context[e]}, Which[
  c === "WolfdrisVar`", Con[1, SymbolName[e]],
  c === "System`", Con[0, SymbolName[e]],
  True, Con[1, c <> SymbolName[e]]]];
symFrom[e_Rational] := Con[5, Con[0, "Rational"], listToCon[{Con[2, Numerator[e]], Con[2, Denominator[e]]}]];
symFrom[e_Complex] := Con[5, Con[0, "Complex"], listToCon[{symFrom[Re[e]], symFrom[Im[e]]}]];
symFrom[e_] /; !AtomQ[e] := Con[5, symFrom[Head[e]], listToCon[Map[symFrom, List @@ e]]];
symFrom[e_] := Con[6, e];
(* InputForm without the variables' context *)
symString[e_] := StringReplace[ToString[e, InputForm], "WolfdrisVar`" -> ""];

fromWL[d_, e_] := Catch[conv[d, e], convFail, convCrash[d, e]];
convCrash[d_, e_][{d1_, e1_}, _] := crash["fromWL: expected " <> descName[d] <> ", got " <> shortForm[e]
  <> If[d1 === d, "", " (" <> descName[d1] <> " expected, got " <> shortForm[e1] <> ")"]];
convCrash[d_, e_][err_, _] := crash["fromWL: " <> errText[err]];
fromWLMaybe[d_, e_] := Catch[Con[1, conv[d, e]], convFail, Con[0] &];
(* Either String a: the error message instead of a crash *)
fromWLEither[d_, e_] := Catch[Con[1, conv[d, e]], convFail, Con[0, errText[#1]] &];
fromText[d_, e_] := Block[{textMode = True}, fromWLEither[d, e]];

fastPack[l_] := FromCharacterCode[conToList[l]];
fastUnpack[s_] := listToCon[ToCharacterCode[s]];
fastConcat[l_] := StringJoin[conToList[l]];

(* ---- Differential equations (Wolfram.ODE) ---- *)
(* A solution is a handle: what NDSolve returns, passed around as is. The
   callback form solves for one vector-valued function; the symbolic form
   gets one function per variable. Results are {handle, tEnd}, where tEnd
   is how far the solver got (short of t1 after a blow-up), or a Failure,
   which Idris reads as a Left. *)
(* The Idris right-hand side is only called with numbers: NDSolve first
   evaluates the equations with symbolic arguments *)
odeRHS[cb_][t_?NumericQ, y_ /; VectorQ[y, NumericQ]] := cb[t, y];
odeSolve[cb_, y0_, t0_, t1_] := Module[{y, t},
  odeResult[firstMessage[NDSolve[{y'[t] == odeRHS[cb][t, y[t]], y[t0] == y0}, y, {t, t0, t1}]],
    y, t0, t1]];
odeSolveSym[t_, vars_, rhs_, y0_, t0_, t1_] := Module[{fs = odeFunctions[Length[vars]]},
  odeResult[firstMessage[NDSolve[odeEqs[t, vars, rhs, y0, t0, fs], fs, {t, t0, t1}]],
    fs, t0, t1]];
(* exact: {solutions} if DSolve finds exactly one, else {} *)
odeDSolve[t_, vars_, rhs_, y0_, t0_] := Module[{fs = odeFunctions[Length[vars]], r},
  r = Quiet[DSolve[odeEqs[t, vars, rhs, y0, t0, fs], fs, t]];
  If[MatchQ[r, {{(_ -> _Function) ..}}], {Simplify[Through[fs[t]] /. r[[1]]]}, {}]];
odeFunctions[n_] := Table[Module[{f}, f], n];
(* x' == rhs for each variable, with every variable x replaced by f[t] *)
odeEqs[t_, vars_, rhs_, y0_, t0_, fs_] := Join[
  Thread[Through[(Derivative[1] /@ fs)[t]] == (rhs /. Thread[vars -> Through[fs[t]]])],
  Thread[Through[fs[t0]] == y0]];
odeResult[{r : {{(_ -> _InterpolatingFunction) ..}}, _}, f_, t0_, t1_] := With[{h = f /. r[[1]]},
  {h, odeEnd[First[Flatten[{h}]]["Domain"], t0, t1]}];
odeResult[{_, m_}, __] := idrisFailure["NDSolve: " <> messageText[m]];
odeEnd[{{a_, b_}}, t0_, t1_] := If[t1 >= t0, b, a];
odeAt[h_List, t_] := Through[h[t]];
odeAt[h_, t_] := h[t];
odeTable[h_, a_, b_, 0] := {{a, odeAt[h, a]}};
odeTable[h_, a_, b_, k_] := Table[With[{t = a + (b - a) i/k}, {t, odeAt[h, t]}], {i, 0, k}];
(* one curve per component, also from a single vector-valued function *)
odeExportPlot[file_, h_, a_, b_, labels_] := Module[{t},
  Boole[Quiet[Check[Export[file, Plot[Evaluate[odeCurves[h, t, Length[labels]]], {t, a, b},
    PlotLegends -> labels, AxesLabel -> {"t", None}]], $Failed]] =!= $Failed]];
odeCurves[h_List, t_, _] := Through[h[t]];
odeCurves[f_, t_, n_] := Table[Indexed[f[t], i], {i, n}];

(* Evaluate, remembering the first message WL issues (for error text) *)
SetAttributes[firstMessage, HoldAll];
firstMessage[e_] := Module[{m = {}, r},
  r = Internal`HandlerBlock[{"Message", If[m === {}, m = {#}] &}, Quiet[e]];
  {r, m}];
messageText[{}] := "failed";
messageText[{Hold[Message[MessageName[s_, tag_], args___], _]}] := With[
    {tmpl = Replace[MessageName[s, tag], Except[_String] :> MessageName[General, tag]]},
  If[StringQ[tmpl],
    (* "at t == 0.." when an argument ends the sentence *)
    StringReplace[ToString[StringForm[tmpl, Sequence @@ Map[messageArg, {args}]]], ".." ~~ EndOfString -> "."],
    SymbolName[s] <> "::" <> tag]];
messageText[_] := "failed";
(* Arguments come wrapped in HoldCompleteForm; a Module variable t$123 is
   shown as t *)
messageArg[HoldCompleteForm[s_Symbol]] :=
  StringDelete[SymbolName[Unevaluated[s]], "$" ~~ DigitCharacter .. ~~ EndOfString];
messageArg[HoldCompleteForm[x_]] := x;
messageArg[x_] := x;

(* ---- Concurrency (System.Concurrency, Prelude.fork) ---- *)
(* Green threads: one kernel evaluates one expression at a time, so threads
   take turns rather than running at once. A suspended thread is just its
   continuation and the value to resume it with -- in CPS both are ordinary
   data (Clo[...]), so nothing has to capture a stack.

   Why not real parallelism: WL's only parallelism is separate kernel
   processes with copy semantics. They *can* share state
   (SetSharedVariable), but measured on WL 15.0.1 an access costs 13.7 ms
   against 600 ns for a local one, read-modify-write is not atomic (400
   shared increments gave 200), and file handles and ProcessObjects cannot
   cross at all. Idris threads share IORefs freely, so that is unusable.
   Threads here interleave: four compute threads take as long as one.

   Tail calls: nothing below may put a ";" before a call that continues a
   thread -- WL loses the tail call after CompoundExpression (the table in
   CLAUDE.md). So bookkeeping runs as an *argument* of the call that
   follows it, the same trick the codegen uses for effects. *)

threadCount = 0;        (* last id handed out; the main thread is 0 *)
curThread = 0;
(* Ready threads, FIFO: {id, continuation, value to resume with}. *)
readyQ = {};
finished[_] := False;
joined[_] := False;     (* threadWait is one-shot, as chez's semaphore is *)
joiners[_] := {};
(* errno is per thread: Idris's file code calls openFile and then reads
   errno, so a switch in between would otherwise read another thread's. *)
threadErrno[_] := 0;

readyPush[tid_, k_, v_] := AppendTo[readyQ, {tid, k, v}];

(* Resume the next ready thread. nextReady does the bookkeeping as an
   argument, so resumeThread's call stays a tail call. An empty queue here
   means every other thread is blocked -- the running one has just blocked
   or finished, so nothing can make progress. The main thread finishing
   never reaches this: its value returns through the tail calls to
   runMain, which is what ends the program. *)
schedule[] := Which[
  readyQ =!= {}, resumeThread[nextReady[]],
  timedWaiters =!= {}, resumeThread[fireTimeout[]],
  True, crash["deadlock: every thread is blocked"]];
nextReady[] := With[{t = First[readyQ]},
  readyQ = Rest[readyQ];
  clearTimed[t[[1]]];
  threadErrno[curThread] = lastErrno;
  curThread = t[[1]];
  lastErrno = threadErrno[curThread];
  fuel = sliceLength;
  t];
resumeThread[t_] := t[[2]][t[[3]]];
(* Give up the processor; the argument has already parked this thread. *)
blockOn[_] := schedule[];

(* ---- Threads ---- *)
(* fork doesn't block, so it is an ordinary foreign: it makes the child
   ready and hands back its id. *)
forkThread[act_, _] := (threadCount++;
  readyPush[threadCount, startThread[act, threadCount], unit];
  ThreadH[threadCount]);
(* An IO action is its PrimIO function: apply the world token, then the
   thread's terminal continuation (main's stays idK). *)
startThread[act_, tid_][_] := act[world, Clo[finishThread, tid]];
finishThread[tid_, _] := blockOn[markFinished[tid]];
markFinished[tid_] := (finished[tid] = True; wakeJoiners[tid]);
wakeJoiners[tid_] := With[{q = joiners[tid]},
  joiners[tid] = {};
  Scan[readyPush[#[[1]], #[[2]], unit] &, q]];

(* One-shot, as chez: the child posts its semaphore once, so a second wait
   on the same ThreadID never returns. Here it deadlocks instead of
   hanging, which is a louder version of the same bug. *)
threadWaitH[ThreadH[tid_], _, k_] := If[TrueQ[finished[tid]] && !TrueQ[joined[tid]],
  waitDone[takeJoin[tid], k],
  blockOn[parkJoiner[tid, k]]];
takeJoin[tid_] := (joined[tid] = True);
waitDone[_, k_] := k[unit];
parkJoiner[tid_, k_] := AppendTo[joiners[tid], {curThread, k}];

(* ---- Channels ---- *)
(* A one-slot buffer, as chez's is: a put blocks only while the slot is
   still full, a get only while it is empty. Waiters are FIFO, so delivery
   order is deterministic (chez wakes an arbitrary waiter). *)
chanCount = 0;
chanFull[_] := False;
chanVal[_] := Null;
chanReaders[_] := {};   (* {id, continuation} *)
chanWriters[_] := {};   (* {id, continuation, value} *)

newChannel[_, _] := (chanCount++; ChanH[chanCount]);

chanPut[_, ChanH[i_], v_, _, k_] := Which[
  chanReaders[i] =!= {}, putDone[handOff[i, v], k],
  !TrueQ[chanFull[i]], putDone[fillSlot[i, v], k],
  True, blockOn[parkWriter[i, v, k]]];
handOff[i_, v_] := With[{r = First[chanReaders[i]]},
  chanReaders[i] = Rest[chanReaders[i]];
  readyPush[r[[1]], r[[2]], v]];
fillSlot[i_, v_] := (chanVal[i] = v; chanFull[i] = True);
putDone[_, k_] := k[unit];
parkWriter[i_, v_, k_] := AppendTo[chanWriters[i], {curThread, k, v}];

chanGet[_, ChanH[i_], _, k_] := Which[
  TrueQ[chanFull[i]], deliver[takeSlot[i], k],
  chanWriters[i] =!= {}, deliver[takeFromWriter[i], k],
  True, blockOn[parkReader[i, k]]];
takeSlot[i_] := With[{v = chanVal[i]},
  chanFull[i] = False; chanVal[i] = Null;
  If[chanWriters[i] =!= {}, promoteWriter[i]];
  v];
promoteWriter[i_] := With[{w = First[chanWriters[i]]},
  chanWriters[i] = Rest[chanWriters[i]];
  chanVal[i] = w[[3]]; chanFull[i] = True;
  readyPush[w[[1]], w[[2]], unit]];
takeFromWriter[i_] := With[{w = First[chanWriters[i]]},
  chanWriters[i] = Rest[chanWriters[i]];
  readyPush[w[[1]], w[[2]], unit];
  w[[3]]];
deliver[v_, k_] := k[v];
parkReader[i_, k_] := AppendTo[chanReaders[i], {curThread, k}];

(* ---- Effect boundary ---- *)
(* Wrapped round every foreign and %extern result, but only in programs
   that use concurrency (see emitForeign and the NmExtPrim case in
   Emit.idr). Hand the value to the continuation, first giving the other
   threads a turn if this one has used up its slice. With nothing else
   runnable -- every single-threaded program -- this is one comparison, and
   Or short-circuits before the counter is even touched.
   A count rather than a clock: AbsoluteTime[] costs about as much as the
   call it guards, and counting keeps the interleaving deterministic, which
   is what lets a threaded test be diffed against chez. *)
sliceLength = 200;
fuel = 200;
step[k_, v_] := If[readyQ === {} || fuel-- > 0, k[v], switchOut[k, v]];
switchOut[k_, v_] := blockOn[parkCurrent[k, v]];
parkCurrent[k_, v_] := readyPush[curThread, k, v];

(* ---- Mutexes ---- *)
(* Recursive, as System.Concurrency documents: the owning thread may
   reacquire, and needs as many releases. Release by a non-owner is
   "unpredictable behavior" there and raises in chez; we crash. *)
mutexCount = 0;
mutexOwner[_] := Null;
mutexDepth[_] := 0;
mutexWaiters[_] := {};
newMutex[_] := (mutexCount++; MutexH[mutexCount]);

mutexAcq[MutexH[i_], _, k_] := Which[
  mutexOwner[i] === Null, ackUnit[takeMutex[i], k],
  mutexOwner[i] === curThread, ackUnit[deepen[i], k],
  True, blockOn[parkMutex[i, k]]];
takeMutex[i_] := (mutexOwner[i] = curThread; mutexDepth[i] = 1);
deepen[i_] := mutexDepth[i]++;
parkMutex[i_, k_] := AppendTo[mutexWaiters[i], {curThread, k}];
ackUnit[_, k_] := k[unit];

mutexRel[MutexH[i_], _, k_] := If[mutexOwner[i] =!= curThread,
  crash["mutexRelease: this thread does not own the mutex"],
  ackUnit[dropMutex[i], k]];
(* Release one level; at zero, hand the mutex straight to the first waiter
   so no one can take it in between (there is no preemption here anyway). *)
dropMutex[i_] := If[--mutexDepth[i] > 0, Null, handMutex[i]];
handMutex[i_] := If[mutexWaiters[i] === {},
  mutexOwner[i] = Null,
  With[{w = First[mutexWaiters[i]]},
    mutexWaiters[i] = Rest[mutexWaiters[i]];
    mutexOwner[i] = w[[1]]; mutexDepth[i] = 1;
    readyPush[w[[1]], w[[2]], unit]]];

(* ---- Condition variables ---- *)
(* conditionWait releases the mutex, blocks, and reacquires before
   returning, so waking is itself a second blocking step: the waiter is
   parked with a continuation that acquires the mutex first.
   Cooperative scheduling means there are no spurious wakeups, so a waiter
   that is woken really was signalled (chez's can wake on its own, which is
   why its own channel code re-checks in a loop). *)
condCount = 0;
condWaiters[_] := {};
newCond[_] := (condCount++; CondH[condCount]);

condWait[CondH[ci_], MutexH[mi_], _, k_] := blockOn[parkCond[ci, mi, k]];
parkCond[ci_, mi_, k_] := (
  AppendTo[condWaiters[ci], {curThread, Clo[condReacquire, mi, k]}];
  dropMutex[mi]);
condReacquire[mi_, k_, _] := mutexAcq[MutexH[mi], Null, k];

condSignal[CondH[ci_], _, k_] := ackUnit[wakeOneCond[ci], k];
wakeOneCond[ci_] := If[condWaiters[ci] =!= {},
  With[{w = First[condWaiters[ci]]},
    condWaiters[ci] = Rest[condWaiters[ci]];
    readyPush[w[[1]], w[[2]], unit]]];
condBroadcast[CondH[ci_], _, k_] := ackUnit[wakeAllCond[ci], k];
wakeAllCond[ci_] := With[{q = condWaiters[ci]},
  condWaiters[ci] = {};
  Scan[readyPush[#[[1]], #[[2]], unit] &, q]];

(* Timeouts. There is no clock driving the scheduler, so a timed wait fires
   only when nothing else can run -- which is exactly when a real timeout
   would be the difference between progress and none. The deadline orders
   several timed waiters against each other. Idris cannot tell a timeout
   from a signal (both give ()), so this is observationally faithful except
   that a timeout never fires early. *)
timedWaiters = {};   (* {deadline, tid, continuation, value, kind, id} *)
addTimed[us_, k_, v_, kind_, id_] := AppendTo[timedWaiters,
  {AbsoluteTime[] + us/10^6, curThread, k, v, kind, id}];
condWaitTimeout[CondH[ci_], MutexH[mi_], us_, _, k_] :=
  blockOn[parkCondTimed[ci, mi, us, k]];
parkCondTimed[ci_, mi_, us_, k_] := (
  addTimed[us, Clo[condReacquire, mi, k], unit, "cond", ci];
  parkCond[ci, mi, k]);

(* Drop a timed-out thread from the queue it was parked on. *)
dropWaiter["cond", ci_, tid_] := condWaiters[ci] = DeleteCases[condWaiters[ci], {tid, _}];
dropWaiter["chan", i_, tid_] := chanReaders[i] = DeleteCases[chanReaders[i], {tid, _}];
dropWaiter["sleep", _, _] := Null;   (* a sleeper is on no queue *)
(* Earliest deadline first; forget every other timed wait by that thread. *)
fireTimeout[] := With[{w = First[SortBy[timedWaiters, First]]},
  (* Nothing else can run, so waiting really is the thing to do. *)
  If[w[[1]] > AbsoluteTime[], Pause[w[[1]] - AbsoluteTime[]]];
  timedWaiters = DeleteCases[timedWaiters, {_, w[[2]], ___}];
  dropWaiter[w[[5]], w[[6]], w[[2]]];
  threadErrno[curThread] = lastErrno;
  curThread = w[[2]];
  lastErrno = threadErrno[curThread];
  fuel = sliceLength;
  {w[[2]], w[[3]], w[[4]]}];
(* A thread resumed normally has no pending timeout any more. *)
clearTimed[tid_] := timedWaiters = DeleteCases[timedWaiters, {_, tid, ___}];

(* ---- Semaphores ---- *)
(* A plain counting semaphore. chez's wait uses `when` instead of a loop and
   can leave the count at -1 (and then swallow a later post); cooperative
   handoff makes that impossible here. *)
semCount = 0;
semVal[_] := 0;
semWaiters[_] := {};
newSem[n_, _] := (semCount++; semVal[semCount] = Max[n, 0]; SemaH[semCount]);
semPost[SemaH[i_], _, k_] := ackUnit[doPost[i], k];
doPost[i_] := If[semWaiters[i] === {},
  semVal[i]++,
  With[{w = First[semWaiters[i]]},
    semWaiters[i] = Rest[semWaiters[i]];
    readyPush[w[[1]], w[[2]], unit]]];
semWait[SemaH[i_], _, k_] := If[semVal[i] > 0,
  ackUnit[semTake[i], k],
  blockOn[parkSem[i, k]]];
semTake[i_] := semVal[i]--;
parkSem[i_, k_] := AppendTo[semWaiters[i], {curThread, k}];

(* ---- Barriers ---- *)
(* Reusable: the count resets when the barrier releases. chez never resets
   its counter, so a second round there never releases -- a bug we don't
   copy. The last arriver doesn't block, as in chez. *)
barCount = 0;
barNeed[_] := 0;
barAt[_] := 0;
barWaiters[_] := {};
newBarrier[n_, _] := (barCount++; barNeed[barCount] = Max[n, 1];
  barAt[barCount] = 0; BarrierH[barCount]);
barWait[BarrierH[i_], _, k_] := If[barAt[i] + 1 >= barNeed[i],
  ackUnit[releaseBarrier[i], k],
  blockOn[parkBarrier[i, k]]];
releaseBarrier[i_] := With[{q = barWaiters[i]},
  barWaiters[i] = {}; barAt[i] = 0;
  Scan[readyPush[#[[1]], #[[2]], unit] &, q]];
parkBarrier[i_, k_] := (barAt[i]++; AppendTo[barWaiters[i], {curThread, k}]);

(* ---- Thread id and thread-local data ---- *)
threadIdH[_] := curThread;
threadDataSet[_] := False;
threadDataVal[_] := Null;
setThreadDataH[_, v_, _] := (threadDataSet[curThread] = True;
  threadDataVal[curThread] = v; unit);
(* chez hands back #f when nothing was set, typed as the caller's `a` --
   unsound, and it shows up later as an unmatched case. Crash instead. *)
getThreadDataH[_, _] := If[TrueQ[threadDataSet[curThread]],
  threadDataVal[curThread],
  crash["getThreadData: this thread has no thread data set"]];

(* ---- Non-blocking and timed channel reads ---- *)
(* Both return Maybe. chez's versions hand back '() and (box v), which is
   not Idris's constructor representation at all -- they are broken there,
   and declared partial; ours use the real Nothing/Just. *)
chanGetNB[_, ChanH[i_], _] := Which[
  TrueQ[chanFull[i]], Con[1, takeSlot[i]],
  chanWriters[i] =!= {}, Con[1, takeFromWriter[i]],
  True, Con[0]];
chanGetTimeout[_, ChanH[i_], ms_, _, k_] := Which[
  TrueQ[chanFull[i]], deliver[Con[1, takeSlot[i]], k],
  chanWriters[i] =!= {}, deliver[Con[1, takeFromWriter[i]], k],
  True, blockOn[parkReaderTimed[i, ms, k]]];
parkReaderTimed[i_, ms_, k_] := (
  addTimed[ms*1000, Clo[justK, k], timedOutMark, "chan", i];
  AppendTo[chanReaders[i], {curThread, Clo[justK, k]}]);
(* A value delivered by a putter arrives bare and becomes Just; a timeout
   arrives as the sentinel and becomes Nothing. It has to be a sentinel
   rather than Con[0], because Con[0] is itself a legitimate channel value
   (it is both Nothing and the empty list). *)
justK[k_, v_] := k[If[v === timedOutMark, Con[0], Con[1, v]]];

$ContextPath = WolfdrisRT`$savedContextPath;
End[];
