"""Git-to-NoG conversion scenarios."""
import os
import resource
import subprocess
from git_support import call, seed, seed_branches, snapshot


def run(base):
    src = base / "Git"
    seed_branches(src)
    (src / "untracked").write_text("private")
    original = snapshot(src)

    assert "4 commits" in call(base, "nog", "discover", ".")
    call(base, "nog", "import", "git", "Git", "--dry-run", "--output", "preview")
    assert not (base / "preview").exists()
    call(base, "nog", "import", "git", "Git", "--output", "Git/inside", ok=False)
    call(base, "nog", "import", "git", "Git", "--output", "copy")
    assert snapshot(src) == original

    copy = base / "copy"
    assert not (copy / ".nog-importing").exists()
    assert (copy / "test file").read_bytes() == bytes(range(256))
    assert copy.joinpath("run.sh").stat().st_mode & 0o111
    assert not (copy / "untracked").exists()
    assert "feature change" in call(copy, "nog", "log")
    call(copy, "nog", "switch", "feature")
    assert not (copy / "main").exists()
    call(copy, "nog", "switch", "main")
    assert (copy / ".nog/state").read_bytes().startswith(b"NoG-v3\n")

    feedback = call(base, "nog", "import", "git", "Git", "--output", "feedback-copy")
    assert "Copied tracked files to" in feedback
    assert "Reading history [" in feedback and "100%" in feedback
    assert "Finalizing workspace metadata" in feedback
    assert not (base / "feedback-copy/.nog-importing").exists()

    (src / "test file").unlink()
    (src / "main").write_text("pending")
    dirty = snapshot(src)
    call(base, "nog", "import", "git", "Git", "--output", "pending")
    assert (base / "pending/main").read_text() == "pending"
    assert not (base / "pending/test file").exists()
    assert "1 modified, 1 deleted" in call(base / "pending", "nog", "status")
    assert call(base / "pending", "nog", "status", "--porcelain") == "M  main\nD  test file"
    assert snapshot(src) == dirty

    call(src, "git", "add", "main")
    dirty = snapshot(src)
    call(base, "nog", "import", "git", "Git", "--output", "staged")
    assert (base / "staged/main").read_text() == "pending"
    assert snapshot(src) == dirty

    filtered = base / "filtered"
    seed_branches(filtered)
    (filtered / ".gitattributes").write_text("* filter=probe\n")
    call(filtered, "git", "config", "filter.probe.clean", "touch ran-filter && cat")
    (filtered / "test file").write_text("changed")
    call(base, "nog", "discover", "filtered")
    assert not (filtered / "ran-filter").exists()

    submodule_parent = base / "submodule-parent"
    submodule_source = base / "submodule-source"
    seed(submodule_parent)
    seed(submodule_source)
    call(submodule_parent, "git", "-c", "protocol.file.allow=always", "submodule",
         "add", str(submodule_source), "vendor/source")
    call(submodule_parent, "git", "commit", "-am", "add submodule")
    discovered = call(base, "nog", "discover", "submodule-parent")
    assert "Skipping Git submodule" in discovered
    assert "Git repositories found: 1" in discovered
    call(base, "nog", "import", "git", "submodule-parent", "--recursive", "--output", "submodule-copy")
    assert not (base / "submodule-copy/vendor/source").exists()

    # Requests must exceed pipe capacity, and replies must fill Git's output
    # pipe. The previous write-all-then-read protocol deadlocked on this tree.
    many = base / "many-blobs"
    many.mkdir()
    call(many, "git", "init", "-b", "main")
    expected = {f"f{i:05d}": str(i).encode() + b"x" * 128 for i in range(6000)}
    expected["large-blob"] = bytes(range(256)) * 1024
    expected["empty-blob"] = b""
    for name, contents in expected.items():
        (many / name).write_bytes(contents)
    call(many, "git", "add", ".")
    call(many, "git", "commit", "-m", "many distinct blobs")
    call(base, "nog", "import", "git", "many-blobs", "--dry-run", timeout=45)
    call(base, "nog", "import", "git", "many-blobs", "--output", "many-copy", timeout=45)
    copied = base / "many-copy"
    assert {p.name for p in copied.iterdir() if p.name != ".nog"} == set(expected)
    for name, contents in expected.items():
        assert (copied / name).read_bytes() == contents, name

    # Keep a realistic history-memory guard. Each commit has a distinct 1 MiB
    # blob, which catches accidental boxed-string or whole-history duplication.
    history = base / "large-history"
    history.mkdir()
    call(history, "git", "init", "-b", "main")
    for i in range(80):
        (history / "payload").write_bytes(bytes([i]) * (1024 * 1024))
        (history / "counter").write_text(str(i))
        call(history, "git", "add", ".")
        call(history, "git", "commit", "-m", f"revision {i}")
    def memory_limit():
        limit = 900 * 1024 * 1024
        resource.setrlimit(resource.RLIMIT_AS, (limit, limit))
    timed = subprocess.run(
        ["nog", "import", "git", "large-history", "--output", "large-history-copy"],
        cwd=base, capture_output=True, text=True, preexec_fn=memory_limit,
        env={**os.environ, "NOG_AUTHOR": "NoG Test"}, timeout=120)
    assert timed.returncode == 0, (timed.stdout, timed.stderr)
    assert (base / "large-history-copy/.nog/state").stat().st_size < 140 * 1024 * 1024

    return src, copy


if __name__ == "__main__":
    from pathlib import Path
    from tempfile import TemporaryDirectory

    with TemporaryDirectory() as tmp:
        run(Path(tmp))
    print("Git import suite passed")
