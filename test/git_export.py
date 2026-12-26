"""NoG-to-Git conversion scenarios."""
import json
from git_support import ENV, call, seed, seed_branches, snapshot


def check_modes_and_cache(base):
    project = base / "modes/tools"
    seed(project)
    call(project, "git", "branch", "executable")
    (project / "run.sh").chmod(0o644)
    call(project, "git", "commit", "-am", "disable execution")
    call(project, "git", "rm", "run.sh")
    call(project, "git", "commit", "-m", "remove script")
    call(base, "nog", "import", "git", "modes", "-r", "-o", "mode-copy")
    source = base / "mode-copy"
    cache = source / ".nog/manifest"
    assert not cache.exists()
    original = snapshot(source)
    for args in [("-n",), ("-s", "-n"), ("-s", "-o", "projected")]:
        call(base, "nog", "export", "git", "mode-copy", *args)
        assert snapshot(source) == original
    projected = base / "projected/tools"
    for ref in ["main", "executable"]:
        log = ("git", "log", "--format=%T", ref)
        assert call(projected, *log) == call(project, *log)

    cache.write_bytes(b"stale cache")
    original = snapshot(source)
    call(base, "nog", "export", "git", "mode-copy", "-o", "mode-mono")
    assert snapshot(source) == original
    (source / "tools/test file").write_text("dirty")
    dirty = snapshot(source)
    call(base, "nog", "export", "git", "mode-copy", "-s", "-n", ok=False)
    assert snapshot(source) == dirty


def check_manifest_collisions(base):
    source = base / "collision"
    call(base, "nog", "init", "collision")
    call(source, "nog", "init", "child")
    for directory in [source, source / "child"]:
        (directory / "nog-export.json").write_text("tracked data")
        call(source, "nog", "add", str(directory / "nog-export.json"))
    call(source, "nog", "commit", "-m", "track manifest names")
    before = snapshot(source)
    for selector in [[], ["-p", "collision/child"]]:
        for args in [("-n",), ("-o", "conflict")]:
            error = call(base, "nog", *selector, "export", "git", "collision",
                         "-s", "-R", *args, ok=False)
            assert "collision" in error and "nog-export.json" in error
            assert not (base / "conflict").exists()
    # The manifest occupies only the top level of a separate export.
    call(base, "nog", "export", "git", "collision", "-s", "-o", "children")
    assert (base / "children/child/nog-export.json").read_text() == "tracked data"
    call(base, "nog", "export", "git", "collision", "-o", "single")
    assert (base / "single/nog-export.json").read_text() == "tracked data"
    assert snapshot(source) == before


def run(base):
    src = base / "Git"
    seed_branches(src)
    copy = base / "copy"
    call(base, "nog", "import", "git", "Git", "-o", "copy")
    call(copy, "nog", "extract", "../extracted")
    assert "feature change" in call(base / "extracted", "nog", "log")

    preserved = snapshot(copy)
    call(base, "nog", "import", "git", "Git", "--output", "copy", ok=False)
    call(base, "nog", "export", "git", "copy", "-n")
    call(base, "nog", "export", "git", "copy", "-o", "back")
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
    call(base, "nog", "import", "git", "group", "-r", "-o", "combined")
    assert snapshot(outer) == saved
    combined = base / "combined"
    projects = call(combined, "nog", "projects")
    assert "A/child" in projects and "lib/B" in projects
    assert call(combined, "nog", "log").count("initial") == 3
    assert call(combined / "A", "nog", "log").count("initial") == 2
    call(base, "nog", "export", "git", "combined", "--output", "mono")
    assert len(call(base / "mono", "git", "show", "-s", "--format=%P").split()) == 3

    separate = base / "separate"
    preview = call(base, "nog", "export", "git", "combined", "-s", "-n")
    output = call(base, "nog", "export", "git", "combined", "-s", "-o", "separate")
    for report in [preview, output]:
        assert "Omitted descendants beyond depth 1" in report
        assert "  A/child" in report.splitlines() and "  lib/B" not in report.splitlines()
    assert (separate / "A/.git").is_dir()
    assert (separate / "lib/B/.git").is_dir()
    assert not (separate / "A/child/.git").exists()
    assert call(separate / "A", "git", "ls-tree", "-r", "--name-only", "main").splitlines() == ["run.sh", "test file"]
    manifest = json.loads((separate / "nog-export.json").read_text())
    assert manifest["format"] == "nog-separate-git-v1"
    assert {entry["path"] for entry in manifest["projects"]} == {"A", "lib/B"}
    assert all("origin_commit" in entry for entry in manifest["commits"])

    anchored = base / "anchored"
    call(combined / "A", "nog", "export", "git", "..", "-s", "-a",
         "-o", str(anchored))
    assert (anchored / "child/.git").is_dir()
    assert not (anchored / "A/.git").exists()
    anchored_manifest = json.loads((anchored / "nog-export.json").read_text())
    assert anchored_manifest["anchor_project"] != manifest["anchor_project"]
    assert {entry["path"] for entry in anchored_manifest["projects"]} == {"child"}

    before = snapshot(combined)
    selector = ("nog", "-p", "combined/A", "export", "git", "combined")
    assert "-p PATH" in call(base, *selector[:-1], "--help")
    assert "--separate" in call(base, *selector, "-n", ok=False)
    for invalid in ["outside", "combined/lib", "combined/A/test file"]:
        call(base, "nog", "-p", invalid, "export", "git", "combined", "-s", "-R", "-n", ok=False)
    report = call(base, *selector, "--separate", "--root", "--depth", "0", "-o", "selected")
    assert "  child" in report.splitlines()
    selected = base / "selected"
    assert (selected / ".git").is_dir() and not (selected / "child").exists()
    explicit = json.loads((selected / "nog-export.json").read_text())
    assert explicit["anchor_project"] == anchored_manifest["anchor_project"]
    assert [e["path"] for e in explicit["projects"]] == [""]
    report = call(combined / "A", "nog", "-p", "..", "export", "git", "..",
                  "-s", "--all", "-R", "-o", str(base / "complete"))
    assert "Omitted" not in report
    for path in ["", "A", "A/child", "lib/B"]:
        assert (base / "complete" / path / ".git").is_dir()
    assert snapshot(combined) == before

    rooted = base / "rooted"
    call(combined / "A", "nog", "export", "git", "..", "-s", "-R",
         "-D", "1", "-o", str(rooted))
    assert (rooted / ".git").is_dir()
    assert (rooted / "child/.git").is_dir()
    assert call(rooted, "git", "ls-tree", "-r", "--name-only", "main").splitlines() == ["run.sh", "test file"]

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
    assert (combined / ".nog/state").read_bytes().startswith(b"NoG-v3\n")

    bad = base / "bad"
    call(base, "nog", "init", "bad")
    invalid_env = dict(ENV, NOG_AUTHOR="bad\nname")
    call(bad, "nog", "commit", "-m", "invalid author", env=invalid_env)
    call(base, "nog", "export", "git", "bad", "--output", "broken", ok=False)
    assert not (base / "broken").exists()
    assert not list(base.glob(".nog-convert-*"))
    check_modes_and_cache(base)
    check_manifest_collisions(base)


if __name__ == "__main__":
    from pathlib import Path
    from tempfile import TemporaryDirectory

    with TemporaryDirectory() as tmp:
        run(Path(tmp))
    print("Git export suite passed")
