# NoG semantic contract

This document describes the behavior that the model, filesystem workspace, CLI,
and Git conversion must preserve. It is written as a verification target. The
Haskell model is the reference for NoG operations; the filesystem and CLI are
adapters that must produce the same results or a reported error.

## Repository state

A repository state is the tuple

```text
(working snapshot, base frame, commit graph, branch frames,
 branch selections, detached flag, merge-parent map, workspace settings)
```

A snapshot contains a project tree and project-local file contents stored as
strict byte strings. NoG-v3 and v4 share one content table per state. A frame
pairs a snapshot with one commit tip per project. A commit stores its recorded
frame, previous project tips, affected projects, author, time, message, and
origin. Branch frames are saved frames identified by `(project, branch)`.

The filesystem rendering of a snapshot is derived, never authoritative:

```text
render(snapshot) = mount(project tree, project-local files)
```

Moving or renaming a project changes the mount map while keeping project IDs
and project-local file keys stable.

## State invariants

Every accepted repository state satisfies these properties:

1. The project tree has exactly one root, no cycles, no duplicate IDs, and no
   project mounted through an unsafe path.
2. Every file has an existing project owner and a valid project-local path.
3. Rendering the snapshot has no path collisions.
4. Every frame tip points to a commit that changed that project.
5. Every commit parent exists, and the graph is acyclic.
6. Every recorded frame is itself valid.
7. Every branch frame refers to a project that exists in that frame.
8. A non-detached repository has a valid root branch selection. A detached
   repository has no selections.
9. A merge-parent entry names an affected project, has a previous tip for that
   project, and points only to valid commits.
10. Repository serialization and deserialization preserve the state and reject
    malformed or invalid data.
11. Workspace settings contain policy definitions, a transfer preference and
    the prior selections of temporarily pinned descendants. Every saved
    selection belongs to a currently pinned non-root project. It records
    either inheritance or a branch with an existing frame. Detached states
    have no saved selections. Older formats decode with empty maps and `auto`.

`validateRepo`, `validateGraph`, `validateSelections`, `ProjectTree.validateTree`,
and `FileSystem.validateFiles` are executable checks for these invariants.

## Operation laws

An operation either returns a valid new state or leaves its input state
unchanged and reports an error.

`editFile` changes one project-local file in `working`. It cannot change the
project tree, write outside the project, or create a collision.

`initProject` (`nog init DIR` inside a workspace) promotes the named directory.
It reassigns existing tracked files and nested project mounts under that path
without changing rendered file paths or tracking new files.

`commit(project, scope)` uses `Inherited` by default. An explicit `All`
(`nog commit --all` or `-a`) includes pinned descendants in the selected
subtree and preserves their branch selections. Committing requires a
non-detached state and at least one change in scope.

A commit records the selected working files and project relationships.
It advances tips for changed projects and updates affected branch heads
up the hierarchy to the nearest branch selection. Excluded edits stay pending
in `working`. Earlier graph nodes and frames remain immutable and addressable.

`checkout(commit)` restores that commit's recorded frame, clears branch
selections, marks the state detached, and retains the graph and branch frames.
Checkout, switching, and transfers require `working == tree(base)`.

`switch(project, branch)` restores or creates the selected branch frame. A child
selection pins that child and its inherited descendants without changing sibling
or ancestor selections. `inherit` removes that child override and resumes the
owner's branch.

A policy is a partial map from a root branch name and a descendant project ID
to a nonempty target branch name. Configuration resolves paths against the
current project tree. Renames and moves keep the mapping. Policy definitions
are independent of commit history and may refer to projects absent on the
current branch. Edits to definitions affect the next root selection.

Root `branch` and `switch` perform the following as one transition.

1. Require every target branch frame to exist before the operation. Ordinary
   branch creation during the switch cannot satisfy a missing target.
2. Restore saved explicit pins or resume inheritance, parents first. Apply
   the ordinary root selection, retaining unrelated pins.
3. Save each mapped project's explicit selection or absence of a pin. Select
   mapped branches parent first, keeping each mapped project's current mount.
   Missing projects or invalid frames reject the transition. Failure leaves
   selections, settings, history and tracked files unchanged.

