# NoG design decisions

This records the design agreed on 21–22 December 2026. “Planned” describes intended behavior. “Open” marks
choices that still need a decision.

## Purpose

A parent project can own code alongside independently usable subprojects.
A developer should be able to navigate, commit and restore the whole hierarchy
as one unit, then take a subtree away, develop it and bring it back.

NoG owns its versioning semantics and storage. Git is an interchange format
and currently hosts NoG's source. GitLab groups handle organization on a host.
Git submodules pin separate histories. Neither alone supplies the shared
commits and subtree operations we want.

## Three structures

| Structure | What it records |
| --- | --- |
| Filesystem tree | Paths, directories and file contents |
| Project tree | Stable project identities, names, parents and file ownership |
| Commit graph | Immutable snapshots and ancestry across projects |

A directory becomes a project explicitly through `initProject` (future
`nog init`). Promotion adopts existing files and nested project mounts.
Directories without a project boundary belong to the nearest owning project.
Automatic promotion of new directories is a planned workspace option, off by default.

Each project has one parent except the root. Names and mounts are metadata.
Renaming or moving a subtree preserves project IDs and existing commits.
Reject cycles, duplicate identities, unsafe relative paths and overlapping
file or mount paths. Record structural changes from a common ancestor when
they change ownership across boundaries.

The current implementation represents the filesystem through project-local
file maps and mount paths. Ordinary empty directories are implicit. An empty
project has an identity. Independent logical placement of files or projects
is an optional future feature. The default hierarchy follows physical containment.

## History and checkout

A commit can touch the parent, several children or any combination in scope.
It has one ID in the shared graph. Its changes can be viewed by subtree.
A project history is the union of its own reachable changes and those of its
current descendants, deduplicated in dependency order. Unrelated changes
need no fixed relative order. Each snapshot retains its own historical membership.

For example, let Parser start inside PwCC. A single commit edits Parser and
CubeSat. Both histories show that commit, and Research shows it once. Move
Parser under Libraries and its prior work follows it into Libraries' history.
A checkout before the move restores Parser under PwCC. Earlier PwCC snapshots
still describe the old relationship.

A frame pairs a snapshot with per-project commit tips. A commit stores the
recorded frame, previous tips, affected project IDs, origin, author, timestamp
and message. Checkout restores the recorded filesystem, project relationships
and tips while retaining the graph and branch heads. Historical checkout
clears branch selections. Create a root branch there to start a new line of
work, or switch to an existing branch to return. Checkout, switching and
transfers currently require a clean workspace.

## Commit scope and branches

- A commit starts at the selected project. Include its own edits and inherited
  descendants. Leave siblings and excluded edits pending. Reject empty commits.
- Branch selection propagates downward. Switching a child selects an override
  without switching its siblings or ancestors. An override survives ancestor
  switches until explicitly removed with `inherit`.
- Switching creates missing branches on demand. Existing branches restore
  recorded state. Branch creation from a historical checkout preserves later work.
- The default `Inherited` scope excludes overridden subtrees. `All` (future
  `--all`) includes them in one coordinated commit, advancing the corresponding
  branches. The parent's saved branch retains its own version of pinned children.
- Overrides are workspace settings. Currently, reattachment resumes inheritance
  when the returned root matches the parent's branch and keeps differing choices
  pinned. An explicit import/export preference for transferring overrides is planned.

Planned branch policies will allow an extensible list of special branches such
as release and dev. A policy may force selections through child overrides and
map children to specific branches, e.g. release selects stable for PwCC and
production for CubeSat. Names, precedence, missing targets, restoration of prior
pins and configuration syntax remain open. No names are reserved today.

## Detach and reattach

- `extract` produces an independent copy. `detach` also records removal in
  the parent. Older parent snapshots remain accessible. `attach` mounts a
  subtree and records the relationship. Dropping an existing NoG folder into
  another project should eventually offer this operation.
- Project IDs survive transfer. Each independent writer supplies a fresh
  workspace identifier. Commit IDs currently pair that identifier with a counter.
- Extraction projects commits onto current subtree members. A cross-project
  commit can become separate commits in separate exports. Preserve the shared
  origin so reattachment can recognize common changes without importing sibling
  files into the extracted repository.
- Imported snapshots use the destination's surrounding files at attachment
  time. Reuse recognized origins and reject conflicting identities or divergent
  edits. Automatic merge, conflict resolution and transferring selected commits
  between branches are future work.
- Optional links to shared files or projects may use copy-on-write. Define
  source updates, copy granularity and ownership before implementing links.

## Implementation and handoff

1. **Phase 1 complete.** Pure Haskell library built with Stack. Operations return
   Either results, leaving prior values available on failure. The caller supplies
   identities and time. GHCi, lifecycle examples and six QuickCheck properties
   exercise the model. Run `stack test` and follow the [demo](README.md#try-it).
2. **Phase 2 complete for the filesystem milestone.** [Storage](src/NoG/Storage.hs)
   encodes and validates NoG-v1 repositories. [Workspace](src/NoG/Workspace.hs)
   persists operations and restores tracked files. The [disk tests](test/Workspace.hs)
   cover reopening, byte equality, project moves, scoped edits, historical tips,
   later history, collisions, lock contention, malformed state and recovery.
3. **Phase 3 planned.** Expose tested operations through a CLI.
4. **Phase 4 planned.** Import and export a single Git monorepo first.
   Emit commits in ancestry order, reconstruct snapshots and preserve authors,
   times, messages and representable parent relationships. Import needs declared
   project boundaries. Test snapshots and ancestry across round trips. Open
   questions include mapping mixed branch selections and retaining NoG metadata
   in a separate manifest. Exact Git IDs and lossless conversion are unproven.
5. **Phase 5 planned.** Offer separate Git repositories with projected histories
   and optional links, configurable policies and optional logical organization.

The next milestone is Phase 3. Start with the [disk example](README.md#disk-workspace)
and expose that workflow through a CLI.

## Filesystem workspaces

The caller chooses a trusted workspace root and supplies identities and time.
Only explicitly tracked files participate. NoG reads them on every operation,
including edits and deletions outside NoG. Untracked files block colliding
writes even if their bytes match. Project directories are created on demand.
Empty directories can remain after moves, checkout or rollback. NoG rejects
file/directory replacements, nested repositories along managed paths, symbolic
links, multiply linked files, special files and executables. Contents use one
character per byte. Permissions and timestamps are unversioned. Replacements
use private temporary files. Ignore rules and automatic IDs remain open.

Each operation takes an exclusive advisory lock on `.nog/lock`. Metadata-only
changes replace `.nog/state` by rename. For tree changes, NoG saves the refreshed
starting state and writes the target to `.nog/pending` before modifying files.
Renaming pending to state commits the operation. On failure or the next open,
NoG restores the previous bytes. If a changed path matches neither version,
recovery stops and retains the journal. Save the external change elsewhere,
restore that path to either known version and reopen to retry recovery.

This protocol assumes cooperating writers on a local POSIX filesystem.
Other applications can observe intermediate changes. Avoid concurrent edits
during updates. There is no power-loss durability guarantee or protection
against races with external path replacements. A killed process may leave
temporary files. Operations span one workspace at a time.

Keep implementation stages in separate tested commits and push them to
`origin/main` as requested.
