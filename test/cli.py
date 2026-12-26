"""Run with stack exec -- python3 test/cli.py or with nog on PATH."""
import os
from pathlib import Path
import subprocess
from tempfile import TemporaryDirectory


def nog(*args, cwd=None, ok=True, stderr=False):
    proc = subprocess.run(
        ["nog", *args], cwd=cwd or lab, capture_output=True, text=True,
        env={**os.environ, "NOG_AUTHOR": "NoG Test"},
    )
    assert (proc.returncode == 0) == ok, (args, proc.stdout, proc.stderr)
    return proc.stderr if stderr or not ok else proc.stdout


with TemporaryDirectory() as tmp:
    base = Path(tmp)
    import_help = nog("import", "--help", cwd=base)
    assert "--recursive" in import_help and "--output DIR" in import_help
    assert "160000" in import_help
    export_help = nog("export", "git", "--help", cwd=base)
    assert "--separate" in export_help and "--depth N" in export_help
    for command in ["discover", "init", "add", "status", "projects", "commit",
                    "log", "checkout", "branch", "switch", "inherit", "rename",
                    "move", "extract", "detach", "attach", "config"]:
        assert "Usage: nog " + command in nog(command, "--help", cwd=base)
    lab = base / "Research"
    nog("init", "Research", cwd=base)
    nog("init", "Parser")
    nog("init", "Satellite")
    parser = lab / "Parser"
    src = parser / "source file"
    sim = lab / "Satellite" / "sim"
    root_file = lab / "root file"
    src.write_bytes(bytes(range(256)))
    sim.write_text("initial")
    root_file.write_text("initial")
    (lab / "notes").write_text("private")
    (lab / "link").symlink_to(parser)
    nog("add", "link/source file", ok=False)
    nog("add", "Parser", "missing", ok=False)
    assert "?  Parser/source file" in nog("status", "--details")
    assert nog("status", "-d") == nog("status", "--details")
    assert "N  Parser\n" in nog("status", "--porcelain")
    assert nog("status", "-P") == nog("status", "--porcelain")
    assert nog("add", "root file", "Parser", "Parser/source file", "Satellite/sim") == \
        "Tracked 3 files across 3 projects\n"
    assert nog("add", "Parser") == "No new files to track.\n"
    assert "Parser  [main]  new project, 1 added" in nog("status")
    first = nog("commit", "-m", "initial").split()[-1]
    assert first in nog("log", cwd=parser)
    assert nog("status", "--porcelain") == "?  notes\n"
    assert nog("status", "--porcelain", cwd=parser) == ""
    assert nog("status", cwd=parser) == "Parser  [main]  clean\n"
    nog("status", "--details", "--porcelain", ok=False)
    nog("status", "-d", "--porcelain", ok=False)
    root_file.write_text("root edit")
    src.write_text("edit")
    sim.write_text("pending")
    child_status = nog("status", "--details", cwd=parser)
    assert nog("status", "-d", cwd=parser) == child_status
    assert "M  Parser/source file" in child_status
    assert "root file" not in child_status
    assert nog("status").splitlines() == [
        ".  [main]  1 modified, 1 untracked",
        "Parser  [main]  1 modified",
        "Satellite  [main]  1 modified",
    ]
    manifest = (lab / ".nog" / "manifest").read_bytes()
    assert b"root edit" not in manifest and b"pending" not in manifest
    (lab / ".nog" / "manifest").write_bytes(b"corrupt cache")
    assert "M  root file" in nog("status", "--details")
    commands = [subprocess.Popen(
        ["nog", "status", "--porcelain"], cwd=lab, stdout=subprocess.PIPE,
        stderr=subprocess.PIPE, text=True,
        env={**os.environ, "NOG_AUTHOR": "NoG Test"}) for _ in range(2)]
    results = [proc.communicate() for proc in commands]
    assert all(proc.returncode == 0 for proc in commands)
    assert results[0][0] == results[1][0]
    assert nog("-p", "Parser", "status", "--porcelain") == "M  Parser/source file\n"
    root_status = nog("status", "--details")
    assert "M  root file" in root_status
    assert "M  Parser/source file" in root_status
    nog("commit", "-m", "parser only", cwd=parser)
    assert "parser only" not in nog("-p", "Satellite", "log")
    assert "M  Satellite/sim" in nog("status", "--details")
    nog("checkout", first, ok=False)
    nog("commit", "-m", "both")
    nog("checkout", first)
    assert src.read_bytes() == bytes(range(256))
    nog("branch", "fork")
    nog("switch", "main")
    assert src.read_text() == "edit"
    nog("-p", "Parser", "switch", "dev")
    src.write_text("pinned")
    nog("commit", "-m", "skip pins", ok=False)
    nog("commit", "-a", "-m", "pins")
    nog("inherit", cwd=parser)
    assert src.read_text() == "edit"
    nog("-p", "Parser", "rename", "Compiler")
    nog("-p", "Compiler", "move", "Satellite")
    assert nog("status", "--porcelain") == "R  Parser\tSatellite/Compiler\n?  notes\n"
    nog("commit", "-m", "move")
    child = "Satellite/Compiler"
    nog("-p", child, "extract", "../copy")
    nog("-p", child, "detach", "../copy", ok=False)
    assert (lab / child / src.name).exists()
    nog("-p", child, "detach", "../remote")
    remote = base / "remote"
    assert not (lab / child / src.name).exists()
    (remote / src.name).write_text("remote edit")
    nog("commit", "-m", "remote change", cwd=remote)
    nog("-p", "Satellite", "attach", "../remote")
    assert (lab / child / src.name).read_text() == "remote edit"
    assert "remote change" in nog("log")
    nog("add", "../remote/" + src.name, ok=False)
    nog("add", ".nog/state", ok=False)
    assert (lab / "notes").read_text() == "private"
    empty = base / "empty"
    empty.mkdir()
    nog("init", cwd=empty)
    (empty / "a").write_text("a")
    assert nog("add", "--quiet", ".", cwd=empty) == ""
    assert nog("add", "--quiet", "missing", cwd=empty, ok=False)
    assert nog("status", "--porcelain", cwd=empty) == "N  .\nA  a\n"
    nog("commit", "-m", "hello", cwd=empty)
    (empty / "a").unlink()
    nog("commit", "-m", "removed", cwd=empty)
    nog("checkout", "1", cwd=empty)
    assert (empty / "a").read_text() == "a"
    (empty / "tab\tline\nslash\\").touch()
    assert nog("status", "--porcelain", cwd=empty) == "?  tab\\tline\\nslash\\\\\n"
    (empty / "--quiet").touch()
    assert nog("add", "--", "--quiet", cwd=empty) == "Tracked 1 file across 1 project\n"

    ignored = base / "Ignored"
    nog("init", "Ignored", cwd=base)
    (ignored / ".gitignore").write_text("git-only.tmp\n")
    (ignored / ".nogignore").write_text("*.tmp\n!keep.tmp\nprivate/\n")
    (ignored / "git-only.tmp").write_text("git")
    (ignored / "other.tmp").write_text("tmp")
    (ignored / "keep.tmp").write_text("keep")
    (ignored / "private").mkdir()
    (ignored / "private" / "secret").write_text("secret")
    (ignored / "visible").write_text("visible")
    ignored_status = nog("status", "--porcelain", cwd=ignored)
    assert "git-only.tmp" not in ignored_status
    assert "other.tmp" not in ignored_status
    assert "private/secret" not in ignored_status
    assert "keep.tmp" in ignored_status and "visible" in ignored_status
    nog("add", "other.tmp", cwd=ignored, ok=False)
    assert nog("add", ".", cwd=ignored) == "Tracked 4 files across 1 project\n"
    nog("commit", "-m", "ignore rules", cwd=ignored)
    assert "keep.tmp" not in nog("status", "--porcelain", cwd=ignored)
    (ignored / "keep.tmp").write_text("changed")
    assert "M  keep.tmp" in nog("status", "--porcelain", cwd=ignored)
    print("CLI lifecycle passed")


