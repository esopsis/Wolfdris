(* Mine one Wolfram Language function for a draft Idris wrapper: its arity
   (SyntaxInformation), its options, and what its documentation examples
   actually do when run.  Used by scripts/wrapper-draft.sh, which renders the
   draft from the JSON this writes.  Observations are evidence, never
   authority: doc examples only cover what they happen to cover.

   Reads WRAPPER_FN (the function name) and WRAPPER_OUT (the JSON path) from
   the environment -- wolframscript silently drops script arguments starting
   with "-", so nothing is passed on the command line.

   Five traps live here, each of which silently produced wrong observations
   before it was found.  See docs/wrapper-mining.md.

     1. HoldComplete shields a local variable used as a pattern head, so the
        head must be injected with With[{ff = f}, ...].
     2. Extract[held, {1}, Hold][[1]] releases the hold, so arity has to come
        from Replace[held, HoldComplete[_[a___]] :> Hold[a]].
     3. MatchQ[res, f[___]] is not a test for "unevaluated": the pattern
        evaluates first, and Sort[___] evaluates to ___, so everything
        matches.  A head test is needed -- and is still not enough (4).
     4. A head test alone misreads a constructor-like result: Quantity[3,
        "Meters"] has head Quantity and arguments equal to its input, so an
        unevaluated call and a normal result are indistinguishable.  Such a
        function is reported as ambiguous, never concluded about.
     5. "%" does NOT work under wolframscript -file.  The kernel never
        numbers an input line ($Line stays 1), so Out[] evaluates to Out[0],
        which is undefined -- and comes back as a symbolic Out[0] rather than
        an error, poisoning the observation invisibly.  Prior results are
        substituted in explicitly, with Rule (not RuleDelayed: a delayed RHS
        replaced inside HoldComplete is inserted unevaluated). *)

cellTime = 10;      (* seconds per example cell *)
formCap = 120;      (* characters kept of an InputForm rendering *)

(* Doc examples run on the user's real machine.  Sections that mostly plot,
   deploy or write files are skipped; PossibleIssues is kept because failures
   are exactly the evidence we want. *)
useSections = {"BasicExamples", "Scope", "GeneralizationsExtensions",
               "Options", "PropertiesRelations", "PossibleIssues"};

