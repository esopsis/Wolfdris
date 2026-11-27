# Conformance: Idris 2's own test suite under the wolfram backend

`scripts/conformance.sh` runs the program-running tests from Idris 2
v0.8.0's `tests/` tree against Wolfdris and compares with each test's
`expected` output (written for chez, which we mimic).

```bash
scripts/build.sh                                  # backend first
scripts/conformance.sh                            # full run, ~10 min
scripts/conformance.sh --only "chez/chez001 base/data_list001"
```

Results land in `build/conformance/` (`failures`, and each test's `output`
next to its `expected` under `build/conformance/tests/<test>/`). A full run
ends by comparing the failures with `conformance/baseline.txt`: anything
newly failing is a regression.

## How it works

- `scripts/conformance.sh` copies `chez`, `allschemes`, `allbackends`,
  `base`, `prelude`, `contrib` and `idris2` (plus `testutils.sh`) from
  `~/src/Idris2/tests` into `build/conformance/tests`, so the Idris checkout
  stays pristine, then prunes:
  - tests whose `run` contains `--cg` (they force chez/node and would
    pass without exercising us);
  - tests that never run a program (type checking / REPL evaluation only:
    backend-independent);
  - tests shipping C/Scheme/Racket sources or reading generated chez code;
  - tests importing threads, network or signal modules;
  - everything in `conformance/exclude.txt` (with reasons).
- `conformance/Runner.idr` is a `Test.Golden` runner with one
  `codegen = Default` pool per surviving directory, run as
  `runtests scripts/wolfdris --cg wolfram`, so every `run` script's
  `idris2 …` / `run X.idr` (= `--exec main`) uses our backend.
- Each program run is capped by `WOLFDRIS_TIMEOUT` (300 s; the Idris
  runner has none, and one hang blocked a whole run for 90 minutes).
  That cap is a **runaway guard, not a performance claim**. A test that is
  merely slow -- correct output in finite time -- gets its own measured
  limit from `conformance/timeouts.txt`, which the script prepends to that
  test's copy of its `run` script; the guard stays tight for every other
  test. An explicit `WOLFDRIS_TIMEOUT` in the environment overrides the
  default but not a per-test entry.

## Status (2026-11-27, after the conformance close-out)

**110 / 111 pass**, no regressions. The denominator grew by three because
three tests that were excluded as host differences turned out not to be:
two are Windows-only and now live in `conformance/exclude-windows.txt`,
and one was a real bug of ours (see below). History: 77 / 123 (first
baseline), 96 / 108 (2026-10-22, first fix round), 97 / 108 (2026-10-24,
step 4), 99 / 108 (2026-10-30, op-table dispatch fix), 103 / 108
(2026-11-01, Data.Buffer), 106 / 108 (2026-11-21, processes), 107 / 108
(2026-11-25, concurrency).

The close-out fixed three things and changed no codegen:

- **`contrib/json_001` passes.** It always produced correct output; it
  only exceeded our own 300 s guard. It now has a measured 900 s limit in
  `conformance/timeouts.txt`.
- **`base/system_info001` was a real divergence, not a host difference.**
  Idris's `idris2_getNProcessors` is `sysconf(_SC_NPROCESSORS_ONLN)` on
  Unix and `GetSystemInfo`'s `dwNumberOfProcessors` on Windows -- both
  count **logical** processors -- while our runtime answered
  `$ProcessorCount`, which counts **physical cores** (4 against `nproc`'s
  8 on the Linux machine). The runtime now reads `/proc/cpuinfo` on Unix
  (with `ReadString`: /proc files report size 0, so `Import` is
  unreliable on them) and `NUMBER_OF_PROCESSORS` on Windows, memoised,
  falling back to `$ProcessorCount`.
- **`chez/chez017` and `base/system_info_os001` are Windows-only.** They
  fail only because the Windows machine runs the compiler in WSL and the
  kernel on Windows, so the program sees Windows paths and reports
  `os == "windows"`. Both pass against a native Linux kernel, so they are
  now excluded only when `WOLFRAMSCRIPT` ends in `.exe` -- the same test
  `scripts/run-wl` uses to decide whether a path needs converting.

