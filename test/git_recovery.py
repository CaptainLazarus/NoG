"""Standalone Git export recovery, including historical project membership."""
import json
from pathlib import Path
from tempfile import TemporaryDirectory

from git_support import call, seed_branches, snapshot


def run(base):
    base.mkdir(exist_ok=True)
    assert "--with-recovery" in call(base, "nog", "export", "git", "--help")
    assert "--with-recovery" in call(base, "nog", "sync", "git", "--help")
    call(base, "nog", "init", "lab")
    lab = base / "lab"
    for name in ["A", "A/deep", "retired"]:
        call(lab, "nog", "init", name)
    for name in ["code", "A/file", "A/deep/script", "retired/private"]:
        (lab / name).write_text(name)
    (lab / "A/deep/script").chmod(0o755)
    call(lab, "nog", "add", ".")
    original = call(lab, "nog", "commit", "-m", "all together").split()[-1]
    call(lab, "nog", "-p", "retired", "detach", "../old")
    call(lab, "nog", "-p", "A", "switch", "topic")
    (lab / "A/file").write_text("pinned")
    call(lab, "nog", "-p", "A", "commit", "-m", "topic work")
    call(lab, "nog", "config", "set", "policy", "release", "A", "topic")
    projects = call(lab, "nog", "projects")
    log = call(lab, "nog", "log")
    before = snapshot(lab)
    command = ("export", "git", "lab", "--with-recovery")
    for opts in [[], ["-s", "-a"], ["-s", "-R"], ["-s", "-R", "-D", "0"]]:
        call(base, "nog", *command, *opts, "-n", ok=False)
    call(base, "nog", "-p", "lab/A", *command, "-s", "-R", "-a", "-o", "partial", ok=False)
    assert not (base / "partial").exists()
    call(base, "nog", "export", "git", "lab", "-s", "-R", "-a", "-o", "ordinary")
    assert "recovery" not in json.loads((base / "ordinary/nog-export.json").read_text())
    assert not (base / "ordinary/.git/nog-recovery").exists()
    assert "--base" in call(base, "nog", "sync", "git", "ordinary", "-n", ok=False)
    call(base, "nog", *command, "-s", "-R", "-D", "2", "-n", "-o", "preview")
    assert not (base / "preview").exists()
    call(base, "nog", *command, "-s", "-R", "-a", "-o", "export")
    assert snapshot(lab) == before
    export = base / "export"
    manifest = export / "nog-export.json"
    descriptor = json.loads(manifest.read_text())["recovery"]
    assert descriptor["format"] == "nog-recovery-v1"
    archive = export / descriptor["path"]
    data = archive.read_bytes()
    assert data.startswith(b"NoG-recovery-v1\n")
    assert descriptor["git_blob"] == call(export, "git", "hash-object", "--no-filters", descriptor["path"])
    lab.rename(base / "unavailable")

    def restore(*args, ok=True):
        initial = snapshot(export)
        report = call(base, "nog", "sync", "git", "export", *args, ok=ok)
        assert snapshot(export) == initial
        assert not list(base.glob(".nog-convert-*"))
        return report

    assert "0 new commits" in restore("--dry-run")
    restore("-o", "restored")
    restored = base / "restored"
    assert call(restored, "nog", "projects") == projects
    assert call(restored, "nog", "config", "get", "policy", "release", "A") == "topic"
    assert call(restored, "nog", "log") == log
    assert call(restored, "nog", "status", "-P") == ""
    assert (restored / "A/deep/script").stat().st_mode & 0o111
    assert not (restored / "retired").exists()
    call(restored, "nog", "checkout", original)
    assert (restored / "retired/private").read_text() == "retired/private"
    assert (restored / "A/file").read_text() == "A/file"
    restore("-o", "restored", ok=False)
    restore("-o", "export/inside", ok=False)

    (export / "A/file").write_text("new Git work")
    call(export / "A", "git", "commit", "-am", "post export")
    (export / "code").write_text("pending")
    assert "1 new commits" in restore("-o", "updated")
    updated = base / "updated"
    assert (updated / "A/file").read_text() == "new Git work"
    assert (updated / "code").read_text() == "pending"
    assert call(updated, "nog", "status", "-P") == "M  code"
    assert call(updated, "nog", "log").count("post export") == 1

    raw = manifest.read_bytes()
    changed = json.loads(raw)
    changed["projects"][1]["pinned"] = False
    manifest.write_text(json.dumps(changed))
    assert "manifest" in restore("-n", ok=False)
    manifest.write_bytes(raw)
    archive.write_bytes(data[:-1] + bytes([data[-1] ^ 1]))
    assert "checksum" in restore("-o", "bad", ok=False)
    assert not (base / "bad").exists()
    # An explicit base takes precedence, even if the optional archive is lost.
    restore("--base", "unavailable", "-n")
    moved = base / "missing"
    archive.rename(moved)
    assert "Missing recovery" in restore("-n", ok=False)
    archive.symlink_to(moved)
    assert "Symlink" in restore("-n", ok=False)

    # A prior Git import retains its original bundles, refs and executable history.
    seed_branches(base / "seed")
    call(base, "nog", "import", "git", "seed", "-o", "imported")
    call(base, "nog", "export", "git", "imported", "-s", "-R", "--with-recovery", "-o", "backup")
    call(base, "nog", "sync", "git", "backup", "-o", "rebuilt")
    metadata = base / "imported/.nog/git"
    for file in metadata.iterdir():
        restored_file = base / "rebuilt/.nog/git" / file.name
        if file.name == "modes":
            assert sorted(file.read_text().splitlines()) == sorted(restored_file.read_text().splitlines())
        else:
            assert file.read_bytes() == restored_file.read_bytes()
    call(base, "nog", "export", "git", "rebuilt", "-o", "back")
    assert len(call(base / "back", "git", "show", "-s", "--format=%P").split()) == 2
    assert call(base / "back", "git", "ls-tree", "HEAD", "run.sh").startswith("100755")


if __name__ == "__main__":
    with TemporaryDirectory() as tmp:
        run(Path(tmp))
    print("Git recovery suite passed")
