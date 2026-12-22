# NoG performance checks

Run the disposable scaling benchmark after building the executable:

```bash
stack exec -- python3 bench/git_benchmark.py
stack exec -- python3 bench/git_benchmark.py --projects 20 --commits 20
```

It reports wall-clock seconds for recursive import, combined Git export, and
separate project export. The fixture uses local repositories and disables Git
global/system configuration, so it does not touch user repositories.

For phase timings in a normal (non-profiled) build, set `NOG_TIMINGS=1`:

```bash
NOG_TIMINGS=1 nog import git SOURCE --recursive --output DEST
NOG_TIMINGS=1 nog export git DEST --separate --all --output GIT_DEST
```

This reports discovery, Git-history reads, NoG assembly, verification, and
per-repository export durations while leaving the default output unchanged.

For a Haskell cost-centre profile, build the executable with profiling and run
the same operation with RTS profiling enabled:

```bash
stack build --profile --executable-profiling --library-profiling
stack exec -- nog +RTS -p -RTS import git SOURCE --recursive --output DEST
```

If GHC was installed without profiling libraries, Stack cannot produce the
cost-centre profile; use `NOG_TIMINGS=1` instead. When profiling is available,
this writes `nog.prof` in the command's working directory. Use the benchmark
fixture's generated command shape for larger profiles; compare both import and
separate export because they exercise different paths. Profiling is intended
for diagnosis and is not the normal build mode.
