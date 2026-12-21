# NoG

NoG (“Not Git”) is an exploration of version control for projects and nested subprojects. A parent can contain its own code and subprojects, while the hierarchy remains understandable as a whole.

## Questions to explore

- What does a project own, and how does it relate to its children?
- How should individual project histories and a consistent whole-project state interact?
- What should a coordinated change across multiple projects look like?
- How can Git import and export preserve files and history? What metadata needs an explicit mapping?

## First prototype

Define a small project tree and a few example changes. Experiment with importing one Git repository and exporting it again, then verify the resulting file snapshots and commit relationships. Decide the representation and preservation guarantees before claiming lossless conversion.

Language is undecided. Python is a candidate for an exploratory prototype.
