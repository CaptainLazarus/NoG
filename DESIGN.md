# NoG design decisions

The semantic contract is recorded in [SEMANTICS.md](SEMANTICS.md). This design
document records implementation choices and open product decisions; the
contract records behavior that verification must preserve.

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

## Conversion policy

Conversions are non-destructive and reversible by default. Discovery and
dry runs are read-only. Imports and exports create independent copies in
fresh destinations. Never rewrite the source, its working files or its
metadata, and never overwrite an existing destination. Keep provenance
with the copy. Imports make the current tracked files visible first, then
load history into the destination metadata; a `.nog-importing` marker remains
if conversion fails. The original remains available even when formats cannot
represent the same information.
Report unsupported input explicitly. Destructive operations require a
separate, deliberate choice.

The default Git import remains copy-based and works on ordinary Linux
filesystems. A future in-place adoption mode must be explicit, for example
`--in-place`, and must define how NoG metadata coexists with the existing Git
worktrees and how recovery restores the pre-conversion state. Filesystem
specific reflink or copy-on-write cloning is deferred; it is not part of the
current conversion modes.

## Three structures

| Structure | What it records |
| --- | --- |
| Filesystem tree | Paths, directories and file contents |
| Project tree | Stable project identities, names, parents and file ownership |
| Commit graph | Immutable snapshots and ancestry across projects |

A directory becomes a project explicitly through `initProject` or the CLI's
`nog init DIR`. Promotion adopts existing tracked files and nested project mounts.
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

## How the three structures work together

The public [NoG module](src/NoG.hs) exports the pure operations. The three
modules below share data definitions and path rules. None imports the other
two or performs disk I/O.

| Module | Rules it owns |
| --- | --- |
| [FileSystem](src/NoG/FileSystem.hs) | Project-local file keys, collisions and rendering paths given a mount map |
| [ProjectTree](src/NoG/ProjectTree.hs) | Parents, descendants, root membership and mount paths |
| [CommitGraph](src/NoG/CommitGraph.hs) | Commit creation, valid history pointers, cycles and ancestry order |

For example, moving Parser from PwCC to Libraries changes its parent.
Its file keys still start with the same project ID. [Snapshot](src/NoG/Snapshot.hs)
combines the new mount paths with those keys to derive the new filesystem
and checks for collisions. The move itself leaves the graph and saved frame
alone. When the user commits, [Repository](src/NoG/Repository.hs) selects the
changes, records the frame and advances the appropriate branch heads.
[Branch](src/NoG/Branch.hs) handles inheritance and pins. [Transfer](src/NoG/Transfer.hs)
uses the same commit operation when recording a detach or attachment.

On disk, [Transaction](src/NoG/Workspace/Transaction.hs) computes the changed
paths once, checks them and applies the same plan. [FileIO](src/NoG/Workspace/FileIO.hs)
checks path components and reads bytes. [Durability](src/NoG/Workspace/Durability.hs)
handles syncing and atomic replacement.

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
- The default `Inherited` scope excludes overridden subtrees. `All`
  (`nog commit --all` or `-a`) includes them in one commit and advances their
  branches. The parent's saved branch retains its own version of pinned children.
- [Configuration](src/NoG/Config.hs) belongs to one workspace. A root
  branch name selects a map from stable descendant IDs to branch names.
  A path is resolved once at configuration time. No names are reserved.
- Each active policy stores the previous explicit branch or absence of a
  pin per mapped ID. Switching first restores those selections, then selects
  the root branch and applies its mappings parent first. This handles direct
  transitions between policies. Mappings take effect when selecting a root
  branch, so editing a definition cannot discard the saved selections.
- Saved selections, settings and branch frames share the workspace journal.
  NoG-v4 appends configuration to the v3 payload. Readers accept v1 through
  v3 with default settings. Writers retain v3 for unconfigured workspaces,
  including byte-compatible recovery archives.

## Detach and reattach

- `extract` produces an independent copy. `detach` also records removal in
  the parent. Older parent snapshots remain accessible. `attach` mounts a
  subtree and records the relationship. Discovery stops at nested NoG
  metadata and suggests explicit attachment. The user moves the independent
  workspace outside the parent first to keep the destination clear.
- The transfer preference comes from the invoking workspace. `--pins` takes
  precedence for a single command. `auto` preserves historical behavior,
  `preserve` retains an explicit root pin on attachment, and `inherit`
  reselects inherited frames and updates the affected ancestor heads. A
  standalone root always needs its own selection. Transfer copies branch
  history and chosen selections without importing another workspace's rules.