with TemporaryDirectory() as tmp:
    base = Path(tmp)
    lab = base / "Policies"
    nog("init", "Policies", cwd=base)
    nog("init", "A")
    nog("init", "A/B")
    nog("init", "C")
    code = lab / "A/B/file"
    code.write_text("main")
    nog("add", ".")
    nog("commit", "-m", "initial")
    assert nog("config") == "pins auto\n"
    nog("config", "set", "policy", "publish", ".", "main", ok=False)
    nog("config", "set", "policy", "publish", "A/B", "stable")
    nog("-p", "A/B", "switch", "stable")
    code.write_text("stable")
    nog("-p", "A/B", "commit", "-m", "ready")
    nog("-p", "A/B", "inherit")
    nog("-p", "A/B", "rename", "renamed")
    nog("-p", "A/renamed", "move", "C")
    nog("commit", "-m", "move")
    code = lab / "C/renamed/file"
    assert nog("config", "get", "policy", "publish", "C/renamed") == "stable\n"
    assert "policy publish C/renamed stable\n" in nog("config", "list")
    nog("-p", "C/renamed", "switch", "local")
    code.write_text("private")
    nog("-p", "C/renamed", "commit", "-m", "private")
    nog("config", "set", "policy", "publish", "A", "missing")
    state = lab / ".nog/state"
    before = state.read_bytes(), nog("projects"), nog("log")
    assert "Missing policy target missing for project A on publish" in nog("switch", "publish", ok=False)
    assert before == (state.read_bytes(), nog("projects"), nog("log"))
    assert code.read_text() == "private"
    nog("config", "unset", "policy", "publish", "A")
    nog("branch", "publish")
    assert "C/renamed  [stable (pinned)]" in nog("projects")
    assert code.read_text() == "stable"
    blocked = nog("-p", "C/renamed", "inherit", ok=False)
    assert "C/renamed" in blocked and "stable" in blocked and "publish" in blocked
    assert "C/renamed" in nog("-p", "C/renamed", "branch", "stable", ok=False)
    nog("switch", "main")
    assert "C/renamed  [local (pinned)]" in nog("projects")
    assert code.read_text() == "private"
    nog("-p", "C/renamed", "inherit")
    nog("switch", "publish")
    nog("config", "unset", "policy", "publish")
    nog("switch", "main")
    assert "C/renamed  [main]" in nog("projects")
    assert code.read_text() == "main"

    nog("-p", "C/renamed", "switch", "local")
    nog("config", "set", "pins", "inherit")
    assert nog("config", "get", "pins") == "inherit\n"
    nog("-p", "C", "extract", "../copy")
    assert (base / "copy/renamed/file").read_text() == "main"
    nog("switch", "other", cwd=base / "copy")
    nog("switch", "main", cwd=base / "copy")
    assert (base / "copy/renamed/file").read_text() == "main"
    assert nog("config", cwd=base / "copy") == "pins auto\n"
    assert code.read_text() == "private"
    for opts in [["--pins"], ["--pins", "bogus"], ["--pins", "auto", "--pins", "inherit"]]:
        nog("-p", "C", "detach", "../invalid", *opts, ok=False)
        assert not (base / "invalid").exists()
    nog("-p", "C", "detach", "--pins", "preserve", "../saved")
    assert (base / "saved/renamed/file").read_text() == "private"
    nog("attach", "../saved", "--pins", "preserve")
    assert "C  [main (pinned)]" in nog("projects")
    assert code.read_text() == "private"
    nog("-p", "C", "detach", "../again", "--pins", "auto")
    nog("attach", "--pins", "inherit", "../again")
    assert "C/renamed  [main]" in nog("projects")
    assert code.read_text() == "main"
    nog("config", "unset", "pins")
    assert nog("config") == "pins auto\n"
    for policy in ["zeta", "alpha"]:
        for path in ["C/renamed", "C", "A"]:
            nog("config", "set", "policy", policy, path, "main")
    def check_listing(paths):
        expected = ["pins auto"] + [
            f"policy {policy} {path} main"
            for policy in ["alpha", "zeta"] for path in paths
        ]
        assert nog("config", "list").splitlines() == expected
        assert nog("config").splitlines() == expected

    check_listing(["A", "C", "C/renamed"])
    nog("-p", "A", "rename", "With spaces")
    nog("commit", "-m", "change listing order")
    check_listing(["C", "C/renamed", "With spaces"])
    before = state.read_bytes()
    for opts in [
        ["set", "pins", "wrong"], ["set", "policy", "", "C", "main"],
        ["set", "policy", "alpha", "C", ""], ["set", "policy", "alpha", "C"],
        ["unset", "policy", "unknown"], ["get", "pins", "extra"],
    ]:
        nog("config", *opts, ok=False)
        assert state.read_bytes() == before
    nog("config", "unset", "policy", "alpha", "C/renamed")
    for verb in ["get", "unset"]:
        error = nog("config", verb, "policy", "alpha", "renamed", cwd=lab / "C", ok=False)
        assert "C/renamed" in error and "alpha" in error
    valid = state.read_bytes()
    for broken in [valid[:-1], valid + b"extra"]:
        state.write_bytes(broken)
        assert "Malformed" in nog("config", "list", ok=False)
        assert state.read_bytes() == broken
    state.write_bytes(valid)
    assert nog("status", "-P") == ""
    print("Branch policies and transfer preferences passed")


