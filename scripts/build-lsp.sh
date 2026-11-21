#!/usr/bin/env bash
# Build and install idris2-lsp (the language server VS Code talks to) into
# ~/.idris2/bin, against the installed Idris 2 v0.8.0 API. Run inside WSL/Linux
# after scripts/build-idris.sh. Takes about 4 minutes.
#
# idris2-lsp has no tags and no 0.8.0 branch, so the commits are pinned: its
# source is identical from 8134454 to 800fe94, a range that brackets v0.8.0
# (see CLAUDE.md, Plan item 2). Its submodules aren't used: LSP-lib is cloned
# and installed on its own, and the compiler API comes from build-idris.sh.
set -euo pipefail
LSP_COMMIT=5d46d6e
LSPLIB_COMMIT=ca77e80
export PATH="$HOME/.idris2/bin:$PATH"
mkdir -p ~/src
cd ~/src
[ -d LSP-lib ] || git clone https://github.com/idris-community/LSP-lib.git
[ -d idris2-lsp ] || git clone https://github.com/idris-community/idris2-lsp.git
(cd LSP-lib && git checkout -q "$LSPLIB_COMMIT" && idris2 --install-with-src lsp-lib.ipkg)
cd idris2-lsp
git checkout -q "$LSP_COMMIT"
make install
idris2-lsp --version
