# NoG design decisions

This records the design agreed on 21–22 December 2026. The implementation
baseline is `b82daa3`. “Planned” describes intended behavior. “Open” marks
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
2. **Phase 2 started.** [Storage](src/NoG/Storage.hs) encodes the entire Repo
   with a NoG-v1 header and validates decoded state. Disk content currently
   requires one byte per character. The codec rejects .git and .nog path
   components. A codec round trip passes after reattachment. There is no
   workspace reader, writer or file checkout yet.
3. **Phase 3 planned.** Expose tested operations through a CLI.
4. **Phase 4 planned.** Import and export a single Git monorepo first.
   Emit commits in ancestry order, reconstruct snapshots and preserve authors,
   times, messages and representable parent relationships. Import needs declared
   project boundaries. Test snapshots and ancestry across round trips. Open
   questions include mapping mixed branch selections and retaining NoG metadata
   in a separate manifest. Exact Git IDs and lossless conversion are unproven.
5. **Phase 5 planned.** Offer separate Git repositories with projected histories
   and optional links, configurable policies and optional logical organization.

The next milestone is a real filesystem round trip in a temporary directory.
Initialize, record parent and child files, close and reopen, edit one child,
commit it while a sibling has pending edits, then restore an earlier clean
snapshot. Check byte equality, topology, tips and retained later history.
Test failed writes, malformed state and protection of uncommitted or unrelated
files. Disk layout, atomic recovery, locking, symlinks, executable bits, ignored
files and automatic identity generation still need design choices.

Keep implementation stages in separate tested commits and push them to
`origin/main` as requested.
