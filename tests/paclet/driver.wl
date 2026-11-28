(* Paclet test: load the paclets built from Main.idr -- PolyFit from its build
   directory, PolyFit2 from the .paclet archive -- and call them the way a
   notebook would.
   Numeric results are rounded to exact thousandths so the output doesn't
   depend on WL's last digits. *)
dir = FileNameJoin[{DirectoryName[$InputFileName], "build", "paclet"}];
show[label_, e_] := Print[label, ": ", ToString[e, InputForm]];
r3[e_] := Round[1000 e]/1000;

(* PolyFit2 comes from the .paclet archive scripts/paclet.sh built -- the one
   file a user is given -- not from its build directory. Extracting it and
   loading the extracted tree checks that the archive is self-contained, and
   does it without touching the user's paclet repository: PacletInstall writes
   into $UserBasePacletsDirectory, which a test has no business doing.
   This runs before the baseline below because ExtractArchive loads
   ArchiveTools` contexts of its own, which would otherwise show up as
   contexts our paclets added. *)
arch = FileNameJoin[{dir, "PolyFit2-2.0.0.paclet"}];
show["archive", FileNameTake[arch] -> FileExistsQ[arch]];
show["archive metadata", PacletObject[File[arch]][#] & /@ {"Version", "WolframVersion"}];
ex = FileNameJoin[{dir, "extracted"}];
ExtractArchive[arch, ex];
show["archive contents", Sort[FileNameTake /@ FileNames["*", ex, 3]]];

globals := {$Messages, $RecursionLimit, $IterationLimit, $HistoryLength,
  Options[$Output, CharacterEncoding]};
before = globals;
contexts = $ContextPath;

PacletDirectoryLoad[FileNameJoin[{dir, "PolyFit"}]];
Needs["PolyFit`"];
PacletDirectoryLoad[FileNameJoin[{ex, "PolyFit2-2.0.0"}]];
(* same names in two contexts on $ContextPath: WL warns, as it would for any
   two packages *)
Quiet[Needs["PolyFit2`"], General::shdw];
show["added contexts", Sort[Complement[$ContextPath, contexts]]];
show["usage", PolyFit`fit::usage];

xs = Range[-2., 2.5, 0.5];
ys = (xs + 1.5) (xs - 1.) (xs - 2.);
show["fit", r3[PolyFit`fit[3, xs, ys]]];
show["roots", Sort[r3[PolyFit`roots[{3., -2.5, -1.5, 1.}]]]];
show["complex roots", Sort[r3[PolyFit`roots[{1., 0., 1.}]]]];
show["heads", Head /@ PolyFit`roots[{1., 0., 1.}]];
show["solve", r3[PolyFit`solve[{{2., 1., -1.}, {-3., -1., 2.}, {-2., 1., 2.}}, {8., -11., -3.}]]];
show["greet", PolyFit`greet["W\[ODoubleDot]rld"] === "Hello, W\[ODoubleDot]rld!"];

(* failures: each is a Failure, and the kernel carries on *)
show["no solution", PolyFit`solve[{{1., 2.}, {2., 4.}}, {1., 1.}]];
show["not square", PolyFit`solve[{{1., 2.}}, {1., 1.}]];
show["lengths differ", PolyFit`fit[3, {1.}, {1., 2.}]];
show["leading zero", PolyFit`roots[{1., 0.}]];
show["arity", PolyFit`fit[3, xs]];
show["wrong type", PolyFit`fit[-1, xs, ys]];
show["wrong element", PolyFit`roots[{1., "a"}]];
show["crash", PolyFit`boom[1]];
show["after the crash", PolyFit`boom[0]];
show["deep recursion", PolyFit`sumTo[100000]];
show["second paclet, from the archive", PolyFit2`sumTo[10]];

show["globals unchanged", globals === before];
