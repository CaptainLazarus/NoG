# NoG (Not Git)

NoG is a local version control system for nested projects. Commit changes
across a hierarchy, pin a child to its own branch, or develop a subtree
independently and bring it back.

Current release: `0.3.1`.

## Try the CLI

On Omarchy or Arch Linux, run `./install.sh` as your normal user from this
repository. It installs missing system dependencies, reuses Stack if present,
and lets Stack fetch the project's compiler and libraries. It runs the Haskell
tests and installs `nog` in `~/.local/bin`. Set `NOG_BIN_DIR` to choose another
destination. Only system package installation needs elevated privileges.

On other supported POSIX systems with Stack and build dependencies already
installed, run `stack install --test`. Make sure the directory printed by
`stack path --local-bin` is on your PATH.
Run `nog --help` for the command list. Try this outside any NoG workspace.
Every command has focused help, for example `nog import --help` and
`nog export git --help`.

The installer also installs Bash completion for NoG in
`~/.local/share/bash-completion/completions/nog`. Start a new shell (or source
`/usr/share/bash-completion/bash_completion`) and use Tab after `nog` to
complete commands, options, and filesystem paths. To install it manually,
copy `completion/nog.bash` to that completion directory.

```bash
nog init Research
cd Research
nog init Parser
nog init CubeSat
echo number > Parser/grammar
echo 400 > CubeSat/orbit
nog add Parser CubeSat
nog commit -m "Create both projects"
echo expression > Parser/grammar
echo 450 > CubeSat/orbit
nog -p Parser commit -m "Extend grammar"
nog status
nog commit -m "Raise orbit"
nog log
nog checkout 1
cat CubeSat/orbit
nog switch main
```

The first commit starts at the root. Inside a workspace, `nog init DIR`
creates or promotes a nested project. The project takes ownership of tracked
files and nested projects under that path. Use `nog add` to track new files.
It reads directories recursively and skips symlinks, metadata and nested
repositories. There is no staging area. Further edits and deletions of
tracked files are included automatically when you commit their project.
`nog add` summarizes newly tracked files and counts each path once. Use
`nog add --quiet .` to suppress the summary or `nog add -- --quiet` to track
a file named `--quiet`. Set `NOG_AUTHOR` to override the current OS username.
NoG also honors `.gitignore` and `.nogignore` files while finding untracked
files. Rules are applied from the workspace root down to each directory;
`.nogignore` is read after `.gitignore` in the same directory, and the last
matching rule wins. Common Git-style `*`, `?`, `**`, trailing-slash directory
rules, and `!` negation are supported. Ignored untracked files stay out of
`add` and `status`, while edits and deletions to files already tracked by NoG
remain visible.

When `nog discover`, `nog add` or `nog status` finds a nested NoG workspace,
it skips the entire directory and suggests `nog attach` on standard error.
Quiet add and porcelain status suppress this hint. To bring the projects
together, move the independent workspace outside the parent, then run
`nog attach ../Independent` from the intended parent project. This copies
the tracked content and leaves the independent workspace intact.

`nog status` shows one line per project in the selected subtree. Each line
counts only that project's own files. Use `nog status --details` (or `nog status -d`) to see paths.
Status keeps a local metadata/digest manifest in `.nog/manifest`, so repeated
checks can skip rereading files whose identity, size and timestamps are unchanged.
The manifest contains no tracked-file payloads.

```text
.  [main]  clean
CubeSat  [main]  1 modified, 2 untracked
Parser  [experiment (pinned)]  1 added
```

For scripts, `nog status --porcelain` (or `nog status -P`) prints only changes and is silent when
clean. Each line starts with a code and two spaces, followed by a path
relative to the workspace root. Codes are `A` added, `M` modified, `D` deleted,
`?` untracked, `N` new project and `R` moved project. A move lists the old and
new paths separated by a tab. Paths escape backslash, tab, carriage return
and newline as `\\`, `\t`, `\r` and `\n`.

Commands default to the nearest project containing your current directory.
Use `nog -p PATH COMMAND` to select a project explicitly. Paths are relative
to your current directory. `nog projects` lists mounts and branch selections.
By default, `nog commit` includes descendants that inherit the selected
project's branch. Use `nog commit --all -m "Message"` (or `-a`) to include
pinned descendants in the same commit. Sibling edits stay pending.
Use a full ID from `nog log` for checkout or just the number for a local
commit. Checkout restores the whole workspace. Use `nog branch NAME` at the
root to start work from that point.

```bash
nog -p Parser switch experiment
nog projects
nog -p Parser inherit
nog -p Parser detach ../standalone
cd ../standalone
echo term > grammar
nog commit -m "Add term"
cd ../Research
nog attach ../standalone
```

