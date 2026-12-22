"""Exercise Git conversion with throwaway sources and verify read-only behavior."""
import os
from pathlib import Path
import subprocess
from tempfile import TemporaryDirectory

env = dict(os.environ, GIT_CONFIG_GLOBAL=os.devnull, GIT_CONFIG_NOSYSTEM="1",
           GIT_AUTHOR_NAME="Ada", GIT_AUTHOR_EMAIL="ada@example.org",
           GIT_COMMITTER_NAME="Ada", GIT_COMMITTER_EMAIL="ada@example.org")


def call(cwd, *args, ok=True):
    result = subprocess.run(args, cwd=cwd, capture_output=True, text=True, env=env)
    assert (result.returncode == 0) == ok, (args, result.stdout, result.stderr)
    return result.stdout.strip() if ok else result.stderr


def snapshot(folder):
    return {p.relative_to(folder): (p.stat().st_mtime_ns, p.read_bytes() if p.is_file() else None)
            for p in folder.rglob("*")}


def seed(path):
    path.mkdir(parents=True)
    call(path, "git", "init", "-b", "main")
    (path / "test file").write_bytes(bytes(range(256)))
    executable = path / "run.sh"
    executable.write_text("#!/bin/sh\necho ok\n")
    executable.chmod(0o755)
    call(path, "git", "add", ".")
    call(path, "git", "commit", "-m", "initial")
    call(path, "git", "tag", "v1")


with TemporaryDirectory() as tmp:
    base = Path(tmp)
    src = base / "Git"
    seed(src)
    call(src, "git", "switch", "-c", "feature")
    (src / "feature").write_text("hello")
    call(src, "git", "add", ".")
    call(src, "git", "commit", "-m", "feature change")
    call(src, "git", "switch", "main")
    (src / "main").write_text("world")
    call(src, "git", "add", ".")
    call(src, "git", "commit", "-m", "main change")
    call(src, "git", "merge", "--no-ff", "feature", "-m", "merge")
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
            assert call(src, "git", "log", "--format="+fmt, ref, "--") == call(back, "git", "log", "--format="+fmt, ref, "--")
    bundle = next((copy / ".nog/git").glob("*.bundle"))
    call(base, "git", "clone", str(bundle), "restored")
    assert call(base / "restored", "git", "rev-parse", "v1") == call(src, "git", "rev-parse", "v1")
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
    # A checkout filter would modify the source if discovery ran git status.
    filtered = base / "filtered"
    seed(filtered)
    (filtered / ".gitattributes").write_text("* filter=probe\n")
    call(filtered, "git", "config", "filter.probe.clean", "touch ran-filter && cat")
    (filtered / "test file").write_text("changed")
    call(base, "nog", "discover", "filtered")
    assert not (filtered / "ran-filter").exists()
    # An invalid author fails after staging begins. No partial export survives.
    bad = base / "bad"
    call(base, "nog", "init", "bad")
    env["NOG_AUTHOR"] = "bad\nname"
    call(bad, "nog", "commit", "-m", "invalid author")
    call(base, "nog", "export", "git", "bad", "--output", "broken", ok=False)
    assert not (base / "broken").exists()
    assert not list(base.glob(".nog-convert-*"))
    print("Git conversion lifecycle passed")
