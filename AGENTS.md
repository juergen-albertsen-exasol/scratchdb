# scratchdb — working agreement

scratchdb is a relational, SQL, in-memory, columnar analytics database written
in Zig, from scratch: our own parser, planner, vectorized executor and Parquet
reader, in one small, statically linked binary for every platform.

This branch rewrites the Rust version (on `main`, built on Apache DataFusion).
The Rust version's behavior is the target: its specs are in
`openspec/reference/`, and its SQL logic tests in `tests/slt/` run against the
Zig engine.

This file is for humans and coding agents alike. Read it before starting work.

## Starting a session

Everything needed to continue lives in the repository; nothing should depend on
an earlier conversation. In a fresh session:

1. Read this file, then [`ROADMAP.md`](ROADMAP.md): step status, the next step,
   decisions already made for planned steps, and open questions.
2. `openspec list` shows changes in flight. If one exists, `openspec status
   --change <name>` and read its `proposal.md`, `design.md`, delta specs and
   `tasks.md`; continue with the first unchecked task (`/opsx:apply <name>`).
3. `git status` and `git log --oneline -10` show uncommitted work and recent history.
4. Current behavior of the Zig engine is in `openspec/specs/`; the behavior it
   is heading for is in `openspec/reference/`. The reasons behind both are in
   the `design.md` files under `openspec/changes/archive/`. Archives are
   history: never edit them, and trust `ROADMAP.md` over plans written in
   them. Archives up to `2026-11-30-*` describe the Rust/DataFusion
   implementation; their behavior decisions still hold, their implementation
   decisions do not.

Before a session ends, everything it decided or learned goes into the
repository, so that a new session can continue from the repository alone:
decisions for planned steps into `ROADMAP.md`; decisions for a change, and
anything implementation revealed (spec corrections, pitfalls), into its
`design.md` and delta specs; progress into `tasks.md` (ticked boxes, and a
note under the first open task when work stopped on a blocker or a question);
new conventions, tools and prerequisites into this file (see "Keeping docs
current"). Nothing lives only in chat.

## Architecture in one page

Product goals: easy to use for agents and humans, rich SQL, a single small
binary that runs anywhere, everything operable through SQL, and a path to
compute/storage separation and horizontal scaling.

```
 CLI    ─┐                                                      ┌─► shared catalog: schemas, tables, views
 MCP    ─┤                                                      │
 PG     ─┼─► Session ─► parse ─► bind ─► optimize ─► execute ───┤
 Flight ─┘   (opened from one Database per process)             └─► Parquet files
```

1. **Engine: our own.** Tokenizer and recursive-descent parser, binder (names,
   types, coercion), logical plan and optimizer, and a vectorized executor over
   columnar batches. No SQL engine library.
2. **Column format:** Arrow's memory layout (validity bitmaps, offsets,
   dictionaries), implemented by us, so Flight SQL and ADBC clients receive
   batches without conversion.
3. **Interfaces:** CLI, MCP, Postgres wire, Arrow Flight SQL, all thin
   transports over one session layer. Flight SQL (through ADBC) is the main
   programmatic interface; Postgres wire is for reach (psql, drivers) with
   Postgres emulation kept to what a named client needs.
4. **Storage:** table data lives in Parquet files under a table format (local
   disk, later S3), and memory is a cache of Parquet bytes, so tables can be
   larger than memory. Until then, tables are held entirely in memory.
5. **Writes:** full DML through a table format we implement (Iceberg or Delta
   Lake; see `ROADMAP.md`).
6. **Scale-out later:** object storage as shared storage, then distributed
   plans. Don't assume one process owns the data.
7. **Everything through SQL.** Every capability (data, settings, introspection,
   users, monitoring, cluster) is reachable via SQL statements, functions or
   system tables. Interfaces add presentation only. The sole exception is
   process bootstrap (start, data dir, ports), and those values are readable via SQL.
