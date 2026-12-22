#!/usr/bin/env python3
"""Measure Git import/export scaling for a disposable synthetic workspace.

Examples:
  stack exec -- python3 bench/git_benchmark.py
  stack exec -- python3 bench/git_benchmark.py --projects 20 --commits 20
"""
import argparse
import json
import os
from pathlib import Path
import subprocess
import tempfile
import time


ENV = dict(os.environ, GIT_CONFIG_GLOBAL=os.devnull, GIT_CONFIG_NOSYSTEM="1",
           GIT_AUTHOR_NAME="NoG Benchmark", GIT_AUTHOR_EMAIL="bench@example.org",
           GIT_COMMITTER_NAME="NoG Benchmark", GIT_COMMITTER_EMAIL="bench@example.org")


def run(cwd, *args):
    subprocess.run(args, cwd=cwd, env=ENV, check=True,
                   stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)


def timed(cwd, *args):
    start = time.perf_counter()
    run(cwd, *args)
    return time.perf_counter() - start


def seed(path, commits):
    path.mkdir(parents=True)
    run(path, "git", "init", "-b", "main")
    for index in range(commits):
        (path / "file.txt").write_text(f"project={path.name} commit={index}\n")
        run(path, "git", "add", "file.txt")
        run(path, "git", "commit", "-m", f"commit {index}")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--projects", type=int, default=8)
    parser.add_argument("--commits", type=int, default=20)
    args = parser.parse_args()
    if args.projects < 1 or args.commits < 1:
        parser.error("--projects and --commits must be positive")

    with tempfile.TemporaryDirectory(prefix="nog-benchmark-") as temp:
        root = Path(temp)
        group = root / "group"
        group.mkdir()
        for index in range(args.projects):
            seed(group / f"project-{index:03d}", args.commits)

        import_seconds = timed(root, "nog", "import", "git", "group",
                               "--recursive", "--output", "combined")
        combined_seconds = timed(root, "nog", "export", "git", "combined",
                                 "--output", "combined-git")
        separate_seconds = timed(root, "nog", "export", "git", "combined",
                                 "--separate", "--all", "--output", "separate")

    print(json.dumps({
        "projects": args.projects,
        "commits_per_project": args.commits,
        "total_source_commits": args.projects * args.commits,
        "seconds": {
            "import_recursive": round(import_seconds, 6),
            "export_combined": round(combined_seconds, 6),
            "export_separate": round(separate_seconds, 6),
        },
    }, indent=2))


if __name__ == "__main__":
    main()