Use `nog -p Parser extract ../copy` to keep the original in place.
Extract and detach require a fresh destination outside existing workspaces
with an existing parent directory. Detach saves the copy before recording
removal. If the parent update fails, inspect both workspaces before retrying.
Attach keeps the source workspace. Transfers include tracked files only.

### Workspace settings

Use `nog config` or `nog config list` to see the transfer default and branch
policies for this workspace. A policy maps a root branch name to one or more
descendant branches. For example, prepare a `stable` branch on `Parser`,
then select it whenever the root switches to `release`.

```bash
nog -p Parser switch stable
nog -p Parser inherit
nog config set policy release Parser stable
nog config get policy release Parser
nog switch release
nog projects
nog switch main
nog config unset policy release Parser
```

Paths resolve to project IDs, so mappings follow renames and moves. Any root
branch name works. Add another mapping with the same root name to select a
second project. `nog config unset policy release` removes all its mappings.
Policy edits take effect on the next root `switch` or `branch`. A missing
project or target branch stops the whole switch. Create target branches first.

A policy temporarily pins each mapped project. While it applies, direct
switches and `inherit` on that project are blocked. Leaving the root branch
restores each previous pin or resumes inheritance, even after reopening the
workspace. Unrelated pins stay in effect. A historical `checkout` clears all
selections, including saved overrides, and keeps the policy definitions.

Use `--pins MODE` on `extract`, `detach` or `attach` to override the workspace
default for one operation. For example, `nog config set pins preserve` sets
the default, `nog config get pins` shows it and `nog config unset pins` resets
it to `auto`.

| Mode | Extract or detach | Attach |
|---|---|---|
| `auto` | Keep the active root branch and descendant pins | Inherit when the incoming root matches its parent, otherwise pin it. Keep descendant pins. |
| `preserve` | Same as `auto` | Explicitly pin the incoming root even when it matches its parent. Keep descendant pins. |
| `inherit` | Keep the active root branch and have descendants inherit it | Select the destination parent's branch throughout the incoming subtree and remove its pins. |

Inheritance restores the corresponding branch contents. Other branch heads
remain available. A new standalone subtree starts with default settings.
Configured workspaces use NoG-v4 storage and require NoG 0.3.0 or later.
Workspaces with default settings and no active policy overrides use NoG-v3.
NoG 0.3.1 also improves branch completion and reports project paths in
configuration, transfer, and synchronization errors.

