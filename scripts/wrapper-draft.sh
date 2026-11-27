#!/usr/bin/env bash
# Draft an Idris wrapper for a Wolfram Language function: read its
# SyntaxInformation, its Options and its documentation examples, run the
# examples, and write a draft wrapper plus the examples that qualify as a
# self-checking test.  Then typecheck the draft and run the test, so the
# draft arrives with evidence of what it actually does.
#
# Usage: scripts/wrapper-draft.sh Name [--no-run]
#        --no-run   skip compiling and running the generated test
#
# Output: build/drafts/<Name>/ -- build/ is gitignored, so an unreviewed
# wrapper cannot be committed or mistaken for library code.  The draft is
# module Draft.<Name>, never Wolfram.<Name>, so it cannot shadow a real
# module and promoting it means editing the module header.
#
# A draft is never trusted: mined signatures are systematically too narrow.
# See docs/wrapper-mining.md and CLAUDE.md plan item 5.
set -uo pipefail
export PATH="$HOME/.idris2/bin:$PATH"
repo=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)

run=1
name=""
while [ $# -gt 0 ]; do
  case "$1" in
    --no-run) run=0; shift ;;
    -*) echo "unknown option: $1"; exit 2 ;;
    *) name=$1; shift ;;
  esac
done
[ -n "$name" ] || { echo "Usage: scripts/wrapper-draft.sh Name [--no-run]"; exit 2; }

# A WL symbol name is letters and digits, so anything else is either a
# mistake or an attempt to write outside build/drafts (the directory guard
# below compares unnormalised paths, so "../.." would slip past it).
case "$name" in
  *[!A-Za-z0-9]*|[!A-Za-z]*)
    echo "not a Wolfram Language symbol name: $name"; exit 2 ;;
esac

out=$repo/build/drafts/$name
case "$out" in
  "$repo"/lib/*|"$repo"/tests/*|"$repo"/src/*)
    echo "refusing to write a draft under lib/, src/ or tests/"; exit 1 ;;
esac
mkdir -p "$out"

echo "== mining $name"
WRAPPER_FN="$name" WRAPPER_OUT="$out/observations.json" \
  WOLFDRIS_TIMEOUT=${WOLFDRIS_TIMEOUT:-600} \
  "$repo/scripts/run-wl" "$repo/scripts/mine-wrapper.wl" || exit 1
[ -s "$out/observations.json" ] || { echo "no observations written"; exit 1; }

echo "== drafting"
python3 "$repo/scripts/draft_wrapper.py" "$out/observations.json" "$out" \
  "${IDRIS2_SRC:-$HOME/src/Idris2}" || exit 1

echo "== typechecking the draft"
if (cd "$out" && idris2 -p wolfram --check "Draft/$name.idr" > check.log 2>&1); then
  echo "   ok"
else
  echo "   DID NOT TYPECHECK -- the draft is still written, see $out/check.log"
  sed -n '1,25p' "$out/check.log"
  exit 1
fi

if [ "$run" -eq 0 ]; then
  echo "== skipping the test (--no-run)"
else
  echo "== running the generated test"
  # The Idris driver exits 0 when code generation fails, so check the output
  # file exists too (as scripts/test.sh and paclet.sh do).
  if (cd "$out" && "$repo/scripts/wolfdris" -p wolfram --cg wolfram Main.idr \
        -o main > build_wl.log 2>&1) && [ -f "$out/build/exec/main.wl" ]; then
    (cd "$out" && WOLFDRIS_TIMEOUT=${WOLFDRIS_TIMEOUT:-600} \
       "$repo/scripts/run-wl" build/exec/main.wl 2>&1 | tr -d '\r' > actual.out)
    if (cd "$out" && diff -u expected actual.out > diff.out); then
      if grep -q "no observation qualified" "$out/expected"; then
        echo "   no observation qualified as a test -- see the report for why"
      else
        n=$(wc -l < "$out/expected")
        echo "   the draft reproduces the $n observation(s) it was tested on"
      fi
    else
      echo "   MISMATCH -- the draft does not agree with WL. This is a finding:"
      sed -n '1,25p' "$out/diff.out"
    fi
  else
    echo "   the test did not compile, see $out/build_wl.log"
    sed -n '1,20p' "$out/build_wl.log"
  fi
fi

echo
sed -n '1,12p' "$out/report.md"
echo "   full report: build/drafts/$name/report.md"