with TemporaryDirectory() as tmp:
    base = Path(tmp)
    lab = base / "Parent"
    nog("init", "Parent", cwd=base)
    nog("init", "Independent", cwd=base)
    nested = lab / "Independent"
    (base / "Independent").rename(nested)
    (nested / "private").write_text("secret")
    nog("add", "private", cwd=nested)
    nog("commit", "-m", "independent", cwd=nested)
    (nested / "hidden/.git").mkdir(parents=True)
    before = (nested / ".nog/state").read_bytes()
    assert "nog attach" in nog("discover", ".", stderr=True)
    assert nog("discover", ".") == "Git repositories found: 0\n"
    assert "nog attach" in nog("status", stderr=True)
    assert nog("status", "-P", stderr=True) == ""
    assert "Independent" not in nog("status", "-P")
    assert "nog attach" in nog("add", "Independent/private", ok=False)
    (lab / "visible").write_text("public")
    assert "nog attach" in nog("add", ".", stderr=True)
    assert nog("add", "-q", ".", stderr=True) == ""
    nog("commit", "-m", "parent")
    assert "Independent" not in nog("projects")
    assert (nested / ".nog/state").read_bytes() == before
    nested.rename(base / "Independent")
    nog("attach", "../Independent")
    assert (nested / "private").read_text() == "secret"
    assert "Independent  [main]" in nog("projects")
    print("Nested workspace discovery passed")
