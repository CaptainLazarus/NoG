# NoG agent guide

## Project shape

NoG is a Haskell command-line tool for versioning nested project trees.

- `src/NoG/` contains the model, repository operations, storage, and workspace
  primitives.
- `app/` contains the CLI, filesystem scanning, Git conversion, display code,
  timing diagnostics, and shell-facing behavior.
- `test/` contains the Haskell model tests plus Python lifecycle and Git
  conversion tests.
- `completion/nog.bash` contains the Bash completion script.
- `DESIGN.md`, `SEMANTICS.md`, and `README.md` are part of the contract and
  user-facing documentation.

Read the relevant section of `SEMANTICS.md` before changing repository,
workspace, branch, transfer, or conversion behavior. Keep the model as the
reference and make adapters preserve its invariants.

## Development workflow

Build and test from the repository root:

```bash
stack test
stack exec -- python3 -B test/cli.py
stack exec -- python3 -B test/git_conversion.py
stack exec -- python3 -B test/git_export.py
stack exec -- python3 -B test/git_import.py
bash test/completion.bash
```

Run `git diff --check` before committing. For CLI or filesystem changes, add a
focused regression test; do not rely on `stack test` alone because the Python
tests exercise the executable and Git boundary.

The supported Arch/Omarchy installer is `./install.sh`. It installs the binary
in `~/.local/bin` by default and installs Bash completion in
`~/.local/share/bash-completion/completions/nog`. On another POSIX system,
`stack install --test` installs the binary, while completion can be copied
manually from `completion/nog.bash`.

## Change rules

- Bump the NoG version in both `nog.cabal` and `app/Main.hs` for every
  user-visible change.
- Update `README.md` when CLI behavior, installation, or user-facing semantics
  change. Update `SEMANTICS.md` when a behavior is intended as a verification
  contract.
- Preserve the copy-based, non-destructive behavior of Git conversion and
  workspace export. Do not overwrite an existing destination.
- Keep `.nogignore` and `.gitignore` behavior documented and tested when file
  discovery changes. Already-tracked files must remain visible for edits and
  deletions even when an ignore rule matches them.
- Keep command output stable unless the change explicitly targets the output;
  test porcelain output as well as human summaries when relevant.
- Do not commit `.stack-work/`, temporary workspaces, generated binaries, or
  `.codex-attachments/`.

## Git workflow

Inspect `git status` before editing and stage only intended files. Use focused
commits with descriptive messages. Never rewrite published history or use
destructive cleanup commands to hide unrelated user changes. Push only when
the user explicitly asks for a push.