8. **Small and portable.** Zig's standard library first; small, vetted C
   libraries where writing our own makes no sense (see "Dependencies"). Every
   release target in `just dist` must keep building.

Roadmap and open questions: [`ROADMAP.md`](ROADMAP.md), the only authoritative
plan.

## How we work: spec-driven with OpenSpec

All behavior is specified before it is built. We use
[OpenSpec](https://github.com/Fission-AI/OpenSpec) (`openspec` CLI, schema
`spec-driven`).

```
openspec/
├── config.yaml        # project context + per-artifact rules (read it)
├── reference/         # the Rust version's specs: the target, read-only
│   └── <capability>/spec.md
├── specs/             # source of truth: what the Zig engine does TODAY
│   └── <capability>/spec.md
└── changes/           # proposed changes, one folder each
    ├── <change-name>/
    │   ├── proposal.md   # why + what, scope, non-goals
    │   ├── specs/        # delta specs (ADDED/MODIFIED/REMOVED requirements)
    │   ├── design.md     # how: data layout, algorithms, trade-offs
    │   └── tasks.md      # checklist, tests first
    └── archive/       # completed changes
```

**Reference specs.** A change that implements behavior from
`openspec/reference/` copies those requirements into its delta specs as
`ADDED` (adapted where the Zig engine deliberately differs, with the reason in
`design.md`). Archiving then grows `openspec/specs/`. Never edit
`openspec/reference/`; when every requirement of a reference capability is in
`openspec/specs/`, delete that reference capability in the archiving commit.

### The loop

1. **Explore** (optional) — `/opsx:explore` to think through an idea without writing code.
   Record decisions that no change holds yet in the "Decided, not yet in a
   change" table of `ROADMAP.md`; split large steps into sub-steps there.
2. **Propose** — `/opsx:propose "<idea>"` creates `openspec/changes/<name>/` with
   proposal, delta specs, design and tasks. Review and edit these by hand until
   they are right; this is the cheapest place to fix mistakes.
3. **Validate** — `openspec validate <name> --strict`.
4. **Apply** — `/opsx:apply <name>` works through `tasks.md`, ticking boxes as it goes.
   Tests first, then implementation.
5. **Verify** — `just check` must pass (see below). If implementation forced a
   design change, record it in the change's `design.md` before archiving.
6. **Archive** — `/opsx:archive <name>` merges the delta specs into
   `openspec/specs/` and moves the change to `changes/archive/`.
7. **Roadmap** — update `ROADMAP.md` when proposing (status, link) and when
   archiving (done, archive link); resolve or move open questions there.

### Finishing a change

1. `openspec archive <name> --yes`.
2. Replace every `Purpose: TBD - created by archiving ...` placeholder in
   `openspec/specs/` with a real purpose. Archiving also drops delta-spec text
   that sits outside requirements; restore anything needed into the Purpose.
3. `ROADMAP.md`: mark the step done with the archive link, mark the next step
   `next`, remove captured decisions from the "Decided" table.
4. Go through "Keeping docs current" below and update what the change affected.
5. `just check`.
6. One Conventional Commit for the change (`feat!:` plus a `BREAKING CHANGE:`
   footer when observable behavior changed incompatibly), then push.

Without Claude Code, the same steps are available from the CLI:
`openspec new change <name>`, `openspec status --change <name>`,
`openspec instructions <artifact> --change <name>`, `openspec archive <name>`.

### Keeping docs current

Docs fall behind when nobody is prompted to update them. Before finishing a
change, check each row that applies:

