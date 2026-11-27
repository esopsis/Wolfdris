#!/usr/bin/env bash
# Run Idris 2's own test suite against the wolfram backend.
# Usage: scripts/conformance.sh [--only "chez/chez001 base/data_list001"] [--threads N]
# Run inside WSL after scripts/build.sh. Results: build/conformance/failures,
# compared against conformance/baseline.txt (the tests expected to fail).
set -uo pipefail
export PATH="$HOME/.idris2/bin:$PATH"
repo=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
src=${IDRIS2_SRC:-"$HOME/src/Idris2/tests"}
work="$repo/build/conformance"
only=""; threads=4
while [ $# -gt 0 ]; do
  case "$1" in
    --only) only=$2; shift 2 ;;
    --threads) threads=$2; shift 2 ;;
    *) echo "unknown argument: $1"; exit 2 ;;
  esac
done

# 1. Fresh copy, so the Idris checkout stays pristine.
rm -rf "$work/tests"; mkdir -p "$work/tests"
for d in testutils.sh chez allschemes allbackends base prelude contrib idris2; do
  cp -r "$src/$d" "$work/tests/"
done
cd "$work/tests" || exit 1

# 2. Prune to tests that run a program with our backend.
drop() { rm -rf "$1"; }
while read -r dir; do
  run="$dir/run"
  # A directory inside another test directory holds that test's own cases
  # (idris2/misc/golden001/000-hello), not a test of its own: its `run` is
  # driven by the parent, and the rules below would judge it on its own and
  # delete it. The runner only looks one level down (two under idris2), so
  # it never treats one as a test either.
  parent=$(dirname "$dir"); nested=0
  while [ "$parent" != "." ] && [ "$parent" != "/" ]; do
    if [ -f "$parent/run" ]; then nested=1; break; fi
    parent=$(dirname "$parent")
  done
  if [ "$nested" -eq 1 ]; then continue; fi
  if grep -q -- '--cg' "$run"; then drop "$dir"; continue; fi
  if ! grep -qE '^\s*run |--exec|:exec|-o |build/exec' "$run" \
     && ! { [ -f "$dir/input" ] && grep -q ':exec' "$dir/input"; }; then
    drop "$dir"; continue
  fi
  if grep -q '_app' "$run" \
     || [ -n "$(find "$dir" \( -name '*.c' -o -name '*.h' -o -name '*.ss' -o -name '*.scm' -o -name '*.rkt' \) -print -quit)" ] \
     || grep -rqE 'import +(System\.Concurrency|System\.Future|Network\.|System\.Signal)' "$dir" --include='*.idr'; then
    drop "$dir"; continue
  fi
done < <(find . -name run -printf '%h\n' | sort)
grep -vE '^\s*(#|$)' "$repo/conformance/exclude.txt" | awk '{print $1}' | while read -r t; do drop "$t"; done
# Some tests only fail because the kernel is the Windows one (Windows paths,
# os == "windows") while the suite runs from WSL. They pass against a native
# Linux kernel, so excluding them everywhere would hide two real passes. The
# .exe test is the one scripts/run-wl uses to decide whether a path needs
# converting, so the two agree about which kernel is in play.
ws=${WOLFRAMSCRIPT:-$(command -v wolframscript ||
  echo "/mnt/c/Program Files/Wolfram Research/WolframScript/wolframscript.exe")}
case "$ws" in
  *.exe) echo "Windows kernel: applying conformance/exclude-windows.txt"
         grep -vE '^\s*(#|$)' "$repo/conformance/exclude-windows.txt" \
           | awk '{print $1}' | while read -r t; do drop "$t"; done ;;
esac
echo "tests after pruning: $(find . -name run | wc -l)"

# 3. Build the runner and run it. The Idris runner has no per-test timeout,
# so a hanging program would block the whole run; cap each one. This is a
# runaway guard, not a performance claim.
export WOLFDRIS_TIMEOUT=${WOLFDRIS_TIMEOUT:-300}

# A test that is merely slow -- correct output in finite time -- is not what
# that guard is for, so it gets its own limit from conformance/timeouts.txt
# rather than the guard being loosened for every other test. We run from our
# own copy of the tree, so the limit can simply be prepended to the test's
# `run` script (none of them has a shebang). An explicit WOLFDRIS_TIMEOUT in
# the environment overrides the default but not these: a per-test limit is a
# measured fact about that test, not a preference.
if [ -f "$repo/conformance/timeouts.txt" ]; then
  while read -r t secs _; do
    case "$secs" in ''|*[!0-9]*) echo "timeouts.txt: not a number: $t $secs"; exit 2 ;; esac
    if [ -f "$t/run" ]; then
      sed -i "1i export WOLFDRIS_TIMEOUT=$secs" "$t/run"
      echo "time limit for $t: ${secs}s"
    fi
  done < <(grep -vE '^[[:space:]]*(#|$)' "$repo/conformance/timeouts.txt")
fi
( cd "$repo/conformance" && idris2 --build runner.ipkg > /dev/null ) || exit 1
args=("$repo/scripts/wolfdris" --cg wolfram --timing --threads "$threads" --failure-file "$work/failures")
[ -n "$only" ] && args+=(--only "$only")
"$repo/conformance/build/exec/runtests" "${args[@]}"

# 4. Compare with the baseline (only meaningful for full runs).
if [ -z "$only" ] && [ -f "$repo/conformance/baseline.txt" ]; then
  sort -u "$work/failures" > "$work/failures.sorted"
  # Only tests that ran this time (excluded/pruned ones aren't "passing").
  find . -name run -printf '%h\n' | sed 's|^\./||' | sort -u > "$work/ran.sorted"
  grep -vE '^\s*(#|$)' "$repo/conformance/baseline.txt" | sort -u \
    | comm -12 - "$work/ran.sorted" > "$work/baseline.sorted"
  echo "---- newly failing (regressions):"; comm -13 "$work/baseline.sorted" "$work/failures.sorted"
  echo "---- newly passing:"; comm -23 "$work/baseline.sorted" "$work/failures.sorted"
fi
