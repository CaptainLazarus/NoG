"""Run with stack exec -- python3 test/cli.py or with nog on PATH."""
import os
from pathlib import Path
import subprocess
from tempfile import TemporaryDirectory


def nog(*args, cwd=None, ok=True):
    proc = subprocess.run(
        ["nog", *args], cwd=cwd or lab, capture_output=True, text=True,
        env={**os.environ, "NOG_AUTHOR": "NoG Test"},
    )
    assert (proc.returncode == 0) == ok, (args, proc.stdout, proc.stderr)
    return proc.stdout if ok else proc.stderr


with TemporaryDirectory() as tmp:
    base = Path(tmp)
    import_help = nog("import", "--help", cwd=base)
    assert "--recursive" in import_help and "--output DIR" in import_help
    assert "160000" in import_help
    export_help = nog("export", "git", "--help", cwd=base)
    assert "--separate" in export_help and "--depth N" in export_help
    for command in ["discover", "init", "add", "status", "projects", "commit",
                    "log", "checkout", "branch", "switch", "inherit", "rename",
                    "move", "extract", "detach", "attach"]:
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
    assert "?  Parser/source file" in nog("status")
    nog("add", "root file", "Parser", "Satellite/sim")
    first = nog("commit", "-m", "initial").split()[-1]
    assert first in nog("log", cwd=parser)
    assert "?  notes" in nog("status")
    root_file.write_text("root edit")
    src.write_text("edit")
    sim.write_text("pending")
    child_status = nog("status", cwd=parser)
    assert "M  Parser/source file" in child_status
    assert "root file" not in child_status
    root_status = nog("status")
    assert "M  root file" in root_status
    assert "M  Parser/source file" in root_status
    nog("commit", "-m", "parser only", cwd=parser)
    assert "parser only" not in nog("-p", "Satellite", "log")
    assert "M  Satellite/sim" in nog("status")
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
    nog("commit", "--all", "-m", "pins")
    nog("inherit", cwd=parser)
    assert src.read_text() == "edit"
    nog("-p", "Parser", "rename", "Compiler")
    nog("-p", "Compiler", "move", "Satellite")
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
    nog("add", ".", cwd=empty)
    nog("commit", "-m", "hello", cwd=empty)
    (empty / "a").unlink()
    nog("commit", "-m", "removed", cwd=empty)
    nog("checkout", "1", cwd=empty)
    assert (empty / "a").read_text() == "a"
    print("CLI lifecycle passed")
