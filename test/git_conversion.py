"""Run the focused Git import, export, sync and recovery suites."""
from pathlib import Path
from tempfile import TemporaryDirectory

from git_export import run as run_export
from git_import import run as run_import
from git_sync import run as run_sync
from git_recovery import run as run_recovery


with TemporaryDirectory() as tmp:
    base = Path(tmp)
    run_import(base / "import-suite")
    run_export(base / "export-suite")
    run_sync(base / "sync-suite")
    run_recovery(base / "recovery-suite")
    print("Git conversion lifecycle passed")