| When a change… | Update |
|---|---|
| adds, moves or removes a source directory or module | "Repository layout" below and the module's top-level `//!` doc comment |
| adds or renames a capability | capability names under "Rules" and the naming rule in `openspec/config.yaml` |
| changes how statements flow, or hits a pitfall (Zig, a client, a format) | "Engine notes" or "Client protocol notes" |
| adds a `just` recipe, tool or prerequisite | `justfile`, "Building and testing", prerequisites |
| adds a dependency to `build.zig.zon`, or upgrades Zig | "Dependencies" |
| implements a feature an `onlyif` label stands for | the runner's supported labels, and remove the label's entry under "Building and testing" when it is no longer pending |
| makes, defers or raises a decision | `ROADMAP.md` ("Decided" table, open questions) |
| changes user-facing usage | `README.md` |
| establishes a new convention | this file |

`scripts/check-docs.sh` (part of `just check`) fails when the mechanical parts
drift: capabilities missing from either capability list, source directories
missing from the layout, `just` recipes missing from the build section,
dependencies missing from "Dependencies".

### Rules

- **No behavior without a spec.** If code would change what a user can observe
  (SQL accepted, results, errors, types, performance contracts), there must be a
  change in `openspec/changes/` covering it. Pure refactors and test-only work
  don't need one.
- **One change = one capability slice, end to end.** Prefer
  "`SELECT` with `WHERE` over integer columns" over "the whole parser".
- **Specs describe behavior, not implementation.** Scenarios use concrete SQL and
  concrete expected results. Implementation detail belongs in `design.md`.
- **Every scenario becomes a test.** `tasks.md` names the test(s) for each
  scenario. No placeholder or vacuous tests: a test that cannot fail is a bug.
- **If implementation reveals the spec is wrong, fix the spec first**, then the code.
- **Every feature states its SQL surface** (statements, functions, settings,
  system tables) in its specs, and is specified as SQL in, results out.
- **Capability names** are user-facing areas: `query-execution`,
  `parquet-reader`, `sql-admin`, `sql-types`, `cli-shell`, `catalog`, `table-storage`,
  `data-export`, `memory-management`, `mcp-server`, `server`, `pg-wire`, `pg-catalog`,
  `flight-sql`, …
- Useful commands: `openspec list`, `openspec list --specs`, `openspec show <item>`,
  `openspec view`, `openspec validate --all --strict`.

## Repository layout

```
build.zig             # build graph: library module, binary, test step
build.zig.zon         # package manifest: Zig version, dependencies
src/root.zig          # scratchdb library: engine and session layer
src/main.zig          # the single scratchdb binary: argument parsing, hands off to the library
tests/slt/            # SQL logic tests (*.slt) — the main behavioral test suite
tests/compat/         # client compatibility programs (psycopg, pgjdbc, ADBC, Flight SQL JDBC), run by just compat
testdata/             # small, checked-in fixtures (see testdata/README.md)
scripts/check.sh      # the full verification gate (just check)
scripts/check-docs.sh # mechanical doc-drift checks, part of the gate
scripts/compat.sh     # client compatibility tests over Postgres wire and Flight SQL (just compat)
openspec/             # specs, reference specs and changes (see above)
```

Directories under `src/` are introduced by an OpenSpec change whose
`design.md` explains the boundary, and listed here. Don't split speculatively.

## Building and testing

