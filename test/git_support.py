"""Shared Git conversion fixtures and subprocess helpers."""
import os
from pathlib import Path
import subprocess
from tempfile import TemporaryDirectory


ENV = dict(os.environ, GIT_CONFIG_GLOBAL=os.devnull, GIT_CONFIG_NOSYSTEM="1",
           GIT_AUTHOR_NAME="Ada", GIT_AUTHOR_EMAIL="ada@example.org",
           GIT_COMMITTER_NAME="Ada", GIT_COMMITTER_EMAIL="ada@example.org")


def call(cwd, *args, ok=True, env=None, timeout=None):
    result = subprocess.run(args, cwd=cwd, capture_output=True, text=True,
                            env=env or ENV, timeout=timeout)
    assert (result.returncode == 0) == ok, (args, result.stdout, result.stderr)
    return result.stdout.strip() if ok else result.stderr


def snapshot(folder):
    return {p.relative_to(folder): (p.stat().st_mtime_ns,
                                    p.read_bytes() if p.is_file() else None)
            for p in folder.rglob("*")}


def sync(base, export, source, *args, ok=True):
    """Both explicit-base sync and standalone recovery leave inputs untouched."""
    inputs = [base / export]
    options = []
    if source is not None:
        inputs.append(base / source)
        options = ["--base", source]
    before = [snapshot(path) for path in inputs]
    report = call(base, "nog", "sync", "git", export, *options, *args, ok=ok)
    assert before == [snapshot(path) for path in inputs]
    assert not list(base.glob(".nog-convert-*"))
    return report


def run_suite(name, run):
    with TemporaryDirectory() as tmp:
        run(Path(tmp))
    print(f"Git {name} suite passed")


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


def seed_branches(path):
    seed(path)
    call(path, "git", "switch", "-c", "feature")
    (path / "feature").write_text("hello")
    call(path, "git", "add", ".")
    call(path, "git", "commit", "-m", "feature change")
    call(path, "git", "switch", "main")
    (path / "main").write_text("world")
    call(path, "git", "add", ".")
    call(path, "git", "commit", "-m", "main change")
    call(path, "git", "merge", "--no-ff", "feature", "-m", "merge")
