"""Reverse synchronization of manifest-bearing Git exports."""
import json
from pathlib import Path
from tempfile import TemporaryDirectory

from git_support import call, seed_branches, snapshot


def sync(base, export, source, *args, ok=True):
    inputs = [base / export, base / source]
    before = [snapshot(path) for path in inputs]
    report = call(base, "nog", "sync", "git", export, "--base", source, *args, ok=ok)
    assert before == [snapshot(path) for path in inputs]
    assert not list(base.glob(".nog-convert-*"))
    return report


def run(base):
    base.mkdir(exist_ok=True)
    assert "--base" in call(base, "nog", "sync", "git", "--help")
    call(base, "nog", "init", "lab")
    lab = base / "lab"
    for mount in ["A", "A/deep", "B"]:
        call(lab, "nog", "init", mount)
    for filename in ["root", "A/file", "A/deep/private", "B/file"]:
        (lab / filename).write_text(filename)
    call(lab, "nog", "add", ".")
    call(lab, "nog", "commit", "-m", "one shared change")
    call(lab, "nog", "-p", "B", "switch", "main")
    call(base, "nog", "export", "git", "lab", "-s", "-a", "-R", "-o", "git")
    export = base / "git"
    path = export / "nog-export.json"
    manifest = json.loads(path.read_text())
    assert manifest["format"] == "nog-separate-git-v2"
    entries = {p["path"]: p for p in manifest["projects"]}
    assert entries["B"]["pinned"] and not entries["A"]["pinned"]
    assert len({tuple(c["origin_commit"]) for c in manifest["commits"]}) == 1
    for p in entries.values():
        head = call(export / p["path"], "git", "rev-parse", "HEAD")
        assert head == p["branch_heads"]["main"]
        assert any(c["git_hash"] == head and c["project_id"] == p["id"]
                   for c in manifest["commits"])
    assert "0 new commits" in sync(base, "git", "lab", "--dry-run", "-o", "preview")
    assert not (base / "preview").exists()
    sync(base, "git", "lab", "-o", "unchanged")
    assert call(base / "unchanged", "nog", "log") == call(lab, "nog", "log")
    assert call(base / "unchanged", "nog", "projects") == call(lab, "nog", "projects")

    a = export / "A"
    call(a, "git", "switch", "-c", "topic")
    (a / "exec").write_bytes(bytes(range(256)))
    (a / "exec").chmod(0o755)
    call(a, "git", "add", "exec")
    call(a, "git", "commit", "-m", "executable")
    call(a, "git", "switch", "main")
    (a / "file").write_text("changed")
    call(a, "git", "commit", "-am", "git edit")
    call(a, "git", "merge", "--no-ff", "topic", "-m", "merge topic")
    (export / "root").write_text("also changed")
    call(export, "git", "commit", "-am", "root edit")
    report = sync(base, "git", "lab", "--output", "updated")
    assert "4 new commits" in report
    updated = base / "updated"
    log = call(updated, "nog", "log")
    for message in ["one shared change", "git edit", "executable", "merge topic", "root edit"]:
        assert log.count(message) == 1
    assert (updated / "root").read_text() == "also changed"
    assert (updated / "A/file").read_text() == "changed"
    assert (updated / "A/exec").stat().st_mode & 0o111
    assert call(updated, "nog", "status", "-P") == ""
    call(base, "nog", "export", "git", "updated", "-s", "-a", "-R", "-o", "again")
    again = base / "again/A"
    assert len(call(again, "git", "show", "-s", "--format=%P").split()) == 2
    for b in ["main", "topic"]:
        fmt = ["git", "log", "--format=%T %an <%ae> %at %B", b]
        assert call(again, *fmt) == call(a, *fmt)
    assert "0 new commits" in sync(base, "git", "updated", "-o", "repeat")
    assert "0 new commits" in sync(base, "again", "updated", "-n")
    assert call(base / "repeat", "nog", "log") == log
    call(a, "git", "switch", "topic")
    sync(base, "git", "updated", "-o", "pinned")
    pinned = base / "pinned"
    assert "A  [topic (pinned)]" in call(pinned, "nog", "projects")
    assert (pinned / "A/file").read_text() == "A/file"
    assert (pinned / "A/deep/private").read_text() == "A/deep/private"
    call(pinned, "nog", "-p", "A", "inherit")
    assert (pinned / "A/file").read_text() == "changed"
    call(a, "git", "switch", "main")
    (a / "exec").chmod(0o644)
    call(a, "git", "commit", "-am", "change mode only")
    assert "1 new commits" in sync(base, "git", "repeat", "-o", "next")
    assert not (base / "next/A/exec").stat().st_mode & 0o111
    call(base, "nog", "export", "git", "next", "-s", "-o", "modes")
    assert call(base / "modes/A", "git", "ls-tree", "HEAD^", "exec").startswith("100755")

    (a / "new").write_text("pending")
    (a / "new").chmod(0o755)
    call(a, "git", "add", "new")
    (a / "file").unlink()
    (export / "B/file").write_text("pending sibling")
    (export / "B/ignored").write_text("untracked")
    sync(base, "git", "next", "-o", "dirty")
    dirty = base / "dirty"
    assert call(dirty, "nog", "status", "-P") == "D  A/file\nA  A/new\nM  B/file"
    assert (dirty / "A/new").stat().st_mode & 0o111
    assert not (dirty / "B/ignored").exists()
    sync(base, "git", "dirty", "-o", "bad", ok=False)
    assert not (base / "bad").exists()

    call(lab, "nog", "init", "local-only")
    (lab / "local-only/private").write_text("local")
    call(lab, "nog", "add", "local-only")
    call(lab, "nog", "commit", "-m", "add local project")
    sync(base, "git", "lab", "-o", "expanded")
    assert (base / "expanded/local-only/private").read_text() == "local"

    # A finite projection leaves the root, sibling, and deeper child intact.
    call(base, "nog", "-p", "lab/A", "export", "git", "lab", "-s", "-R", "-D", "0", "-o", "partial")
    partial = base / "partial"
    (lab / "A/file").write_text("local ahead")
    call(lab, "nog", "commit", "-m", "newer local change")
    sync(base, "partial", "lab", "-o", "ahead")
    for filename in ["root", "B/file", "A/deep/private", "A/file"]:
        assert (base / "ahead" / filename).read_bytes() == (lab / filename).read_bytes()
    (partial / "file").write_text("conflict")
    assert "Conflicting pending" in sync(base, "partial", "lab", "-n", ok=False)
    call(partial, "git", "commit", "-am", "competing change")
    error = sync(base, "partial", "lab", "-o", "bad", ok=False)
    assert "Divergent" in error and "main" in error and entries["A"]["id"] in error
    assert not (base / "bad").exists()

    for out in ["lab/inside", "git/inside", "unchanged"]:
        sync(base, "git", "lab", "-o", out, ok=False)
    original = path.read_bytes()
    changed = json.loads(original)
    changed["commits"][0]["origin_commit"][1] += 1
    path.write_text(json.dumps(changed))
    assert "origin" in sync(base, "git", "lab", "-n", ok=False)
    for field, value in [("workspace_id", "unknown"), ("format", "nog-separate-git-v1")]:
        path.write_text(json.dumps(dict(manifest, **{field: value})))
        error = sync(base, "git", "lab", "-n", ok=False)
        if field == "format":
            assert "re-export" in error.lower()
    entries["A"]["path"] = "../lab"
    path.write_text(json.dumps(manifest))
    assert "paths" in sync(base, "git", "lab", "-n", ok=False)
    path.write_bytes(original)
    mappings = a / ".git/nog-commits"
    mappings.rename(mappings.with_suffix(".missing"))
    assert "re-export" in sync(base, "git", "lab", "-n", ok=False).lower()
    mappings.with_suffix(".missing").rename(mappings)
    call(lab, "nog", "checkout", "1")
    sync(base, "git", "lab", "-n", ok=False)

    # Preserve earlier import metadata and check inactive branches, too.
    seed_branches(base / "seed")
    call(base, "nog", "import", "git", "seed", "-o", "imported")
    call(base, "nog", "export", "git", "imported", "-s", "-R", "-o", "branches")
    sync(base, "branches", "imported", "-o", "with-bundle")
    assert next((base / "with-bundle/.nog/git").glob("*.bundle")).read_bytes() == next(
        (base / "imported/.nog/git").glob("*.bundle")).read_bytes()
    for directory, tool in [("branches", "git"), ("imported", "nog")]:
        work = base / directory
        call(work, tool, "switch", "feature")
        (work / "feature").write_text(directory)
        call(work, tool, "commit", "-a", "-m", directory)
        call(work, tool, "switch", "main")
    error = sync(base, "branches", "imported", "-n", ok=False)
    assert "Divergent" in error and "feature" in error


if __name__ == "__main__":
    with TemporaryDirectory() as tmp:
        run(Path(tmp))
    print("Git sync suite passed")
