# NoG semantic contract

This document describes the behavior that the model, filesystem workspace, CLI,
and Git conversion must preserve. It is written as a verification target. The
Haskell model is the reference for NoG operations; the filesystem and CLI are
adapters that must produce the same results or a reported error.

## Repository state

A repository state is the tuple

```text
(working snapshot, base frame, commit graph, branch frames,
 branch selections, detached flag, merge-parent map)
```

A snapshot contains a project tree and project-local file contents. A frame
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

`validateRepo`, `validateGraph`, `validateSelections`, `ProjectTree.validate`,
and `FileSystem.validateFiles` are executable checks for these invariants.

## Operation laws

An operation either returns a valid new state or leaves its input state
unchanged and reports an error.

`editFile` changes one project-local file in `working`. It cannot change the
project tree, write outside the project, or create a collision.

`commit(project, scope)`:

- requires a non-detached state and a non-empty selected scope;
- records the selected working files and project relationships;
- advances the selected project and affected ancestor tips;
- leaves excluded edits pending in `working`;
- leaves the immutable graph and earlier frames addressable.

`checkout(commit)` restores that commit's recorded frame, clears branch
selections, marks the state detached, and retains the graph and branch frames.
Checkout, switching, and transfers require `working == tree(base)`.

`switch(project, branch)` restores or creates the selected branch frame. A child
selection pins that child and its inherited descendants without changing sibling
or ancestor selections. `inherit` removes that child override and resumes the
owner's branch.

`renameProject` changes only a project's name. `moveProject` changes only its
parent relationship. Existing project IDs, local file keys, graph nodes, and
historical frames remain unchanged until a later commit records the structure.

`extract` creates an independent workspace with projected history and fresh
workspace identity. `detach` additionally records removal in the parent.
`attach` accepts only compatible histories, reuses recognized origins, rejects
conflicting identities and divergent heads, and records the mount as a normal
structural change.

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

Separate Git export is a Phase 5 operation. Its anchor is the project selected
by the invocation context (an explicit project selector remains a future CLI
extension). The default scope is
the anchor's direct child projects:

```text
--depth N   include descendant project levels up to N; default N is 1
--root      additionally export the anchor project itself
--all       include every descendant project instead of using --depth
```

`--root` and `--all` are independent choices. The anchor's own files are
exported only when `--root` is present. A finite depth must not silently drop
project history; an export that would leave a deeper project unrepresented
must report that the scope is too shallow. Separate exports remain fresh,
copy-based outputs, and project boundaries, branch pins, and shared origins
are recorded in an export manifest because ordinary Git repositories do not
encode them.

Separate export must remain suitable for a later Git-to-NoG update path:

- Every output repository records the stable NoG workspace ID and project ID.
- Every projected Git commit maps to its NoG origin commit and project.
- A NoG commit projected into several repositories keeps one shared origin ID;
  the Git commits may have different hashes because their trees differ.
- Project-local parent mappings and branch names are preserved. Histories are
  never squashed or rebased during projection.
- The manifest records project paths, parent relationships, selected branches,
  projection version, and source ref provenance.
- A finite export scope intentionally omits deeper descendant projects, but it
  never silently omits history belonging to a project that was selected.
- A future import of a manifest-bearing export must recognize existing origins,
  avoid duplicating known commits, and report divergent edits explicitly.

Git submodules are a deliberate discovery boundary. A `160000` gitlink and its
checked-out repository are skipped rather than flattened into ordinary files;
the parent repository may still be imported, with the skipped path reported.
