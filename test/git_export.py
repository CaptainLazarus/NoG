"""NoG-to-Git conversion scenarios."""
from git_support import ENV, call, seed, seed_branches, snapshot


def run(base):
    src = base / "Git"
    seed_branches(src)
    copy = base / "copy"
    call(base, "nog", "import", "git", "Git", "--output", "copy")
    call(copy, "nog", "extract", "../extracted")
    assert "feature change" in call(base / "extracted", "nog", "log")

    preserved = snapshot(copy)
    call(base, "nog", "import", "git", "Git", "--output", "copy", ok=False)
    call(base, "nog", "export", "git", "copy", "--dry-run")
    call(base, "nog", "export", "git", "copy", "--output", "back")
    assert snapshot(copy) == preserved
    back = base / "back"
    assert len(call(back, "git", "show", "-s", "--format=%P").split()) == 2
    assert call(back, "git", "ls-tree", "-r", "--name-only", "main").count("run.sh") == 1
    assert call(back, "git", "ls-tree", "main", "run.sh").startswith("100755")
    for ref in ["main", "feature"]:
        for fmt in ["%T", "%an <%ae> %at %B"]:
            assert call(src, "git", "log", "--format=" + fmt, ref, "--") == \
                   call(back, "git", "log", "--format=" + fmt, ref, "--")

    bundle = next((copy / ".nog/git").glob("*.bundle"))
    call(base, "git", "clone", str(bundle), "restored")
    assert call(base / "restored", "git", "rev-parse", "v1") == \
           call(src, "git", "rev-parse", "v1")

    outer = base / "group"
    seed(outer / "A")
    seed(outer / "A/child")
    seed(outer / "lib/B")
    saved = snapshot(outer)
    call(base, "nog", "import", "git", "group", "--recursive", "--output", "combined")
    assert snapshot(outer) == saved
    combined = base / "combined"
    projects = call(combined, "nog", "projects")
    assert "A/child" in projects and "lib/B" in projects
    assert call(combined, "nog", "log").count("initial") == 3
    assert call(combined / "A", "nog", "log").count("initial") == 2
    call(base, "nog", "export", "git", "combined", "--output", "mono")
    assert len(call(base / "mono", "git", "show", "-s", "--format=%P").split()) == 3

    mixed = base / "mixed-group"
    seed(mixed / "root")
    seed(mixed / "root/child")
    mixed_child = mixed / "root/child"
    call(mixed_child, "git", "switch", "-c", "feature")
    (mixed_child / "feature-only").write_text("feature")
    call(mixed_child, "git", "add", ".")
    call(mixed_child, "git", "commit", "-m", "child feature")
    call(base, "nog", "import", "git", "mixed-group", "--recursive", "--output", "mixed-combined")
    call(base, "nog", "export", "git", "mixed-combined", "--output", "mixed-mono")
    assert "feature-only" in call(base / "mixed-mono", "git", "ls-tree", "-r", "--name-only", "main")

    empty = base / "existing"
    empty.mkdir()
    call(base, "nog", "export", "git", "copy", "--output", "existing", ok=False)
    assert not list(empty.iterdir())
    assert (combined / ".nog/state").read_bytes().startswith(b"NoG-v1\n")

    bad = base / "bad"
    call(base, "nog", "init", "bad")
    invalid_env = dict(ENV, NOG_AUTHOR="bad\nname")
    call(bad, "nog", "commit", "-m", "invalid author", env=invalid_env)
    call(base, "nog", "export", "git", "bad", "--output", "broken", ok=False)
    assert not (base / "broken").exists()
    assert not list(base.glob(".nog-convert-*"))
