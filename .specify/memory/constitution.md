# pintaildb Constitution

pintaildb is an embedded analytical SQL database written in pure Zig: an alternative to DuckDB.
DuckDB is its reference, for both results and speed.

## Core Principles

### I. Pure Zig

- The engine MUST depend only on the Zig standard library. It MUST NOT link C or C++ code, and
  MUST NOT contain DuckDB.
- Codecs, parsers and file formats that the standard library lacks MUST be written in Zig here.
- DuckDB and Python MAY be used by tests and benchmarks. They MUST NOT be needed to build or run
  pintaildb.

Rationale: one toolchain builds everything for every target, and the whole hot path can be read
and tuned.

### II. Correct Before Fast (NON-NEGOTIABLE)

- A feature MUST return the same results as the pinned DuckDB version, or the difference MUST be
  listed in committed documentation with its reason.
- What is not supported MUST be refused with an error that names it. It MUST NOT be approximated.
- Integer and decimal arithmetic MUST report overflow. It MUST NOT wrap.
- A query MUST give the same result with any number of threads. Without ORDER BY, only the order
  of the rows may differ.

### III. Measured Performance

- Every performance claim MUST come from a benchmark that another person can rerun from the
  repository, and that checks the results before it reports a time.
- Comparisons MUST use the pinned DuckDB version on the same machine, with the same data, SQL and
  thread count, and MUST record the spread over repeated runs.
- The goal is to be below DuckDB everywhere: in time on every tracked query and thread count, in
  peak memory and in size on disk. A wave MUST win the measurements of what it ships, or name the
  later wave that will. Only the owner may waive one, with a written reason.
- A change MUST NOT lose a measurement that was won before.
- Queries that pintaildb loses MUST stay in the published table.
- A change made for speed MUST show before and after results beyond run-to-run variation.

### IV. Vectors, Morsels, No Hidden Allocation

- Operators MUST work on vectors of values and take their work in morsels, so that every operator
  can run on all threads.
- Expressions MUST NOT allocate per row or per vector.
- Every function that allocates MUST take an allocator, and MUST be free of leaks on every error
  path. Tests MUST inject allocation failures.

### V. Untrusted Input Is the Default

- SQL text, data files and database files MUST NOT cause a crash, unbounded recursion or undefined
  behaviour, whatever they contain.
- Every parser and decoder MUST have a test with damaged input.
- A failed statement MUST leave the data as it was.

## Technical Constraints

- The Zig version is 0.16.0, recorded in `build.zig.zon`. Changing it MUST be a separate change
  without feature work.
- The DuckDB version is pinned in `bench/run.py`.
- From the wave that introduces the database file, a change of its format MUST raise the format
  version, and files of an unknown version MUST be refused.

## Development Workflow

- One wave of the roadmap is one Spec Kit feature: specify, plan, tasks, implement.
- `specs/` is local and not committed, so lasting decisions MUST also be recorded in committed
  documentation.
- A wave is met only when its exit test passes. A wave that changes execution MUST also rerun
  the benchmark and update the README.

## Governance

This constitution takes precedence over other project practices. An amendment is an edit of this
file with a stated reason and a version bump: MAJOR for removing or redefining a principle, MINOR
for adding or expanding one, PATCH for clarifications. Every plan MUST include a constitution
check. A violation MUST be justified in the plan's Complexity Tracking section or removed.

Amendments: 1.1.0 (2026-12-26) added the goal to principle III, because the owner set it.

**Version**: 1.1.0 | **Ratified**: 2026-12-26 | **Last Amended**: 2026-12-26
