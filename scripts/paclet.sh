#!/usr/bin/env bash
# Build a paclet from an Idris library program: one whose main is
# Wolfram.Export.library [...]. Run inside WSL/Linux after scripts/build.sh.
#
# Usage: scripts/paclet.sh [options] Main.idr Name outdir [idris options...]
#   --archive               also write outdir/Name-Version.paclet, the single
#                           file a user installs with PacletInstall (one
#                           Wolfram kernel run; ~4 s on Linux, ~14 s on Windows)
#   --version V             paclet version, dotted digits (default 0.1.0)
#   --description D         the "Description" field
#   --creator C             the "Creator" field (omitted unless given)
#   --license L             the "License" field (omitted unless given)
#   --wolfram-version V     the "WolframVersion" requirement (default 15.0+,
#                           the versions Wolfdris is tested against; earlier
#                           kernels are untested, not known to fail)
# Options come before the three positional arguments; anything after outdir is
# passed to the Idris compiler.
#
# Writes outdir/Name/PacletInfo.wl and outdir/Name/Kernel/Name.wl. In WL, from
# the directory:
#   PacletDirectoryLoad["outdir/Name"]; Needs["Name`"]
# or, from the archive (no Idris and no Wolfdris needed on that machine):
#   PacletInstall["outdir/Name-0.1.0.paclet"]; Needs["Name`"]
# See docs/distribution.md.
set -euo pipefail
export PATH="$HOME/.idris2/bin:$PATH"
repo=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)

usage='usage: scripts/paclet.sh [options] Main.idr Name outdir [idris options...]'
archive=0 version=0.1.0 description="Built from Idris 2 by Wolfdris"
creator= license= wolframVersion="15.0+"
while [ $# -gt 0 ]; do
  case "$1" in
    --archive)          archive=1; shift ;;
    --version)          version=${2:?}; shift 2 ;;
    --description)      description=${2:?}; shift 2 ;;
    --creator)          creator=${2:?}; shift 2 ;;
    --license)          license=${2:?}; shift 2 ;;
    --wolfram-version)  wolframVersion=${2:?}; shift 2 ;;
    -*) echo "unknown option: $1"; echo "$usage"; exit 2 ;;
    *) break ;;
  esac
done
[ $# -ge 3 ] || { echo "$usage"; exit 2; }
src=$1 name=$2 out=$3; shift 3

# A paclet name has to be a WL context name and a paclet version is a dotted
# number; the archive file is named after both.
case "$name" in
  *[!A-Za-z0-9]*|[!A-Za-z]*) echo "not a usable paclet name: $name"; exit 2 ;;
esac
case "$version" in
  *[!0-9.]*|.*|*.|*..*) echo "not a paclet version: $version"; exit 2 ;;
esac

dir="$out/$name"
build="$out/.build-$name"
mkdir -p "$dir/Kernel" "$build"
"$repo/scripts/wolfdris" -p wolfram "$@" --cg wolfram \
  --directive library --directive "package=$name" \
  --build-dir "$build" "$src" -o "$name"
# The Idris driver exits 0 even when code generation fails
[ -f "$build/exec/$name.wl" ] || { echo "paclet.sh: compiling $src failed"; exit 1; }
cp "$build/exec/$name.wl" "$dir/Kernel/$name.wl"

# Text fields become WL string literals, so " and \ have to be escaped.
wlstr() { printf '"%s"' "$(printf '%s' "$1" | sed -e 's/\\/\\\\/g' -e 's/"/\\"/g')"; }
{
  echo 'PacletObject[<|'
  echo "  \"Name\" -> $(wlstr "$name"),"
  echo "  \"Version\" -> $(wlstr "$version"),"
  echo "  \"Description\" -> $(wlstr "$description"),"
  [ -n "$creator" ] && echo "  \"Creator\" -> $(wlstr "$creator"),"
  [ -n "$license" ] && echo "  \"License\" -> $(wlstr "$license"),"
  echo "  \"WolframVersion\" -> $(wlstr "$wolframVersion"),"
  echo "  \"Extensions\" -> {{\"Kernel\", \"Root\" -> \"Kernel\", \"Context\" -> {\"$name\`\"}}}"
  echo '|>]'
} > "$dir/PacletInfo.wl"
echo "paclet $name: $dir"

if [ "$archive" = 1 ]; then
  # The archive step runs in the kernel. The script is written into outdir and
  # locates the paclet relative to $InputFileName, so no path has to be
  # converted for a Windows kernel (scripts/run-wl already converts the script
  # path itself, and $InputFileName is then a path that kernel can use).
  cat > "$out/.archive-$name.wl" <<EOF
root = DirectoryName[\$InputFileName];
r = CreatePacletArchive[FileNameJoin[{root, "$name"}], root];
If[StringQ[r], Print["archive: ", FileNameTake[r]], Print["archive failed: ", r]; Exit[1]];
EOF
  "$repo/scripts/run-wl" "$out/.archive-$name.wl"
  pac="$out/$name-$version.paclet"
  [ -f "$pac" ] || { echo "paclet.sh: no archive at $pac"; exit 1; }
  echo "paclet $name: $pac ($(wc -c < "$pac") bytes)"
fi
