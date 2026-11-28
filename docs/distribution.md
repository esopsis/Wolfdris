# Shipping Idris code to Wolfram users

A paclet archive is one file. Whoever receives it needs **Wolfram Engine or
Mathematica and nothing else** — no Idris, no Chez Scheme, no WSL, no copy of
this repository. The generated code carries its own copy of the Wolfdris
runtime inside it.

Everything below was run on Wolfram Language 15.0.1; the mechanics are the
same on 15.1.

## 1. Write the exports

`main` registers the functions the paclet exposes (`Wolfram.Export`):

```idris
main : IO ()
main = library
  [ fn3 "fit"   "fit[d, xs, ys] fits a degree-d polynomial ..." fitEntry
  , fn1 "roots" "roots[coeffs] gives the roots ..."             rootsEntry ]
```

Entry points take plain lists and numbers and return `Either String a`; see
[tests/paclet/Main.idr](../tests/paclet/Main.idr) and
[tests/paclet2/Main.idr](../tests/paclet2/Main.idr) for `IO` exports, records
and symbolic arguments.

## 2. Build the archive

```bash
scripts/paclet.sh --archive --version 1.0.0 \
  --description "Polynomial fitting in Idris" \
  --creator "Your Name" --license MIT \
  Main.idr PolyFit dist
```

That writes

```
dist/PolyFit/PacletInfo.wl        the directory form, for developing
dist/PolyFit/Kernel/PolyFit.wl
dist/PolyFit-1.0.0.paclet         the file you send (~40 KB for this example)
```

`--archive` is what produces the `.paclet`; it costs one Wolfram kernel run
(about 4 s on Linux, 14 s on Windows), which is why it is opt-in. The script
requires the version to be dotted digits, which is what a Wolfram paclet
version is, and names the archive `Name-Version.paclet` after it.

`PacletInfo.wl` is an ordinary file: edit it and re-archive with
`CreatePacletArchive["dist/PolyFit", "dist"]` if you need a field the script
does not offer.

**`"WolframVersion" -> "15.0+"`** is the default because 15.0 and 15.1 are what
Wolfdris is tested against. Earlier kernels are untested, not known to fail —
`--wolfram-version 14.0+` claims more than we have checked, which is the
caller's decision to make, not the script's.

## 3. Install it

```wolfram
PacletInstall["/path/to/PolyFit-1.0.0.paclet"]
Needs["PolyFit`"]

PolyFit`fit[3, xs, ys]        (* {3., -2.5, -1.5, 1.} *)
PolyFit`fit::usage            (* the usage string from fn3 *)
```

The paclet is copied into `$UserBasePacletsDirectory` (`Repository/Name-Version`),
so it stays available in later kernels and the original file can be deleted.
Installed, it is exactly two files: `PacletInfo.wl` and `Kernel/Name.wl`.

Results are ordinary Wolfram expressions. Bad arguments, a `Left`, an
`idris_crash`, an `exit` or a stack overflow all come back as

```wolfram
Failure["IdrisError", <|"MessageTemplate" -> "xs and ys differ in length"|>]
```

and the kernel carries on. Loading a paclet changes no global settings
(`$RecursionLimit`, `$Messages`, `$HistoryLength` and the rest are left alone),
and several Idris paclets can be loaded into one kernel even if they were built
from different versions of Wolfdris: each carries its runtime under its own
contexts.

## 4. Update and remove

```wolfram
PacletInstall["PolyFit-1.1.0.paclet"]   (* replaces 1.0.0: PacletFind then shows only 1.1.0 *)
PacletUninstall["PolyFit"]
```

Installing a **higher** version replaces the installed one. Installing the
**same** version again gives `$Failed` and `PacletInstall::samevers`:

```
A paclet named PolyFit with the same version number (1.0.0) is already
installed. Use PacletUninstall to remove the existing version first, or call
PacletInstall with ForceVersionInstall -> True.
```

So while iterating, either bump the version or pass
`ForceVersionInstall -> True`.

## 5. Developing without installing

```wolfram
PacletDirectoryLoad["dist/PolyFit"]     (* the directory, not the archive *)
Needs["PolyFit`"]
```

Nothing is copied anywhere, so a rebuild is picked up by the next kernel.
Two traps:

- A directory-loaded paclet **counts as installed** for the same-version
  check, so `PacletInstall` of the same name and version in that kernel fails
  with `PacletInstall::samevers`.
- `PacletUninstall` cannot remove one (`PacletUninstall::nodelete`: it does not
  reside in the standard repository). Use `PacletDirectoryUnload` or start a
  new kernel.

`PacletDirectoryLoad` also works on an extracted archive, which is how
[tests/paclet/driver.wl](../tests/paclet/driver.wl) checks that the archive is
self-contained without writing into anyone's paclet repository.

## What does not cross the boundary

- Exports take **up to three arguments** (`fn1`…`fn3`, `fnIO1`…`fnIO3`) and
  cannot return Idris functions.
- A WL symbol with a value is substituted before the call, as for any WL
  function: after `x = 5`, `deriv[x^2, x]` is `deriv[25, 5]`.
- Threads still alive when an exported function returns are discarded, as when
  an Idris `main` returns.
- The paclet is not registered with the Wolfram Paclet Repository; it is a file
  you hand over. Submitting one needs a publisher ID and review, which is
  outside what this script does.

## Building Wolfdris itself

Only needed to *compile* Idris, not to run what it produced:
[docs/new-machine.md](new-machine.md).