A direct child `switch`, `branch` or `inherit` cannot replace a temporary
policy pin. A subsequent root selection restores the original choices even
after reopening or deleting the active definition. Historical `checkout`
clears saved choices along with all selections. Definitions persist.

`renameProject` changes only a project's name. `moveProject` changes only its
parent relationship. Existing project IDs, local file keys, graph nodes, and
historical frames remain unchanged until a later commit records the structure.

`extract` creates an independent workspace with projected history and fresh
workspace identity. `detach` additionally records removal in the parent.
`attach` accepts only compatible histories, reuses recognized origins, rejects
conflicting identities and divergent heads, and records the mount as a normal
structural change.

The invoking workspace supplies the transfer mode unless `--pins` overrides
it for one operation. The standalone root keeps its active branch on
extract or detach. Its settings start at the defaults. Detach removes any
saved overrides for removed projects from the parent.

- `auto` preserves descendant pins. On attachment a matching incoming root
  resumes inheritance and a differing one stays pinned.
- `preserve` retains incoming pins and explicitly pins the attached root,
  including a branch equal to the parent's.
- `inherit` selects the standalone root's branch throughout an extracted
  subtree or the destination owner's branch throughout an attached subtree.
  Use ordinary branch selection to restore contents and tips, clear child
  pins and save affected branch frames. Other branches remain available.

Nested NoG workspaces form a discovery boundary. Skip their entire subtrees,
including explicit paths below the boundary. Report a suggestion to use
`nog attach` during human-readable discovery. Porcelain status and quiet
add suppress the suggestion. Discovery never changes project membership.

Filesystem discovery applies `.gitignore` and `.nogignore` rules from the
workspace root through the selected directory. Rules are evaluated in order;
the later matching rule wins, with `.nogignore` after `.gitignore` at the same
directory. Ignore rules affect only untracked discovery: an already-tracked
file remains eligible for modification and deletion detection. The ignore
implementation supports comments, `*`, `?`, `**`, directory-only trailing `/`,
and `!` negation.

## Conversion laws

Git conversion is an interchange operation, not a replacement for the NoG
model.

Import must:

- leave the source repository, refs, index, working files, and metadata
  unchanged;
- preserve local branch names, committed bytes, executable modes, authors,
  times, messages, parent lists, and pending staged/unstaged file changes;
- preserve source provenance through bundles and metadata in `.nog/git`;
- reject unsupported entries explicitly;
- copy current tracked files to a fresh destination before loading history;
  history metadata is written afterward and the final destination is reported
  complete only after verification. Edits made to ordinary destination files
  during loading are preserved; other `nog` commands must wait for completion.

Export must:

- require a clean, selected NoG root branch;
- preserve committed bytes, parent relationships, authors, times, messages, and
  executable modes where Git can represent them;
- resolve imported executable modes by the origin of each project's frame tip,
  project ID and local path, including after projection renumbers commits;
- verify every emitted tree (bytes and modes) and parent list before publication;
- preserve the NoG-to-Git ID map in `.git/nog-commits`;
- use synthetic integration commits when a Git branch must represent mixed
  project tips;
- never overwrite an existing destination or alter the NoG source. Inspection
  for export, including dry runs and failures, reads tracked files directly
  and neither reads nor updates the status cache.

Git IDs are allowed to change because the conversion includes NoG metadata and
may create integration commits. Exact Git object identity is not a contract.

## Verification map

The contract is checked at three levels:

- Pure model: QuickCheck properties and `validateRepo` check state invariants,
  scope, branches, moves, transfers, checkout, and serialization.
- Filesystem workspace: lifecycle, durability, collision, recovery, and lock
  tests check that disk operations implement the model without losing bytes.
- Git conversion: the split import/export suites check source preservation,
  branches, merges, bundles, modes, staged edits, mixed projects, dry runs,
  filter safety, and failed publication cleanup.

Future formal verification should encode the state invariants and operation
laws above first. Conversion projection rules can then be verified as
refinement obligations against the pure model.

## Separate Git export scope

