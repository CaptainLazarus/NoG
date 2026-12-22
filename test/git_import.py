"""Git-to-NoG conversion scenarios."""
from git_support import call, seed_branches, snapshot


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
    assert (copy / "test file").read_bytes() == bytes(range(256))
    assert copy.joinpath("run.sh").stat().st_mode & 0o111
    assert not (copy / "untracked").exists()
    assert "feature change" in call(copy, "nog", "log")
    call(copy, "nog", "switch", "feature")
    assert not (copy / "main").exists()
    call(copy, "nog", "switch", "main")
    assert (copy / ".nog/state").read_bytes().startswith(b"NoG-v2\n")

    (src / "test file").unlink()
    (src / "main").write_text("pending")
    dirty = snapshot(src)
    call(base, "nog", "import", "git", "Git", "--output", "pending")
    assert (base / "pending/main").read_text() == "pending"
    assert not (base / "pending/test file").exists()
    assert "D  test file" in call(base / "pending", "nog", "status")
    assert "M  main" in call(base / "pending", "nog", "status")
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

    return src, copy
