# Setting up Wolfdris on a new machine

Everything needed is in the repository or built from pinned sources; nothing
has to be copied from the old machine. Times are from the development
machine (Windows 11, WSL 2 Ubuntu 26.04, WL 15.1).

## 1. Windows side

- **Wolfram**: Mathematica or Wolfram Engine with `wolframscript`, at
  `C:\Program Files\Wolfram Research\WolframScript\wolframscript.exe`
  (elsewhere: set `WOLFRAMSCRIPT` in WSL to its `/mnt/c/...` path).
  Check: `wolframscript -code 1+1`.
- **WSL 2** with Ubuntu: `wsl --install -d Ubuntu`.
- **Git** and the repository, cloned on the Windows side (the scripts are
  run from WSL through `/mnt/c/...`). `.gitattributes` keeps LF endings
  whatever `core.autocrlf` says.
- **VS Code** (optional, for editing Idris) with the **WSL** extension.

## 2. WSL side

```bash
sudo apt install chezscheme build-essential git libgmp-dev python3
cd /mnt/c/<path>/Wolfdris

scripts/build-idris.sh    # Idris 2 v0.8.0 + compiler API into ~/.idris2, 15-30 min
echo 'export PATH="$HOME/.idris2/bin:$PATH"' >> ~/.bashrc && source ~/.bashrc
scripts/build.sh          # the backend + the wolfram package, a few minutes
scripts/build-lsp.sh      # idris2-lsp for the editor (optional), ~4 min
```

## 3. Check it works

```bash
scripts/test.sh hello polyfit processes     # ~2 min; each run pays ~14 s of kernel start
```

The full checks, before relying on the machine:

```bash
scripts/watch.sh --stall 300 -- scripts/test.sh            # 20 tests, ~13 min
scripts/watch.sh --stall 400 -- scripts/conformance.sh     # ~55 min, expect 106/108
```

`conformance.sh` ends by comparing with `conformance/baseline.txt`: it must
report no regressions. `tests/processes` uses cmd.exe commands, so it only
passes where the kernel runs on Windows.

## 4. Editor (optional)

In VS Code: open the **`playground/`** folder through WSL (Ctrl+Shift+P →
"WSL: Open Folder in WSL"), trust the folder, and install the extension
`bamboo.idris2-lsp` in WSL. It needs `~/.idris2/bin/idris2-lsp` from step 2.
Open `playground/` rather than the repository root: the language server
looks for an `.ipkg` file upward from the file it checks.

The library-name highlighting (coral red):

```bash
scripts/vscode-extension.sh     # needs ~/src/Idris2 from build-idris.sh
```

then, from Windows:
`code --install-extension editor\vscode\build\wolfdris-highlight.vsix`.

## Things that differ per machine

- The repository path: nothing in the scripts depends on it.
- Driving WSL from Git Bash or PowerShell: write commands to a script file
  and run `wsl.exe -d Ubuntu -- bash /mnt/c/.../script.sh`; quoting
  `bash -c '...'` through another shell breaks easily. From PowerShell, set
  `$env:WSL_UTF8='1'`.
- Claude Code keeps its notes per machine; the working conventions it
  needs are in `CLAUDE.md` ("Working on this project").