For `nog export git DIR --separate`, the anchor defaults to the project
containing the invocation directory, or the workspace root when invoked
outside `DIR`. An explicit `nog -p PATH export git DIR --separate` overrides
this choice. Resolve `PATH` relative to the invocation directory and require
an exact project mount within the source workspace. Reject `-p` for combined
export.

```text
--depth N   include descendant project levels 1 through N (default 1)
--root      additionally export the anchor project itself
--all       include every descendant project instead of using --depth
```

Depth counts project edges. A multi-directory mount counts as one edge.
`--root` and `--all` are independent. Depth zero selects only the anchor
when `--root` is present. Reject a negative depth or an empty selection.
For a nonempty selection, a finite depth intentionally omits deeper projects.
Both dry runs and exports list every omitted descendant by anchor-relative
path. Each selected project retains its entire project-local history,
including branch names and parent relationships.

Repositories mirror anchor-relative mounts in a fresh destination. Only
`--root` places a repository at the destination itself. Reserve the top-level
`nog-export.json` for the manifest. Before writing, reject any selected mount
or checked-out tracked file that would occupy it or require it as a directory.
Apply the same check to dry runs. The name remains usable below that level.

The v2 manifest records the workspace, root and anchor IDs, projection scope,
project paths and parent IDs, active branches, explicit pins, projection
workspace IDs, source refs and exported Git heads. Each commit entry links
the project, source and projected commit IDs, origin, Git hash and ordered
parent lists. Each repository's `.git/nog-commits` independently maps projected
IDs to Git hashes. A shared NoG commit retains one origin across projections
even when Git hashes differ.

## Reverse Git synchronization

`nog sync git EXPORT [--base WORKSPACE]` requires a clean, selected base and
v2 provenance from that workspace or a predecessor in its sync history.
Validate the selected paths and parent relationships against the base before
reading the corresponding repositories. Reject missing, ambiguous or
inconsistent mappings. A legacy export requires a new separate export.

1. Resolve known origins per project. Verify project-local contents and
   ordered parents before reusing a node. Each new project and Git hash
   pair creates one immutable revision, including for mode-only changes.
   Preserve authors, author times, messages, merge parents and file modes.
2. Compare each incoming local branch with the same NoG project and branch
   using all project-local parents. Accept new heads and fast-forwards.
   Keep a newer compatible local head. Retain NoG branches absent in Git.
   Reject divergence on any branch with project and branch diagnostics.
3. Select Git HEAD for each represented project. Preserve explicit base pins
   and pin differing choices. Projects outside the export retain their
   memberships, selected histories and files.
4. Apply pending tracked additions, edits and deletions to the working
   snapshot only. If newer local content differs from both the checked-out
   Git revision and the pending value at that path, reject the update.
5. Validate the result and assign an independent writer ID. Synchronizing
   unchanged Git inputs against a clean previous result adds no graph nodes.
   Dry runs write nothing. Publication requires a fresh destination outside
   both inputs and a verified copy of the repository state, files and modes.
   Both inputs remain unchanged on success and failure.

## Standalone recovery

`--with-recovery` requires a separate export anchored at the workspace root.
The selected set must include every current project, including the root.
An ordinary export has no recovery descriptor or archive.

The v1 archive at `.git/nog-recovery` contains the complete saved repository,
current executable modes, flat conversion metadata and the original v2
projection manifest. Decoding must reproduce all historical frames, tips,
branch selections, merge parents and identities. Export checks the decoded
archive against its input before publication.

Without an explicit base, sync must verify the descriptor, archive checksum,
state encoding, mode coverage, metadata paths, manifest agreement and complete
project scope before reconciling Git changes. Reject absent, unsupported,
truncated, mismatched or unsafe archives without publishing a destination.
An explicit base bypasses the archive. Both modes follow the same sync laws,
including read-only dry runs and a fresh writer identity for the result.

## Submodule boundary

Git submodules are a deliberate discovery boundary. A `160000` gitlink and its
checked-out repository are skipped rather than flattened into ordinary files;
the parent repository may still be imported, with the skipped path reported.
