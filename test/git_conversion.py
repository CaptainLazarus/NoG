"""Run the focused Git import and export suites."""
from pathlib import Path
from tempfile import TemporaryDirectory

from git_export import run as run_export
from git_import import run as run_import


with TemporaryDirectory() as tmp:
    base = Path(tmp)
    run_import(base / "import-suite")
    run_export(base / "export-suite")
    print("Git conversion lifecycle passed")