Read the [filesystem limits](DESIGN.md#filesystem-workspaces) before using
real projects.

## Git conversion (Linux)

Run these from the directory containing your source. Use a fresh sibling
directory for every output. Discovery and dry runs are read-only.

```bash
nog discover Research
nog import git Research -r -n
nog import git Research -r -o Research-NoG
nog export git Research-NoG -n
nog export git Research-NoG -o Research-Git
```

Omit `--recursive` (or `-r`) for one Git worktree. With it, each discovered worktree
becomes a project under its nearest enclosing project. If the source folder
has no repository, NoG creates a root to hold them. An integration commit
joins the current tips. Earlier commits contain only that repository's files
and its ancestor mounts. Use `nog projects` inside the copy to see which
branches are pinned.

Import reads local branches and preserves merge parents, authors, author
times, messages, executable modes and file bytes. Staged and unstaged edits
and deletions are carried into the pending NoG workspace; untracked, ignored
and ordinary files outside repositories stay in the source. Import stops for
shallow history, missing local HEAD, non-UTF-8 names or messages, and
unsupported Git entries such as symlinks. Git submodules (`160000` gitlinks)
are skipped during discovery and import; their separate repositories remain
outside the NoG workspace. Files are read as raw bytes without running
checkout filters. Blob reads use Git's batch API. NoG state uses a shared
content table, so a file's bytes are serialized once even when many historical
snapshots refer to the same content.

Import copies the current tracked files to the destination before loading
history. You can edit ordinary files while history is being read; wait for
the final `Created DEST` message before using other `nog` commands there.

**Reversing a conversion.** Keep using the untouched source to undo a
conversion. The output is independent. For each imported project,
`.nog/git/` also holds a Git bundle of the original local branches and tags,
a matching `.source` file with the source path and refs, and a shared
`commits` map. To restore original committed Git objects separately, use
`git clone /path/to/PROJECT.bundle fresh-directory`. Bundles omit unstaged
edits, remote-only refs, stashes, hooks and local configuration.

Export requires a clean NoG root on a branch. Both export and dry runs read
tracked files directly and leave the source's status cache untouched.
By default, export builds one Git repository. Root branches use matching
commits where possible and synthetic integration
commits for mixed project tips. Other commits remain addressable through
`refs/nog/commits/`. Combined and separate exports preserve executable modes
recorded at Git import, even for files since deleted. Where no import record
exists, export uses the current file's executable bit or defaults to a regular
non-executable file if it is absent. Export verifies bytes, modes and parent
lists, runs Git's integrity check and records the ID mapping in `.git/nog-commits`.
Git IDs can change. Git does not encode NoG's
project boundaries, empty mounts or branch pins, and original Git tags
are available in the bundles. Keep the NoG source for that information.

### Separate Git repositories

`nog export git DIR --separate` (or `-s`) creates one repository per selected
project. Each contains that project's own files and history. The output
mirrors the project paths below the anchor. From outside `DIR`, the anchor
defaults to the workspace root. Inside `DIR`, it defaults to the project
containing your current directory. To override either default, put `-p PATH`
before `export`. The path must name a project in `DIR` and is resolved from
your current directory.

```bash
nog export git Research -s -n
nog export git Research -s -R -a -o Research-Git
nog -p Research/Parser export git Research -s -R -D 0 -o Parser-Git
```

- `--depth N` (`-D N`) counts project levels. The default of 1 includes direct
  children, even when a mount spans several directories. Both dry runs and
  exports list deeper descendants omitted by the limit.
- `--all` (`-a`) includes every descendant regardless of depth.
- `--root` (`-R`) adds the anchor itself. Combine it with `--depth 0` to
  export the anchor alone. An empty selection is an error.

The top-level `nog-export.json` records project IDs, paths, branch selections,
pins, Git hashes, commit origins and parent mappings. Export fails before
writing if a selected project or tracked file would occupy that path or
need it as a directory. Files named `nog-export.json` inside child
repositories are safe.

### Bring Git changes back into NoG

Start with a separate export made by NoG 0.2.0 or newer. Keep the export
manifest and each repository's `.git/nog-commits` file. By default you also
need the original NoG workspace. Older exports lack the required mappings.
Make a new export and transfer any independent work into it before syncing.

```bash
nog export git Research -s -R -a -o Research-Git
# Work and commit in the exported Git repositories.
nog sync git Research-Git --base Research --dry-run
nog sync git Research-Git --base Research -o Research-Updated
```

Use a clean NoG base on a branch. Sync reads both inputs and publishes a
verified copy in a fresh directory outside them. A dry run checks the
manifest, histories and pending changes without creating files. For the next
sync, use `--base Research-Updated` and a new destination. Commit pending
changes in the copy first. Use full IDs from `nog log` to check out commits
from earlier workspaces.

- Sync keeps projects outside the export, including new local siblings.
  Keep exported projects at their original mounts. A partial export updates
  only its listed projects.
- Each exported project's checked-out Git branch selects its branch in the
  result. Existing pins survive, and differing child selections become pins.
  Sync checks all local branches, including inactive ones. It adds new Git
  branches, fast-forwards compatible heads and keeps newer NoG heads.
  Deleting a Git branch leaves the corresponding NoG branch available.
- Divergent branches stop the entire sync. The error identifies the project
  and branch. Reconcile both histories before retrying. Sync never forces a
  branch or creates an automatic merge.
- Staged and unstaged changes appear as pending NoG changes using the final
  working bytes of tracked paths. There is no separate index in NoG.
  Untracked files stay in Git. If a pending edit conflicts with newer NoG
  content, sync stops. Git commits retain their merge parents and executable
  modes. Ordinary NoG status tracks bytes and project structure, so commit
  mode-only changes in Git before syncing.

### Recover without the original workspace

For a portable copy, include the recovery archive when exporting. This
requires a separate export from the workspace root that includes the root
and every descendant. A finite depth works if it reaches every project.

```bash
nog export git Research -s -R -a --with-recovery -o Research-Backup
nog sync git Research-Backup --dry-run
nog sync git Research-Backup -o Research-Restored
```

Keep the entire export directory, including hidden `.git` directories.
An ordinary Git clone or push omits the recovery archive and NoG mappings.
The root repository's `.git/nog-recovery` contains the complete NoG state at
export time and conversion metadata. **It can include deleted files,
previously detached projects, source paths and original Git bundles.**
Recovery is opt-in because this adds size and can expose historical data.
Untracked workspace files are excluded.

Without `--base`, sync verifies the archive and manifest, restores the saved
state in memory and then applies subsequent Git commits and pending edits.
The result has a fresh writer identity. Pass a clean previous result with
`--base` to retain later NoG work on the next sync. An explicit base takes
precedence over the archive.

## Library and tests

Run `stack test` for the model, filesystem and recovery checks. Run
`stack exec -- python3 test/cli.py` after building to exercise the executable
in disposable workspaces. Run `stack exec -- python3 test/git_conversion.py`
for Git round trips and source preservation checks.
See the [semantic contract](SEMANTICS.md) for the invariants and operation
laws those tests are intended to verify.
Run `stack ghci nog:lib` from this directory, then enter the following in GHCi.

```haskell
:script demo.ghci
projects (working joined)
history "a" joined
filesystem (working past)
```

The demo changes Parser and CubeSat in one commit, moves Parser, restores
the earlier tree, switches branches with PwCC pinned, then develops PwCC
independently and reattaches it. The last history contains two original
lab commits and the parser edit from the remote workspace.

## Disk workspace

In `stack ghci nog:lib`, try this in a fresh temporary directory.

```haskell
import NoG
import NoG.Workspace
import System.Posix.Temp (mkdtemp)
import Data.Time (getCurrentTime)
dir <- mkdtemp "/tmp/nog-demo-"
let run action = action >>= either fail pure
_ <- run (initWorkspace dir "lab" "r" "Research")
_ <- run (updateWorkspace dir (initProject "r" "p" "Parser"))
writeFile (dir ++ "/Parser/code") "first"
_ <- run (trackFile dir "p" "code")
t <- getCurrentTime
_ <- run (updateWorkspace dir (commit "r" All "Ada" t "initial"))
writeFile (dir ++ "/Parser/code") "second"
_ <- run (updateWorkspace dir (commit "p" Inherited "Ada" t "edit"))
_ <- run (updateWorkspace dir (checkout ("lab",1)))
readFile (dir ++ "/Parser/code")
run (openWorkspace dir) >>= print . tips . base
```

Each operation opens and closes the workspace. Pass the operation itself
to `updateWorkspace` so it runs on the latest tracked files. Use `trackFile`
with a project ID and a project-relative path to adopt an existing file.
New files stay untracked until adopted. You can also create files directly
with `updateWorkspace dir (editFile "p" "new" (Just "content"))`.
NoG syncs files and directory changes before reporting success. If a sync
fails after publication, reopen the workspace to check which state is visible.
See [filesystem limits and recovery](DESIGN.md#filesystem-workspaces).

## Development

The repository has a short agent and contributor guide in [`AGENTS.md`](AGENTS.md).
It documents the source layout, version-bump rule, expected test matrix, and
files that must not be committed. For a complete local check, run:

```bash
stack test
stack exec -- python3 -B test/cli.py
stack exec -- python3 -B test/git_conversion.py
stack exec -- python3 -B test/git_export.py
stack exec -- python3 -B test/git_import.py
stack exec -- python3 -B test/git_sync.py
stack exec -- python3 -B test/git_recovery.py
bash test/completion.bash
git diff --check
```

The Haskell suite checks the model and durability properties. The Python
scripts exercise the built executable, filesystem lifecycle, Git import,
export, sync, ignore files, and conversion failure paths. The completion test
checks command, option, and project-branch candidates without requiring a
particular shell profile.

## Model

- The filesystem is a tree of relative paths. File contents are strict
  `ByteString` values (`Content`). Ordinary directories are implicit, and
  project roots can be empty.
  Use `editFile` with `Just content` to write and `Nothing` to delete.
- The project tree assigns stable IDs to named mounts. Supply unique IDs
  when creating projects. `initProject` promotes a directory and adopts
  its contents. Rename and move preserve identity. Commit structural changes
  from a common ancestor when they affect more than one project.
- The commit graph stores immutable snapshots, previous tips per project
  and shared origins. `history` follows the current subtree's project tips
  in dependency order and counts a shared commit once. Independent changes
  have no required relative ordering.
- Each operation returns an Either result. Keep the previous value on failure.
  The caller supplies timestamps, authors and a fresh workspace name for
  each independent writer. IDs are workspace names paired with counters.

## Branches and transfers

`commit` takes a project and either `Inherited` or `All`. The latter includes
overrides. Other pending edits stay in the working snapshot. `switch` creates
missing branches on demand. Switching a child pins it until `inherit`.
A historical `checkout` clears workspace selections and keeps all commits.
Create a root branch to work from there or switch back to an existing one.
Switching, checkout and transfers require clean working state.

`extract` projects history onto current members. `detach` also returns a
parent with the removal recorded. `attach` imports projected changes,
reuses matching origins, and records the mount. Imported snapshots use
the destination's surrounding files at attachment time. By default a returning child
on the parent's branch resumes inheritance. Other branch choices stay pinned.
Conflicting histories return an error. Automatic merge is deferred.

## Later phases

Explicit merges and shared links remain future work.