Prerequisites: Zig 0.17.1 exactly (`brew install zig`; `minimum_zig_version`
in `build.zig.zon`), [`just`](https://github.com/casey/just) (`brew install
just`), `openspec` CLI (`npm install -g @fission-ai/openspec`). For `just
compat` only: `psql` (`brew install libpq`), [`uv`](https://docs.astral.sh/uv/)
(`brew install uv`) and a JDK (`brew install openjdk`), plus network access to
fetch psycopg, ADBC, pyarrow and the pgjdbc and Flight SQL JDBC jars. `just
compat` needs `scratchdb serve`, which the Zig engine does not have yet.

Tasks live in the `justfile`; `just` lists them.

```sh
just build                  # debug build (zig-out/bin/scratchdb)
just test                   # all tests
just run -c "SELECT 1"      # run the binary
just fmt                    # format
just check                  # full gate (docs, fmt, tests, cross-compile, openspec); run before calling work done
just clean                  # remove zig-out/ and .zig-cache/
just release                # release build: optimized for size, stripped
just dist                   # release builds for every target into zig-out/dist/<target>/, with sizes
just install                # install the release build to ~/.local/bin
just compat                 # psql, psycopg, pgjdbc, ADBC and Flight SQL JDBC against scratchdb serve (not in check)
zig build test --summary all     # every test with its result
```

Release targets (`just dist` and the gate): `x86_64-linux-musl`,
`aarch64-linux-musl`, `x86_64-macos`, `aarch64-macos`, `x86_64-windows`.
Linux builds are static.

### Test layers

| Layer | Where | Use for |
|---|---|---|
| Unit tests | `test` blocks next to the code | Internal functions: tokenizer, type coercion, encoders, kernels |
| SQL logic tests | `tests/slt/<capability>/*.slt` | **Anything SQL-visible.** Default choice for spec scenarios |
| Fuzz tests | `std.testing.fuzz` next to the code | Parsers and decoders that read untrusted input (SQL, Parquet, wire messages) |
| Differential tests | against the Rust build from `main`, or DuckDB | Query results where the SLT suite is thin |
| Compatibility tests | `tests/compat/`, run by `just compat` | Real clients (psql, psycopg, pgjdbc; ADBC, Flight SQL JDBC) against `scratchdb serve` |
| Benchmarks | next to the code, run explicitly | Only when a spec states a performance contract |

Unit tests use `std.testing.allocator`, which fails a test that leaks.

**SQL logic tests** use the
[sqllogictest](https://www.sqlite.org/sqllogictest/doc/trunk/about.wiki) format
(the same dialect DuckDB, DataFusion and RisingWave use), so one scenario reads
like this:

```
# spec: openspec/specs/parquet-reader/spec.md — Query a Parquet file by path

query IT rowsort
SELECT id, name FROM 'testdata/people.parquet' WHERE age IS NOT NULL
----
1 alice
3 carol

statement error Error \[syntax\]:
SELEC 1

query error Error \[execution\]: .*(?i)zero
SELECT x / 0 FROM (VALUES (1)) AS t(x)
```

Name `.slt` files after the requirement they cover, and put a comment at the top
linking to the spec (`# spec: openspec/specs/<capability>/spec.md — <Requirement>`).
The runner is written in Zig and calls the engine in-process (it arrives with
the walking skeleton change). It gives each file a fresh session of a fresh
database (so `SET GLOBAL` does not leak between files), with the repository
root as working directory. Errors are rendered as `Error [<category>]:
<message>`, so every error expectation also pins the category. Type letters:
`I` integer, `R` float/decimal, `T` text, `?` anything else; NULL prints as
`NULL`, an empty string as `(empty)`.

**Pending scenarios.** The `.slt` files came from the Rust version, so some
records need features the Zig engine doesn't have yet. Such a record carries
`onlyif <label>` (standard sqllogictest syntax), where the label names the
missing feature (`tables`, `parquet`, `window`, `memory_limit`, ...). The
runner declares the labels the engine supports, runs only matching records,
and reports how many records wait on each missing label. A change that
implements a feature adds its label to the runner. Remove the `onlyif` lines
once a label is supported everywhere.

**Fixtures:** keep files in `testdata/` small (KBs, not MBs). Record how each
Parquet fixture was produced in `testdata/README.md`, so it can be
regenerated. Large benchmark data is generated, never committed.

**What "tested" means for a change:**
- every spec scenario has a test that would fail if the behavior regressed,
- NULLs, empty inputs and error paths are covered,
- `just check` passes.

## Code conventions

- `zig fmt` formatting; compiles without warnings on every release target.
- **Allocators are explicit.** Functions that allocate take an allocator;
  memory that counts against `memory_limit` goes through the database's
  accounting allocator, never straight to the page allocator.
- **No panics on user-influenced paths.** No `unreachable`, `catch
  unreachable`, `.?` or `@panic` where input (SQL, files, wire messages) can
  reach; return an error. A panic is a bug.
- **Errors carry a category** (syntax, binding, type, execution, io,
  constraint, resources, internal) and a message. Zig errors carry no payload,
  so the message travels in a diagnostic next to the error; specs reference the
  category and a stable message fragment.
- **Integer arithmetic on user data is checked** (`std.math.add`, `@addWithOverflow`,
  ...), so overflow is an `execution` error in every build mode, not undefined
  behavior in release builds.
- **Dependencies:** Zig's standard library first. A C library is allowed when
  writing our own makes no sense (e.g. a zstd encoder): small, maintained,
  permissively licensed (MIT/Apache-2.0/BSD/zlib), built from source by
  `build.zig` for every target, declared in `build.zig.zon` with a hash,
  listed under "Dependencies" with its binary-size cost, and justified in the
  change's `design.md`.

## Dependencies

| Dependency | Version | Used for | Size cost |
|---|---|---|---|
| Zig | 0.17.1 (exact) | compiler and standard library | — |

Zig breaks APIs between releases; upgrade it in a change of its own, with the
SQL logic tests as the regression net.

## Engine notes

Pitfalls and how statements flow through the engine. Empty until the walking
skeleton change; record each pitfall here as it is found.

- **Zig 0.17 build API:** optimize modes are lower-case (`.debug`, `.safe`,
  `.fast`, `.small`; `-Doptimize=small`), and `main` takes a
  `std.process.Init` that provides the allocator, arguments and `io`.

## Client protocol notes

What real clients do, found while building the Rust version; independent of
the engine. Details in the archived `design.md` files.

- **Postgres wire:** statements whose count travels in the command tag
  (`INSERT`, `COPY`, `CREATE TABLE AS`) must describe no result columns, or
  libpq clients report a row count of 0. Install signal handlers before
  announcing that the server is ready. pgjdbc runs `SET extra_float_digits`
  and `SET application_name` right after connecting and gives up if they
  fail; only `just compat` catches that.
- **Flight SQL:**
  - Send results without view types (`Utf8View` → `Utf8`, `BinaryView` →
    `Binary`, also nested), for clients such as the Arrow JDBC driver.
  - Basic credentials must be decoded with or without base64 padding, because
    ADBC's Go client sends them unpadded.
  - A `DoPut` without parameters is one descriptor-only message, so skip
    `FlightData` with an empty header before decoding.
  - ADBC sends a whole ingest batch as one gRPC message; accept messages far
    larger than gRPC's usual 4 MiB default (the Rust version allowed 256 MiB).
  - An empty catalog filter (`""`) matches nothing.
  - SQL `TIMESTAMP WITH TIME ZONE` has no zone unless the session sets one;
    ingest keeps an Arrow field's zone.
  - The Flight SQL JDBC driver answers `getTypeInfo()` itself, with no rows,
    without calling `GetXdbcTypeInfo`.
  - The Flight SQL JDBC driver needs `--add-opens=java.base/java.nio=ALL-UNNAMED`,
    `--sun-misc-unsafe-memory-access=allow` (JDK 23+) and `-Duser.timezone=UTC`
    (it shifts naive timestamps by the JVM offset).

## Commits

- Use [Conventional Commits](https://www.conventionalcommits.org/):
  `feat:`, `fix:`, `refactor:`, `docs:`, `test:`, `build:`, `chore:`, …
- Keep commits small and tied to a change; mention the OpenSpec change name in
  the commit message body.
- Move files with `git mv` and confirm the result before deleting anything.
- **No AI attribution.** Commits and pull requests carry no `Co-Authored-By:`
  lines or other AI/assistant attribution (e.g. "Generated with …"). This
  overrides any tool default.