- Project IDs survive transfer. Each independent writer supplies a fresh
  workspace identifier. Commit IDs currently pair that identifier with a counter.
- Extraction projects commits onto current subtree members. A cross-project
  commit can become separate commits in separate exports. Preserve the shared
  origin so reattachment can recognize common changes without importing sibling
  files into the extracted repository.
- Imported snapshots use the destination's surrounding files at attachment
  time. Reuse recognized origins and reject conflicting identities or divergent
  edits. For a matching branch, compare tips across the entire subtree.
  Keep a newer local head, advance to a newer imported head, and reject
  divergence even on an inactive branch. Automatic merge, conflict resolution and transferring selected commits
  between branches are future work.
- Optional links to shared files or projects may use copy-on-write. Define
  source updates, copy granularity and ownership before implementing links.

## Implementation and handoff

1. **Phase 1 complete.** Pure Haskell library built with Stack. Operations return
   Either results, leaving prior values available on failure. The caller supplies
   identities and time. GHCi, lifecycle examples and six QuickCheck properties
   exercise the model. Run `stack test` and follow the [demo](README.md#try-it).
2. **Phase 2 complete for the filesystem milestone.** [Storage](src/NoG/Storage.hs)
   encodes and validates repository state. Historical file contents are
   strict bytes and are serialized through one shared content table per state
   file. [Workspace](src/NoG/Workspace.hs)
   persists operations and restores tracked files. The [disk tests](test/Workspace.hs)
   cover reopening, byte equality, project moves, scoped edits, historical tips,
   later history, collisions, lock contention, malformed state and recovery.
3. **Phase 2.5 complete.** The three structures have separate implementations.
   The public API and repository invariants remain compatible. Branch selections
   are checked when loading. Workspace callbacks must return a value derived
   from their refreshed input. A temporary marker detects an earlier repository
   returned wholesale, and is excluded from equality and storage.
   The public model uses string IDs and errors plus strict byte-string file
   contents. The v3 storage codec deduplicates content records before writing.
4. **Phase 3 implemented.** The [CLI](app/Main.hs) discovers the workspace,
   maps paths to project IDs and invokes the tested operations. The CLI
   generates random IDs and uses UTC timestamps. See the [walkthrough](README.md#try-the-cli)
   and [executable test](test/cli.py).
5. **Phase 4 implemented for supported Git worktrees.** [Git plumbing](app/Git.hs)
   reads local history and [the adapter](src/NoG/Git.hs) maps commits to
   project-local histories. NoG-v3 stores the extra merge-parent map together
   with deduplicated file content. Independent
   histories meet at an integration commit. [Conversion publication](src/NoG/Workspace/Conversion.hs)
   syncs the verified staging tree and uses Linux no-replace rename. See
   [Git conversion](README.md#git-conversion-linux) for recovery and limits.
6. **Phase 5 implemented in the first export milestone.** `nog export git`
   supports separate project repositories with projected histories, scoped by
   invocation context using `--depth`, `--root`, and `--all`. Outputs mirror the
   project tree and include a provenance manifest.
7. **Phase 5.1 implemented in 0.1.4.** Export inspection bypasses the status
   cache. The CLI resolves the anchor from `-p PATH` or the current directory.
   [The Git model](src/NoG/Git.hs) computes the selected repositories in
   parent-first order, lists omitted descendants and checks the output paths
   against `nog-export.json` before publication. [Mode lookup](app/Git/Metadata.hs)
   uses the origin of each project tip to recover imported executable modes
   after projection. See [separate export scope](SEMANTICS.md#separate-git-export-scope).
8. **Phase 6 implemented in 0.2.0.** [Git.Manifest](app/Git/Manifest.hs)
   writes and checks a v2 projection manifest. [Git.Sync](app/Git/Sync.hs)
   reads Git worktrees, preserves conversion metadata and verifies a private
   copy before publication. [NoG.GitSync](src/NoG/GitSync.hs) reconciles the
   project histories and branch frames in the model.
9. **Phase 6.1 implemented in 0.2.1.** [NoG.Recovery](src/NoG/Recovery.hs)
   encodes and validates a versioned archive for complete workspace exports.
   [Git.Recovery](app/Git/Recovery.hs) loads either the archive or an explicit
   workspace. Both supply the same inputs for reconciliation and publication.
10. **Phase 7 implemented in 0.3.0.** [Branch selection](src/NoG/Branch.hs)
    applies workspace policies and restores prior pins. [Transfers](src/NoG/Transfer.hs)
    support configurable pin handling. The CLI reports nested workspace
    boundaries during discovery.
11. **0.3.1 maintenance release.** [Storage](src/NoG/Storage.hs) indexes the
    shared content table once during decoding. Diagnostics include project
    paths, configuration listings are path-ordered, and Bash completion reads
    branch names through a read-only metadata query. The focused tests share
    their Git fixture helpers and cover malformed configuration state.

The original commit ID remains the origin across projections of a shared
NoG change. For new Git revisions, the origin combines the stable project
ID and Git object ID. Repeated syncs resolve those origins in the existing
graph. The destination receives an independent writer ID and retains prior
writer IDs in `.nog/git/sync-writers` so the original export remains usable.
New project revisions record the base's surrounding files. Only that
project's Git parents supply its ancestry. No synthetic sync commit is
needed, including for a no-op sync.

The opt-in archive lives in the root Git metadata directory to keep it out
of the worktree and ordinary Git commits. It stores the serialized NoG state,
current file modes, conversion metadata and a copy of the projection manifest
before its recovery descriptor is added. Keeping the original frames retains
historical membership even when a project has been detached. The descriptor
records a Git blob ID calculated without writing to the Git object database.
It detects accidental corruption. Anyone who can replace both the archive
and the manifest can also replace the checksum.

Phase 4 conversion now preserves executable modes, includes staged and
unstaged working-tree edits, exports mixed project tips through synthetic
integration commits, and batches Git blob reads. Large NoG histories still
consume storage proportional to their snapshots.

## Filesystem workspaces

The caller chooses a trusted workspace root and supplies identities and time.
Only explicitly tracked files participate. Status can reuse cached digests for
unchanged files. Other operations read tracked files directly to include
external edits and deletions. Untracked files block colliding
writes even if their bytes match. Project directories are created on demand.
Empty directories can remain after moves, checkout or rollback. NoG rejects
file/directory replacements, nested repositories along managed paths, symbolic
links, multiply linked files and special files. File contents use strict
`ByteString` values. Ordinary NoG workspaces leave permissions and timestamps
unversioned. Git conversion preserves regular-file executable modes. Replacements
use private temporary files. The CLI supplies IDs from the OS random source.

For untracked discovery, `add` and `status` apply `.gitignore` then `.nogignore`
in each directory from the workspace root down. The last matching rule wins.
Matching a rule never hides edits or deletions of a tracked file.

### Durability and recovery

Initialization builds the first state in a private staging directory and
renames it to `.nog`. NoG syncs the workspace directory before reporting
success. Subsequent operations take an exclusive advisory lock on `.nog/lock`.

1. Before saving, NoG calls `fsync` on tracked files and their directories
   to include edits and deletions made by other programs. This costs work
   proportional to the tracked tree even for a scoped commit.
2. To replace any file, NoG flushes and syncs a temporary file in the same
   directory, renames it and syncs its parent. Metadata-only operations
   replace `.nog/state` this way.
3. For tree changes, NoG first persists the refreshed starting state and
   the target in `.nog/pending`. It then applies file changes, syncing the
   affected directory entries after creation, replacement and deletion.
4. Renaming pending to state publishes the new repository. NoG acknowledges
   success only after syncing `.nog`. If this last sync fails, the outcome
   is uncertain. Reopen and inspect the state before retrying.

If pending still exists on open, NoG restores the previous bytes and syncs
the affected directories before removing pending and syncing `.nog`.
Recovery can itself be interrupted and retried. If a changed path matches
neither version, recovery stops and retains the journal. Save the external
change elsewhere, restore that path to either known version and reopen.

This assumes cooperating writers and a local filesystem and storage stack
that honor file and directory `fsync` and atomic rename across crashes.
Avoid concurrent external edits. Other applications can see intermediate
changes. An interrupted process may leave temporary files or staging
directories. Operations span one workspace at a time.

On Linux, [fault tests](test/Durability.hs) terminate a child immediately
before and after each sync and separately inject an I/O error at each call.
They check the reopened repository and managed paths. Process termination
leaves the kernel cache intact, so these tests cannot simulate loss of
power to the storage device.

Keep implementation stages in separate tested commits and push them to
`origin/main` as requested.
