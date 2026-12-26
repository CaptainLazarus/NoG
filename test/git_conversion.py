"""Run the focused Git import, export and sync suites."""
from pathlib import Path
from tempfile import TemporaryDirectory

from git_export import run as run_export
from git_import import run as run_import
from git_sync import run as run_sync


with TemporaryDirectory() as tmp:
    base = Path(tmp)
    run_import(base / "import-suite")
    run_export(base / "export-suite")
    run_sync(base / "sync-suite")
    print("Git conversion lifecycle passed")
