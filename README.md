# NoG (Not Git)

Phase 1 is a pure Haskell model of version control for nested projects.
Phase 2 adds a binary codec and a POSIX filesystem workspace. The Git repository here tracks development of NoG itself.

See [Design decisions and handoff](DESIGN.md) for the model, tradeoffs and remaining work.

## Try it

Run `stack test` for the model and filesystem lifecycle checks and six QuickCheck properties.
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

## Model

- The filesystem is a tree of relative paths. File contents are strings,
  ordinary directories are implicit, and project roots can be empty.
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
the destination's surrounding files at attachment time. A returning child
on the parent's branch resumes inheritance. Other branch choices stay pinned.
Conflicting histories return an error. Automatic merge is deferred.

## Later phases

A CLI and Git import/export
are future work. Start conversion with one Git monorepo and compare snapshots
and commit ancestry. Separate exports, configurable policies and links come later.