Processes (CLAUDE.md "Processes": `system`, `popen`, `popen2` in
cmd.exe, as C's `system()` does on Windows) fixed `base/system_run`,
`base/system_file_popen` and `allbackends/popen2`.

`Data.Buffer` (CLAUDE.md "Buffers") fixed `chez/buffer001`,
`chez/chez004`, `base/system_file_copyFile` and
`contrib/system_directory_tree_copyDir`.

The op-table dispatch fix (CLAUDE.md "Speed": primitives reached by a
hashed lookup instead of a scan of 364 rules) brought `chez/newints` and
`prelude/bind001` under the 300 s limit.

Fixed in the first round: `executeExpr` (`--exec`, REPL `:exec`); `-o`
launcher executables; memoised top-level `Lazy` constants; arithmetic
`ShiftR` on negatives; chez's crash message formats; `MkNmError`
definitions; files (C stdio semantics), directories, exit, args, env,
clock, errno, terminal size; argument passing around a `wolframscript` bug.

Step 4 (CPS + closure conversion) removed the recursion-depth failures:
`contrib/perf001` now passes; the other three no longer overflow but are
too slow for the 300 s per-program limit.

### Remaining failures (1), by bucket

| Bucket | Tests | What it needs |
|---|---|---|
| ~~Too slow (300 s limit)~~ | ~~`contrib/json_001`~~ | **Passes since 2026-11-27.** Measured on native Linux: **325 s** in the full run under `--threads 4`, **448-494 s** standalone (two runs). The contended run being the *fastest* rules contention out as the cause of that spread; what does cause it is unexplained, and the walk stall below is the suspect rather than an established one. CLAUDE.md's earlier 346 s figure (2026-11-23) is below everything measured since. Profiled on a 500-character copy: 1.21M calls, ~2,420 per character, so ~134M for the real test -- `Text.Lexer.Core.scan` 65k, `Prelude.== Eq Char` 28k, `Text.Parser.Core.doParse` 17k. **No primitive appears near the top and no `Double` op is ever called**, so the `DoublePow` fast path recorded as a candidate lever does not apply to this test at all; it is flat CPS call overhead in Idris's lexer and parser. The only known lever is direct style (est. 1.3-1.5x), which from 448-494 s would still not reach 300 s -- which is why the cap, not the speed, was the thing to settle. `chez/newints` and `prelude/bind001` left this bucket with the op-table dispatch fix (2026-10-30). Older notes: Measured 2026-10-24 (CLAUDE.md "Speed"): linear, per-call overhead plus ~14 s kernel start. |
| WL stall | `prelude/bind001` (12.5M `Con` cells) | **Not ours.** A sporadic Wolfram Language stall when walking deep nested expressions: ~1.3 us/cell normally, but roughly one walk in six runs ~100x slower or never finishes. Pure-WL reproduction in [repro-walk-stall.wl](repro-walk-stall.wl) -- no Idris involved. Ruled out: size, binding form, allocation churn, memory, kernel freshness. Passed 2026-11-23, fails since 2026-11-26; with that many walk steps a stall is near certain. Deliberately **not** in `baseline.txt`, so a real regression there still shows. Details in CLAUDE.md. |
| ~~Concurrency~~ | ~~`idris2/misc/golden001`~~ | **Passes since 2026-11-25** (CLAUDE.md "Concurrency"): green threads in the runtime. Its runner (`Test.Golden`) needs only `fork`, `makeChannel`, `channelGet` and `channelPut`, with `threads = 1`. Making it get that far also exposed a bug in `scripts/conformance.sh`, which was deleting the test's nested case `000-hello` during pruning. |

### Excluded on purpose

See `conformance/exclude.txt`. In short: C FFI, network, threads, tests
that inspect chez's generated code or chez-specific errors, chez's
`lazy=weakMemo` directive and GC foreign, and one host difference —
`-0.0` (no signed zero in WL).

`conformance/exclude-windows.txt` is applied **only** when the kernel is
the Windows one: OS name and `currentDir`, both of which pass against a
native Linux kernel. Processor count used to be on this list and is not a
host difference at all — it was our bug, now fixed.