(* A cell mentioning any of these is not evaluated at all. *)
sideEffectQ[held_] := ! FreeQ[held, Alternatives @@ Join[
  Symbol /@ {"Export", "Import", "Put", "PutAppend", "Save", "DumpSave",
             "OpenWrite", "OpenAppend", "WriteString", "Write", "Close",
             "CreateFile", "CreateDirectory", "DeleteFile", "DeleteDirectory",
             "CopyFile", "RenameFile", "SetDirectory", "ResetDirectory",
             "Run", "RunProcess", "StartProcess", "SystemOpen", "SendMail",
             "CloudDeploy", "CloudPut", "CloudObject", "URLFetch", "URLRead",
             "URLDownload", "Rasterize", "NotebookWrite", "NotebookSave",
             "Dynamic", "Manipulate", "Pause", "SetOptions", "Install"},
  {_Symbol?(StringStartsQ[SymbolName[#], "$"] &)}]];

(* Non-determinism disqualifies an observation as a test, but not as evidence. *)
nondetQ[held_] := ! FreeQ[held, Alternatives @@ Symbol /@
  {"RandomReal", "RandomInteger", "RandomChoice", "RandomSample",
   "RandomVariate", "RandomComplex", "RandomPrime", "Now", "Today",
   "DateObject", "AbsoluteTime", "SessionTime", "TimeUsed", "Date"}];

(* ---------- a structural summary of a value, as a type-ish string ---------- *)

typeOf[e_] := Which[
  MatchQ[e, _Integer], "Integer",
  (* A bignum real is NOT a Double. WL's MatrixRank PossibleIssues example
     is a 24-digit matrix whose last entry is 9.00000000000000000001, which
     has rank 3 at that precision and rank 2 as machine reals -- the whole
     point of the example. Calling both "Real" hid that, and the draft was
     then tested against an answer it cannot give. "BigReal" does not parse
     as an Idris scalar, so such an observation is reported, never drafted
     from and never run as a test. *)
  MatchQ[e, _Real], If[MachineNumberQ[e], "Real", "BigReal"],
  MatchQ[e, _Rational], "Rational",
  MatchQ[e, _Complex], "Complex",
  MatchQ[e, _String], "String",
  e === True || e === False, "Boolean",
  MatchQ[e, _Missing], "Missing",
  e === $Failed, "$Failed",
  MatchQ[e, _Function], "Function",
  MatchQ[e, _Symbol], "Symbol",
  MatchQ[e, _List],
    If[e === {}, "List[]",
       "List[" <> StringRiffle[DeleteDuplicates[typeOf /@ e], "|"] <> "]"],
  MatchQ[e, _Association], "Assoc",
  MatchQ[e, _Rule | _RuleDelayed], "Rule",
  True, "Other:" <> ToString[Head[e]]];

form[e_] := StringTake[ToString[e, InputForm], UpTo[formCap]];

(* The value itself where it is made of numbers, strings and booleans, so the
   renderer can emit an Idris literal without parsing InputForm. Exact
   rationals are approximated: there is no Marshal instance for Rational. *)
listCap = 32;   (* a longer literal is no use as a test case *)

jsonSafe[e_] := Which[
  MatchQ[e, _Integer | _String] || e === True || e === False, e,
  (* An arbitrary-precision real exports as e.g. 0.e-20, which is not valid
     JSON, and there is no Marshal instance for Rational -- so everything
     numeric is normalised to a machine double or rejected. *)
  MatchQ[e, _Real | _Rational],
    With[{v = Quiet[SetPrecision[e, MachinePrecision]]},
      If[MachineNumberQ[v], v, Null]],
  MatchQ[e, _List],
    If[Length[e] > listCap, Null,
      With[{vs = jsonSafe /@ e},
        If[MemberQ[vs, Null] && ! MemberQ[e, Null], Null, vs]]],
  True, Null];

(* Does the result have the same length as argument i?  One verdict per
   argument, because the matching argument is not always the first:
   LinearSolve's result matches argument 2.  This is what separates Sort
   (Vect n a -> Vect n a) from Select ((p ** Vect p a)). *)
lenVs[in_, out_] := Which[
  ! ListQ[out] || ! ListQ[in], "n/a",
  Length[out] === Length[in], "same",
  True, "differs(" <> ToString[Length[in]] <> "->" <> ToString[Length[out]] <> ")"];

(* An argument-domain message reports a call the Idris type statically
   excludes (a non-matrix where a Matrix is required), so it is NOT evidence
   that the function is partial.  A genuine-failure message is.  Anything
   else is reported as unclassified and counted conservatively. *)
domainTags = {"matrix", "arg", "argx", "argt", "argr", "argb", "argrx",
  "argtu", "argmu", "list", "normal", "intnm", "nonopt", "modp", "string",
  "intpm", "level", "seqs", "fnsym", "rvec", "lslc", "realx", "vloc",
  "shape", "depth", "bdpt", "psl", "ilsmp", "span", "partw", "pkspec"};

classifyMsg[tag_] := If[MemberQ[domainTags, tag], "domain", "failure"];

(* General::newsym is our own fresh contexts talking, not the function's
   behaviour. *)
msgInfo[ms_] := DeleteCases[DeleteDuplicates[Cases[ms,
  Hold[Message[MessageName[s_, tag_], ___], _] :>
    <|"name" -> SymbolName[s] <> "::" <> tag, "kind" -> classifyMsg[tag]|>]],
  <|"name" -> "General::newsym", _|>];

(* ---------- arity, from SyntaxInformation rather than from the examples ---------- *)

arityInfo[f_] := Module[{si = SyntaxInformation[f], pat},
  pat = "ArgumentsPattern" /. si;
  If[! ListQ[pat], Return[<|"known" -> False|>]];
  <|"known" -> True,
    "required" -> Count[pat, Verbatim[_]],
    "optional" -> Count[pat, Verbatim[_.]],
    "options" -> MemberQ[pat, Verbatim[OptionsPattern[]]],
    "variadic" -> MemberQ[pat, Verbatim[__] | Verbatim[___]],
    "pattern" -> form[pat]|>];

(* ---------- "%" (trap 5): substitute the results so far ---------- *)

subOut[held_, prior_List] := held /. Join[
  If[prior === {}, {}, {HoldPattern[Out[]] -> Last[prior]}],
  Table[HoldPattern[Out[-k]] -> prior[[-k]], {k, Length[prior]}],
  Table[HoldPattern[Out[k]] -> prior[[k]], {k, Length[prior]}]];

decode[cell_] := Replace[cell, RawBoxes[Cell[BoxData[b_], ___]] :>
  ToExpression[b, StandardForm, HoldComplete]];

(* ---------- run the documentation examples ---------- *)

mine[name_] := Module[{f = Symbol["System`" <> name], cells, obs = {}, holds},
  cells = WolframLanguageData[name, "DocumentationExampleInputs"];
  If[! MatchQ[cells, {__Rule}], Return[{}]];
  (* A function that holds its arguments must not have them evaluated
     separately: that would change what the example means. *)
  holds = Intersection[Attributes[f],
            {HoldAll, HoldFirst, HoldRest, HoldAllComplete}] =!= {};
  Do[
   If[! MemberQ[useSections, First[section]], Continue[]];
   Do[
    (* Each sequence runs in order in its own fresh context: later cells
       depend on earlier ones, but separate sequences must not see each
       other's assignments.  $Output and $Messages are emptied because an
       example's Print output and unrelated functions' messages both reach
       stdout through Quiet. *)
    Block[{$Context = "MineTmp" <> ToString[Unique[]] <> "`",
           $ContextPath = {"System`"}, $Output = {}, $Messages = {}},
     Module[{prior = {}, held, res, ah, args, ms, isCall, ambiguous},
      Do[
       held = decode[cell];
       If[! MatchQ[held, _HoldComplete], Continue[]];
       held = subOut[held, prior];
       isCall = With[{ff = f}, MatchQ[held, HoldComplete[_ff]]];
       (* A "%" standing for a cell that timed out or was skipped: the
          sentinel must never reach the function as data. *)
       If[! FreeQ[held, timedOut],
         If[isCall, AppendTo[obs, <|"section" -> First[section],
            "skipped" -> "depends on a skipped cell", "src" -> form[held]|>]];
         AppendTo[prior, timedOut]; Continue[]];
       If[sideEffectQ[held],
         If[isCall, AppendTo[obs, <|"section" -> First[section],
            "skipped" -> "side effect", "src" -> form[held]|>]];
         AppendTo[prior, timedOut]; Continue[]];
       ah = Replace[held, HoldComplete[_[a___]] :> Hold[a]];
       (* Evaluate the arguments once and apply the function to them, so a
          side effect in an argument does not happen twice. *)
       (* heldArgs is an inert marker, like timedOut: a function that holds
          its arguments must not have them evaluated separately, so only the
          arity is recorded.  Everything downstream tests ListQ[args]. *)
       (* CheckAbort: an Abort[] raised by an example escapes both
          TimeConstrained and Quiet, so without it one pathological cell
          ends the whole script with $Aborted and every observation already
          gathered is lost.  StringSplit's examples call
          ImportString[..., "CSV"], which aborts on this machine; that cost
          all 23 of its observations.  An aborted cell takes the same inert
          marker as one that timed out: both mean "this produced no value". *)
       If[isCall && ! holds,
         args = Table[CheckAbort[
                        Quiet@TimeConstrained[ah[[i]], cellTime, timedOut],
                        timedOut], {i, Length[ah]}];
         {res, ms} = withMessages[CheckAbort[
            Quiet@TimeConstrained[f @@ args, cellTime, timedOut], timedOut]],
         args = heldArgs;
         {res, ms} = withMessages[CheckAbort[
            Quiet@TimeConstrained[ReleaseHold[held], cellTime, timedOut],
            timedOut]]];
       AppendTo[prior, res];
       If[isCall,
        (* Trap 4: head alone is not enough, and for a head whose normal
           result is its own arguments the two are indistinguishable. *)
        ambiguous = Head[res] === f && ListQ[args] && (List @@ res) === args &&
                    MemberQ[Attributes[f], Protected] === False;
        AppendTo[obs, <|
          "section" -> First[section],
          "arity" -> Length[ah],
          "held" -> holds,
          "in" -> If[ListQ[args], typeOf /@ args, {"HELD"}],
          "inForms" -> If[ListQ[args], form /@ args, {form[ah]}],
          "out" -> Which[
             res === timedOut, "TIMEOUT",
             Head[res] === f && ListQ[args] && (List @@ res) === args, "UNEVALUATED",
             True, typeOf[res]],
          "outForm" -> If[res === timedOut, "", form[res]],
          "inJSON" -> If[ListQ[args], jsonSafe /@ args, {}],
          "outJSON" -> If[res === timedOut, Null, jsonSafe[res]],
          "lenVs" -> If[res === timedOut || ! ListQ[args],
                        {}, Table[lenVs[args[[i]], res], {i, Length[args]}]],
          "msgs" -> msgInfo[ms],
          "nondet" -> nondetQ[held],
          "src" -> If[ListQ[args],
                      name <> "[" <> StringRiffle[form /@ args, ", "] <> "]",
                      form[held]]|>]],
       {cell, seq}]]],
    {seq, Last[section]}],
   {section, cells}];
  obs];

SetAttributes[withMessages, HoldAll];
withMessages[e_] := Module[{m = {}, r},
  r = Internal`HandlerBlock[{"Message", AppendTo[m, #] &}, Quiet[e]];
  {r, m}];

(* ---------- main ---------- *)

name = Environment["WRAPPER_FN"];
out = Environment["WRAPPER_OUT"];
If[! StringQ[name] || ! StringQ[out],
  Print["mine-wrapper.wl: set WRAPPER_FN and WRAPPER_OUT"]; Exit[2]];

If[Names["System`" <> name] === {},
  Print["mine-wrapper.wl: no such System` symbol: " <> name]; Exit[1]];

sym = Symbol["System`" <> name];

(* Indeterminate and Infinity cannot be exported as JSON, and Export then
   writes a zero-byte file rather than failing -- so every observation is
   checked, and the two value fields are dropped from any that will not
   encode. *)
jsonOK[x_] := StringQ[Quiet[Check[ExportString[x, "JSON"], $Failed]]];
safeObs[o_] := Module[{stripped},
  If[jsonOK[o], Return[o]];
  stripped = Append[o, {"inJSON" -> {}, "outJSON" -> Null}];
  (* A stripped observation is marked skipped, so the renderer's existing
     filter drops it instead of meeting an observation with no "in" key. *)
  If[jsonOK[stripped], stripped,
     <|"section" -> Lookup[o, "section", "?"],
       "skipped" -> "value could not be encoded as JSON", "src" -> ""|>]];

(* Quiet wraps the whole pass, not just each cell: inspecting a result that
   came back unevaluated (Length, ToString) can re-trigger its messages. *)
result = Quiet[<|
  "name" -> name,
  "wlVersion" -> ToString[$VersionNumber],
  "attributes" -> ToString /@ Attributes[sym],
  "sections" -> useSections,
  "arity" -> arityInfo[sym],
  "optionNames" -> Sort[ToString /@ Keys[Options[sym]]],
  "observations" -> safeObs /@ mine[name]|>];

If[! jsonOK[result],
  Print["mine-wrapper.wl: observations could not be encoded as JSON"]; Exit[1]];
Quiet[Export[out, result, "JSON"]];
Print["mined " <> name <> ": " <>
  ToString[Length[result["observations"]]] <> " observations"];
