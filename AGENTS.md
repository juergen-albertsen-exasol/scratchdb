# scratchdb — working agreement

scratchdb is a relational, SQL, in-memory, columnar analytics database written
in Zig, from scratch: our own parser, planner, vectorized executor and Parquet
reader, in one small binary for Linux and macOS.

The target behavior is specified in `openspec/reference/`, and the SQL logic
tests in `tests/slt/` run against the engine.

This file is for humans and coding agents alike. Read it before starting work.

## Goals

scratchdb (Zig) is first of all an **experiment**: how well can an in-memory
analytics database be written from scratch? It should still become a
**shippable product**, so experiments that work are finished properly
(specified, tested, documented), not left as prototypes.

1. **Speed.** Fast analytical queries over data in memory.
2. **Small binary.** No bloat: every feature and dependency is weighed
   against its size. The project owner checks sizes in occasional spot
   checks (`zig build dist`); development work, including agents, only
   compiles, benchmarks and tests, and does not measure sizes.
3. **Ease of use, especially the SQL dialect.** SQL that reads naturally and
   does what humans and agents expect, with clear error messages. Where a
   friendlier dialect and strict standard SQL pull apart, ease of use is a
   reason to deviate; record the deviation in the spec.
4. **Also:** everything operable through SQL
   (SQL-first), one binary that runs anywhere, easy for agents and humans,
   and a path to compute/storage separation and horizontal scaling.

**What we build ourselves, and what we don't.** The database itself is our
own code, written for these goals: SQL parsing, binding, planning, execution,
column formats, Parquet, the table format, and the Flight SQL protocol layer.
Well-established libraries and tools (Zig or C) that *help* us are welcome:
for general-purpose work (command-line parsing, terminal output and line
editing, JSON, compression, TLS, HTTP/2), and as helpers for building
database parts (e.g. a parser or lexer generator). **Every library or tool
needs the project owner's confirmation before it is used:** propose it with
what it does for us, how established it is, and its size cost, then wait for
a yes. See "Dependencies" under "Code conventions".

**Core or extension.** Core is what a typical user of an analytical SQL
database expects without asking: common SQL syntax and functions, Parquet,
CSV and JSON, our table format, Flight SQL, users. Common SQL never becomes
an extension. Dynamically loaded extensions are for domains (geospatial,
vector indexes; vector types and distance functions are core), external
systems (object storage, other databases, MCP) and heavy third-party code.
When the extension architecture cannot express such
an extension, the architecture grows rather than the feature moving into
core. Extension points and which roadmap items are extensions:
[`roadmap/extensions.md`](roadmap/extensions.md).

## Starting a session

Everything needed to continue lives in the repository; nothing should depend on
an earlier conversation. In a fresh session:

1. Read this file, then [`ROADMAP.md`](ROADMAP.md): step status, the next step,
   decisions already made for planned steps, and open questions. Steps up
   to 26 lead to the first viable state; work beyond it is in topic files
   under [`roadmap/`](roadmap/), read when a task touches that topic. For the
   code's structure, read [`ARCHITECTURE.md`](ARCHITECTURE.md).
2. `openspec list` shows changes in flight. If one exists, `openspec status
   --change <name>` and read its `proposal.md`, `design.md`, delta specs and
   `tasks.md`; continue with the first unchecked task (`/opsx:apply <name>`).
3. `git status` and `git log --oneline -10` show uncommitted work and recent history.
4. Current behavior of the Zig engine is in `openspec/specs/`; the behavior it
   is heading for is in `openspec/reference/`. The reasons behind both are in
   the `design.md` files under `openspec/changes/archive/`. Archives are
   history: never edit them, and trust `ROADMAP.md` over plans written in
   them. Archives up to `2026-11-30-*` describe an earlier
   implementation; their behavior decisions still hold, their implementation
   decisions do not. Archives and older commits use earlier step numbers
   (`Z3b`, `4b`, ...); "Earlier step numbers" in `ROADMAP.md` maps them.

Before a session ends, everything it decided or learned goes into the
repository, so that a new session can continue from the repository alone:
decisions for planned steps into `ROADMAP.md`, for later topics into their
file under `roadmap/`; decisions for a change, and
anything implementation revealed (spec corrections, pitfalls), into its
`design.md` and delta specs; progress into `tasks.md` (ticked boxes, and a
note under the first open task when work stopped on a blocker or a question);
new conventions, tools and prerequisites into this file (see "Keeping docs
current"). Nothing lives only in chat.

## Architecture in one page

Goals: see [Goals](#goals) above. These are the principles;
[`ARCHITECTURE.md`](ARCHITECTURE.md) shows with diagrams how the code
implements them today: modules and their imports, how a statement runs,
push pipelines, columnar data, the Parquet scan, memory and lifetimes,
extensions, and where planned steps attach.

```
 CLI    ─┐                                                      ┌─► shared catalog: schemas, tables, views
 MCP    ─┼─► Session ─► parse ─► bind ─► optimize ─► execute ───┤
 Flight ─┘   (opened from one Database per process)             └─► Parquet files
```

1. **Engine: our own.** Tokenizer and recursive-descent parser, binder (names,
   types, coercion), logical plan and optimizer, and a vectorized executor over
   columnar batches. No SQL engine library.
2. **Column format:** Arrow's memory layout (validity bitmaps, offsets,
   dictionaries), implemented by us, so Flight SQL and ADBC clients receive
   batches without conversion.
3. **Interfaces:** CLI, MCP and Arrow Flight SQL, all thin transports over
   one session layer. CLI and Flight SQL are core; the MCP server is an
   extension. Flight SQL (through ADBC, or the Flight SQL JDBC driver)
   is the programmatic interface. No Postgres wire protocol and no Postgres
   catalog emulation.
4. **Storage:** table data lives in Parquet files under a table format (local
   disk, later S3 through the remote-files extension), and memory is a cache of Parquet bytes, so tables can be
   larger than memory. Until then, tables are held entirely in memory.
5. **Writes:** full DML through a table format we implement (Iceberg or Delta
   Lake; see `ROADMAP.md`).
6. **Scale-out later:** object storage as shared storage, then distributed
   plans. Don't assume one process owns the data.
7. **Everything through SQL.** Every capability (data, settings, introspection,
   users, monitoring, cluster) is reachable via SQL statements, functions or
   system tables. Interfaces add presentation only. The sole exception is
   process bootstrap (start, data dir, ports), and those values are readable via SQL.
8. **Small and portable.** Database code is our own; general-purpose work may
   use mature convenience libraries (see "Goals" and "Dependencies"). Code
   stays portable to every release target; `zig build dist` builds them all
   on demand.

Roadmap and open questions: [`ROADMAP.md`](ROADMAP.md) (the numbered steps up
to the first viable state) and its topic files under [`roadmap/`](roadmap/)
(everything after), the only authoritative plan.

## How we work: spec-driven with OpenSpec

All behavior is specified before it is built. We use
[OpenSpec](https://github.com/Fission-AI/OpenSpec) (`openspec` CLI, schema
`spec-driven`).

```
openspec/
├── config.yaml        # project context + per-artifact rules (read it)
├── reference/         # target specs, read-only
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
   change" table of `ROADMAP.md` (for a step up to 26, or every step) or in
   the topic's file under `roadmap/` (work after step 26, a new topic
   getting a file of its own and a row under "Later, by topic"); split
   large steps into sub-steps in `ROADMAP.md`,
   numbered with dots (`4.4.1`, `4.4.2`), never letters (rule at the top of
   `ROADMAP.md`).
   See "Making decisions" below for how to put a decision to the owner.
2. **Propose** — `/opsx:propose "<idea>"` creates `openspec/changes/<name>/` with
   proposal, delta specs, design and tasks. Name a change after what it
   does (`window-frames`), without a `zig-` prefix; archived changes keep
   the names they had. Review and edit these by hand until
   they are right; this is the cheapest place to fix mistakes.
3. **Validate** — `openspec validate <name> --strict`.
4. **Apply** — `/opsx:apply <name>` works through `tasks.md`, ticking boxes as it goes.
   Tests first, then implementation.
5. **Verify** — `zig build check` must pass (see below). If implementation forced a
   design change, record it in the change's `design.md` before archiving.
6. **Archive** — `/opsx:archive <name>` merges the delta specs into
   `openspec/specs/` and moves the change to `changes/archive/`.
7. **Roadmap** — update `ROADMAP.md` when proposing (status, link) and when
   archiving (done, archive link); resolve or move open questions there.

### Making decisions

Design and SQL-dialect decisions belong to the project owner. Put them like
this:

- **All open decisions at once**, each short, with a recommended option,
  so the owner answers them together.
- **Explain the concept** with a concrete example first.
- **Say how other databases do it:** always PostgreSQL and DuckDB, plus
  others where known (SQLite, ClickHouse, MySQL, Snowflake, HyPer/Umbra,
  ...). Test locally where possible (`duckdb` and `sqlite3` are installed);
  mark answers from documentation as such.
- **Make each question self-contained:** name the databases that use each
  option inside the option itself, since a question dialog may hide the
  surrounding text.
- Record the decision with its reasons and the comparison in `ROADMAP.md`
  ("Decided" table), the topic's file under `roadmap/`, or the change's
  `design.md`.

Ask before starting a new roadmap step or a new change, even when an
earlier answer seemed to cover it: a "yes" to a question that bundles
several next steps approves only the first.

### Finishing a change

1. `openspec archive <name> --yes`.
2. Replace every `Purpose: TBD - created by archiving ...` placeholder in
   `openspec/specs/` with a real purpose. Archiving also drops delta-spec text
   that sits outside requirements; restore anything needed into the Purpose.
3. `ROADMAP.md`: mark the step done with the archive link, mark the next step
   `next`, remove captured decisions from the "Decided" table.
4. Go through "Keeping docs current" below and update what the change affected.
5. `openspec validate --all --strict` and `bash scripts/check-docs.sh`: the
   gate (`zig build check`) passed before archiving; run it again only if
   code changed since (see "Building and testing").
6. One Conventional Commit for the change (`feat!:` plus a `BREAKING CHANGE:`
   footer when observable behavior changed incompatibly), then push.
   Checkpoint commits made while applying (`wip(<change>): ...`) are
   squashed into that one commit (`git reset --soft` to the commit before
   them) before pushing; the proposal commit stays separate.

Without Claude Code, the same steps are available from the CLI:
`openspec new change <name>`, `openspec status --change <name>`,
`openspec instructions <artifact> --change <name>`, `openspec archive <name>`.

### Keeping docs current

Docs fall behind when nobody is prompted to update them. Before finishing a
change, check each row that applies:

| When a change… | Update |
|---|---|
| adds, moves or removes a source directory or module | "Repository layout" below, the module's top-level `//!` doc comment, and "Modules" in `ARCHITECTURE.md` (diagram and table) |
| changes the architecture: a statement kind or phase, a pipeline operator or breaker, vector layout or memory ownership, a file format reader, an extension point, an interface, or finishes a step listed under "Where the planned parts attach" | `ARCHITECTURE.md` (its last section says which part), in the same commit |
| adds or renames a capability | capability names under "Rules" and the naming rule in `openspec/config.yaml` |
| changes how statements flow, or hits a pitfall (Zig, a client, a format) | "Engine notes" or "Client protocol notes" |
| adds a `zig build` step, tool or prerequisite | `build.zig`, "Building and testing", prerequisites |
| adds a dependency to `build.zig.zon`, or upgrades Zig | "Dependencies" |
| implements a feature an `onlyif` label stands for | `SessionEngine.supported` in `src/slt.zig`, the `onlyif` lines, and the label list under "Building and testing" |
| makes, defers or raises a decision | `ROADMAP.md` ("Decided" table, open questions), or the topic's file under `roadmap/` for work after step 26 |
| changes user-facing usage | `README.md` |
| establishes a new convention | this file |

`scripts/check-docs.sh` (part of `zig build check`) fails when the mechanical parts
drift: capabilities missing from either capability list, source directories
missing from the layout or from the module table in `ARCHITECTURE.md`,
`zig build` steps missing from the build section, dependencies missing from
"Dependencies".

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
  `data-export`, `memory-management`, `mcp-server`, `server`, `flight-sql`,
  `extensions`, `transactions`, `persistence`, `prepared-statements`,
  `users`, `privileges`, …
- Useful commands: `openspec list`, `openspec list --specs`, `openspec show <item>`,
  `openspec view`, `openspec validate --all --strict`.

## Repository layout

```
ARCHITECTURE.md       # how the code is built today, with diagrams; kept current with every change
ROADMAP.md            # the numbered steps up to the first viable state (step 26), their decisions and open questions
roadmap/              # topics after step 26, one file each, with their decisions and open questions
build.zig             # build graph: library module, binary, test step
build.zig.zon         # package manifest: Zig version, dependencies
src/root.zig          # scratchdb library: public API (Database, Session, Result)
src/main.zig          # the single scratchdb binary: calls cli.run
src/extension/        # the scratchdb-extension package: C boundary to extensions (host function table, Arrow C Data Interface) and the Zig wrapper extension authors use (imports: std)
src/types/            # SQL types (interned list types), decimal arithmetic, dates and times, UUIDs, time zones (TZif reader, POSIX rules, zone cache), Unicode case and display width tables (generated), LIKE matcher, regular expressions (Pike VM), string functions, value text, CSV fields and JSON strings, the TOML parser of config files, scalar casts (imports: std)
src/sql/              # tokenizer, statement splitter, AST, parser, the completion context of the shell's Tab (`complete.zig`), the spans of the shell's syntax highlighting (`highlight.zig`) (imports: std)
src/parquet/          # Parquet reader and writer: Thrift compact protocol (read and write), metadata, statistics and type mapping, codecs (Snappy, gzip, zstd, LZ4_RAW, the deprecated LZ4, Brotli with its embedded dictionary), levels, dictionary and delta decoders, column readers (list columns assembled from repetition and definition levels), the writer of `COPY TO` and table files (row groups encoded apart and appended in order, `PLAIN` or dictionary pages, Snappy and LZ4 encoders, statistics) (imports: types)
src/iceberg/          # Iceberg tables (step 10.1 spike; the tables of checkpoints since step 10.2.2.2): Avro reader and writer, table schema with field ids and bounds, manifests and manifest lists, deletion vectors (Roaring bitmaps, Puffin files), table metadata, commits that create the next metadata file atomically (imports: types, parquet)
src/fs/               # file access: positional reads of byte ranges, glob matching and expansion, files written atomically, free disk space (imports: types)
src/plan/             # binder: names, types, coercion, column names, Parquet file sets and their combined schema, Hive partition columns, FROM lists and join scopes; set operations (UNION BY NAME, ORDER BY over output columns); outer references, outer aggregates and LATERAL; bound plans; join pushdown and join conditions; decorrelation of correlated subqueries and LATERAL inputs; registry of extension functions (imports: types, sql, parquet, fs, extension)
src/exec/             # vectors (list views among them), batches, kernels, expression evaluator, push pipelines, the cancellation token a statement's pipelines check (`cancel.zig`), parallel regions (morsels of a source on several threads, the gate that keeps their order, partial aggregations merged in order of first appearance, sorts per thread), tasks and a parallel sort on several threads (`workers.zig`), sort (ties in input order; spilling runs to temporary files and merging them), distinct, hash aggregation (with a mask; both spilling to hash partitions, as `INTERSECT`/`EXCEPT` do), window functions (spilling by hash partitions), hash joins (spilling as a grace hash join) and nested-loop joins (kept and null-safe build sides, LATERAL), `INTERSECT`/`EXCEPT`, per-group limits, subqueries (correlated ones per parameter tuple) and CTE buffers, table functions (`unnest`, series) and the select-list `unnest` expansion, Parquet scan and row-group pruning, calls of extension functions, tables held in memory (versions, segments, key indexes) or stored in their data files (stored segments read by runs with pruning, a cursor that loads them), the byte cache of their column chunks (segmented LRU), the catalog of schemas, tables and views as immutable snapshots (with the merge of a commit), the insert sink (with a skip mode for `ON CONFLICT DO NOTHING`) and the checks of keys against stored rows, the sink of `DELETE`, `UPDATE`, `ON CONFLICT DO UPDATE` and `MERGE` (row positions, new rows, rewritten versions), and the sink of `COPY TO` (CSV, JSON, Parquet) with blocks of a file encoded on several threads and written in order (`writes.zig`), temporary files, the encoding of row chunks shared by spilled runs and the write-ahead log, `EXPLAIN`'s plan rows (`explain.zig`) and the counters of `EXPLAIN ANALYZE` (`profile.zig`) (imports: types, parquet, fs, plan, extension)
src/storage/          # data directory (lock, format marker), write-ahead log (writer and reader), encoding of catalog changes (rows through `exec`'s encoding), replay at startup, streaming loads (Parquet files in `loads/` the log references), checkpoints into Iceberg tables and the catalog file `scratchdb.catalog` (imports: types, parquet, fs, plan, exec, iceberg)
src/session/          # Database (with the main catalog and the attached ones: each a current snapshot, identities and a data directory; the lock), Session, Result, diagnostics, accounting allocator with the memory limit and the total memory it defaults from, transactions, extension loader, settings (SET/SHOW/RESET), the config file, the tables of `information_schema`, the operating system's time zone, the listener list of `serve` (`listen.zig`), users with their Argon2id hashes and the credential check of sign-in (`users.zig`), the sessions and running statements that `information_schema` lists and `KILL` stops (`activity.zig`), roles, owners, grants and the checks of privileges (`access.zig`), the file-access policy of users who are not admins (`files.zig`), `ALTER TABLE`'s working definition and `SHOW CREATE`'s text (`alter.zig`) (imports: all above)
src/wire/             # protocols of the server, our own: protobuf and the Flight and Flight SQL messages, HTTP/2 (frames, HPACK with Huffman, connections of both roles, flow control), gRPC (framing, status, trailers), flatbuffers, Arrow IPC (types, schema and batch messages, a reader) (imports: std)
src/server/           # the Flight SQL server of `scratchdb serve`: listener, connections and call tasks, stop (`server.zig`), results as Arrow arrays (`results.zig`), tokens, sessions, held results and prepared statement handles (`sessions.zig`), parameter values from Arrow arrays (`params.zig`), the Flight SQL calls (`flight_sql.zig`, `sql_info.zig`), the metadata calls as queries over `information_schema` (`metadata.zig`), bulk ingest's Arrow fields as SQL types and its arrays checked and read (`ingest.zig`), the Flight SQL client of the CLI's `--connect` (`client.zig`), TLS: certificate and key loaded and checked, handshakes (`tls.zig`) (imports: session, types, wire, tls)
src/cli/              # argument parsing, output formats, cli.run, client mode (`--connect`, `--password`), `serve` (options, password, signals), interactive shell, line editor (one buffer per statement, wrapped rows, reverse search, Tab completion), the history file (`history.zig`), completion candidates read from `information_schema` through the shell's runner (`complete.zig`), terminal layer (password prompt without echo) (imports: session, types, server)
src/slt/              # SQL logic test runner, its own executable (imports: the scratchdb module)
tests/slt/            # SQL logic tests (*.slt) — the main behavioral test suite
tests/extensions/     # test extensions (built as .sdbx by zig build test-extensions, not shipped) and the extension scope test
tests/iceberg/        # scratchdb-iceberg, the step 10.1 spike's tool (create, append, delete, replace, sql over Iceberg tables), run by zig build conformance -- iceberg
tests/serve/          # process checks of scratchdb serve against the built binary (signals, ports, passwords, data directories), run by zig build unit
tests/compat/         # client compatibility programs (ADBC, Flight SQL JDBC), run by zig build compat
tests/conformance/    # known failures per conformance suite (zig build conformance)
testdata/             # small, checked-in fixtures (see testdata/README.md)
scripts/check-docs.sh # mechanical doc-drift checks (and that every file's tests are referenced from its directory's root file), part of zig build check
scripts/test_runner.zig # writes Zig's test runner without allocation stack traces, the one every unit test binary uses (see "Building and testing")
scripts/fixtures.py   # writes the Parquet fixtures in testdata/ (zig build fixtures)
scripts/writers.py    # writes testdata/writers/ with DuckDB, Polars, DataFusion, arrow-rs, Spark (run by hand; needs uv and a JDK)
scripts/certs.py      # writes the test certificates and keys in testdata/tls/ (run by hand: uv run scripts/certs.py testdata/tls; commit the result)
scripts/unicode.py    # writes src/types/unicode_case.zig and unicode_width.zig from the Unicode Character Database (zig build unicode)
scripts/compat.sh     # client compatibility tests over Flight SQL (zig build compat)
scripts/conformance.py # external conformance suites: TPC-H, SQLite's sqllogictest corpus, files written by COPY read by DuckDB and pyarrow (zig build conformance)
scripts/clean.zig     # deletes zig-out and .zig-cache (zig build clean; Zig's build system has no step that removes a directory)
openspec/             # specs, reference specs and changes (see above)
.github/workflows/    # CI: zig build check on Linux on every push; macOS and fuzzing nightly (see "Building and testing")
```

Directories under `src/` are introduced by an OpenSpec change whose
`design.md` explains the boundary, and listed here. Don't split speculatively.
Each directory `src/<name>/` has a root file `src/<name>.zig` (the Zig
standard library's convention) with the `//!` doc comment and the exports,
and whose `test` block references every file of the directory that has
tests (`_ = name;`), or filtered test binaries skip them
(`scripts/check-docs.sh` checks it).
Imports point one way: `types` ← `sql`, `parquet`, `fs` ← `plan` ← `exec`
← `storage` ← `session` ← `server` ← `cli`, and `session` ← `slt`; `iceberg`
imports `types` and `parquet`, and `storage` imports it; `wire` imports only
`std` and only `server` imports it, as only `server` imports the
dependency `tls`; `extension` is a leaf like `types` (it imports
only `std`), used by `plan`, `exec` and `session`, and is also the
`scratchdb-extension` module that extensions import.

## Building and testing

Prerequisites: Zig 0.17.1 exactly (`brew install zig`; `minimum_zig_version`
in `build.zig.zon`) and the `openspec` CLI (`npm install -g
@fission-ai/openspec`). For `zig build fixtures`, `zig build compat`, `zig build conformance`, `zig build unicode` and `scripts/certs.py` only: [`uv`](https://docs.astral.sh/uv/)
(`brew install uv`; `zig build unicode` also needs network access to
unicode.org, `zig build conformance` to fetch DuckDB, pyiceberg, DuckDB's `tpch` and
`iceberg` extensions and SQLite's sqllogictest corpus), and for `zig build fixtures` also `zic` (macOS and
Linux distributions ship it; it compiles the test zone in
`testdata/zoneinfo-src/`); for `zig build compat` also a
JDK (`brew install openjdk`), plus network access to fetch ADBC, pyarrow and
the Flight SQL JDBC jar. `scripts/writers.py` (run by hand, see
"Fixtures" below) needs `uv`, a JDK and network access too. `zig build
compat` runs ADBC and the Flight SQL JDBC driver against `scratchdb
serve --memory`.

Every task is a `zig build` step, defined in `build.zig`; `zig build -l`
lists them. There is no other task runner, so the same commands work on every
platform.

```sh
zig build                         # debug build (zig-out/bin/scratchdb)
zig build test                    # all tests: unit tests and SQL logic tests (--summary all: every test with its result)
zig build unit                    # unit tests only (library in 5 shards side by side, extension package, binary, SLT runner, extension scope test, CLI checks, serve process checks)
zig build unit -Dtest-filter=TLS  # only the library's unit tests whose names contain the text (repeatable), as one test binary; the other test binaries still run
zig build unit -Dalloc-traces     # with a stack trace per allocation, so a leak report names where the leaked memory was allocated (Zig's own test runner; several times slower)
zig build focus                   # while working: unit tests of the .zig files changed against HEAD, or of -Dtest-filter; one test binary per filter, in parallel (not in check)
zig build slt                     # SQL logic tests at 1 and at 4 threads, each in 4 processes side by side; zig build slt -- <path substring> runs matching files
zig build bench -Doptimize=safe   # kernel benchmark over ~10 million values (compare build modes)
zig build run -- -c "SELECT 1"    # run the binary
zig build test-extensions         # build the test extensions into zig-out/test-extensions/ (zig build slt and unit build them anyway)
zig build -Dbuild-id=<id>         # override the build id extensions must match (default: version, -dev-, git commit, -dirty)
zig build fmt                     # format
zig build fixtures                # regenerate the Parquet fixtures in testdata/ (needs uv; commit the result)
zig build unicode                 # regenerate the Unicode tables src/types/unicode_case.zig and unicode_width.zig (needs uv and network; commit the result)
zig build check                   # full gate (docs, fmt, tests, openspec); run before calling work done
zig build dist                    # size-optimized, stripped release builds for every target into zig-out/dist/<target>/bin/ (on demand: size and portability spot checks)
zig build compat                  # ADBC and Flight SQL JDBC against scratchdb serve (not in check)
zig build conformance             # external conformance suites, all or -- <suite> ... (tpch: --sf 0.01, --query 7; sqlite: --file index/view); not in check
zig build -Doptimize=small        # native release build
zig build -Doptimize=small --prefix ~/.local    # install the release build to ~/.local/bin
zig build clean                   # start from scratch: delete zig-out and .zig-cache in the repository root
```

`zig build check` runs its parts in parallel; a failing part prints its
output and fails the step. The docs check and `zig build compat` are bash
scripts, so they need a Unix shell.

**How the gate stays fast** (about 80 seconds after a change, half of it
compiling). Everything runs side by side, one test binary or process
per part:

- **Shards of the library's unit tests.** A test binary runs its tests
  one after another, so `zig build unit` splits the library's tests into
  five test binaries (`unit_shards` in `build.zig`: the slowest files
  alone, `exec`, `session`, the rest), each filtered to its files' tests.
  Filters match test names, which start with the file's dotted path, so
  a file's tests exist in a filtered binary only when its directory's root
  file references it (see "Repository layout").
- **Shards of the SQL logic tests.** `zig build slt` runs each of its two
  runs as 4 processes (`scratchdb-slt --shard k/4`: every fourth file).
  Their output is captured and shown only for a failing shard: a run step
  that inherits the terminal holds a lock that keeps every other step
  waiting.
- **No allocation stack traces.** Zig's allocator records 7 stack frames
  per allocation in debug builds, about 30 µs each on macOS, which made
  some tests 45 times slower. Every unit test binary uses Zig's test
  runner with that turned off (`scripts/test_runner.zig` writes it from
  the installed Zig's own), and the SLT runner turns it off for itself.
  Leaks, double frees and writes after free are still caught; for the
  site of a leak run `zig build unit -Dalloc-traces`.

A test that takes more than a few seconds (most do in milliseconds) gets a
look: the slowest decide the gate's time.

**While working, test only what you touch; run the gate once, before
archiving.** So:

1. After an edit, `zig build focus` (seconds): every changed `.zig` file
   under `src/` (tracked or not) becomes a filter on the library's tests,
   which are named after their file (`src/sql/highlight.zig` →
   `sql.highlight.test.`), each compiled and run as a test binary of its
   own; a changed `src/main.zig`, `src/slt/` or `src/extension/` runs that
   binary's tests. It misses the tests of code that uses a changed file:
   after changing something many directories build on (`types`, the
   tokenizer, the vector layout), name them too (`zig build focus
   -Dtest-filter=sql. -Dtest-filter=plan.`; given filters replace the
   changed files). The step reads `git status` while configuring, so
   Zig's configuration cache is off for every `zig build` (about 0.15 s).
2. For SQL logic tests a change adds or touches, `zig build slt --
   <file>`.
3. Before archiving: `zig build fmt`, then `zig build check` once, with
   its output and exit code in the same command (`zig build check 2>&1 |
   tail -40; echo "exit ${pipestatus[1]}"`), so it never runs again just
   for its result. Again only after fixing a failure.
4. After archiving and doc edits, `openspec validate --all --strict` and
   `bash scripts/check-docs.sh`, not the gate.

**CI** (`.github/workflows/ci.yml`, GitHub Actions): every push to `main`
and every pull request runs `zig build check` on Linux. Nightly and on
demand (Actions → CI → "Run workflow", with the number of fuzz
iterations) it also runs on macOS, where runners queue long and local work
already runs the gate, and the fuzz tests and `zig build conformance` run
on Linux (`uv` installed by `pipx` at a pinned version); a nightly run is
skipped when `main` is still at the commit of the last successful one.
Those runs also load the test extension into a stripped release build:
on macOS as the last step of the gate, on Linux in the job
`extensions-linux`, which builds for `x86_64-linux-gnu.2.28` and runs
`LOAD` in a `debian:10` container (glibc 2.28) through Docker. Zig is installed by `mlugg/setup-zig`
(MIT, pinned by commit; it reads `minimum_zig_version` from
`build.zig.zon` and verifies the download), the `openspec` CLI by npm at a
pinned version. Actions are pinned by commit hash; a new action, like any
tool, needs the owner's confirmation.

Release targets (`zig build dist`, not part of the gate), for now:
`x86_64-linux-gnu.2.28` and `aarch64-macos`. Linux arm64 and Windows
x86_64 (native, not through WSL) are later targets, Intel Macs are none
(see [`roadmap/platforms.md`](roadmap/platforms.md)). Linux builds link glibc 2.28 dynamically, so extensions
load through `dlopen` (static builds cannot load libraries); Zig
cross-compiles against that glibc version without a sysroot.

To run Linux code on a Mac, use Podman (`brew install podman`; `podman
machine start` once), not Docker: cross-compile with `zig build
-Dtarget=aarch64-linux-gnu.2.28` (native in Podman's arm64 VM, though not
a release target yet), then run the binary in a container with the oldest
supported glibc, e.g. `podman run --rm -v "$PWD/zig-out/bin:/x:ro"
docker.io/library/debian:10 /x/scratchdb -c "SELECT 1"` (Debian 10 has
glibc 2.28). The x86_64 build is checked on CI, not under emulation.

### Test layers

| Layer | Where | Use for |
|---|---|---|
| Unit tests | `test` blocks next to the code | Internal functions: tokenizer, type coercion, encoders, kernels |
| SQL logic tests | `tests/slt/<capability>/*.slt` | **Anything SQL-visible.** Default choice for spec scenarios |
| Fuzz tests | `std.testing.fuzz` next to the code | Parsers and decoders that read untrusted input (SQL, Parquet, wire messages) |
| Differential tests | against DuckDB | Query results where the SLT suite is thin |
| Conformance suites | ported into `tests/slt/`, or fetched/generated by `zig build conformance` (suites in `scripts/conformance.py`, known failures in `tests/conformance/<suite>/known-failures.txt`; today: `tpch`, `sqlite`, `export`, `iceberg`) | External standards (PostgreSQL regression tests, SQLite sqllogictest, TPC-H/TPC-DS answers, `parquet-testing`, Arrow/ADBC suites); which suite enters at which step is in `ROADMAP.md`, and each step's `design.md` names the suites it must pass |
| Compatibility tests | `tests/compat/`, run by `zig build compat` | Real clients (ADBC, Flight SQL JDBC) against `scratchdb serve` |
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
The runner (`src/slt/`, executable `scratchdb-slt`) is written in Zig and
calls the session layer in-process. `zig build slt` runs the suite twice,
at the same time: with `--threads 1`, and with `--threads 4
--morsel-rows 2048` (one held table segment per morsel), so tables of
more than 2,048 rows take the parallel paths; each run is split into 4
processes (`--shard k/4`; `--quiet` prints a process's report only when
it fails), each with its own temporary directories
(`.zig-cache/slt-tmp-<threads>-<morsel rows>-<k>`).
A record whose result would differ between the two (a `DOUBLE` sum over
many rows) rounds it. It gives each file a fresh session of a fresh
database (so `SET GLOBAL` does not leak between files), with the repository
root as working directory. `__EXTENSION_DIR__` in a record's SQL stands
for the directory of the built test extensions (`zig build slt` passes it
with `--extension-dir`; a record using it fails without one), as in `LOAD
'__EXTENSION_DIR__/hello.sdbx'`. A `session <name>` line before a record
(in any order with its `onlyif`/`skipif` conditions) runs it in the
session `<name>` of the file's database, created on first use; records
without one run in the default session, and all end with the file. Tests
of several sessions (transactions, snapshot reads) use it. A name starting
with `@` signs its session in as that user (`session @alice`: as
`Database.sessionAs("alice")`, without a password), so privilege tests
run as users; the default session is the local CLI's, signed in as no
one. The runner's databases hash passwords with `users.test_params`. A `load
<path>` line (the rest of the line is the path; `$__TEST_DIR__` stands
for a fresh directory of the run, under `.zig-cache/tmp/`) ends every
session, closes the database and opens a new one on the data directory
`<path>`; `restart` does the same with the last path (in memory, without
one), so a file tests what survives. A failed open fails the record and
leaves a fresh database in memory. Neither takes a `session` line (only
`onlyif`/`skipif`), and both exist only in the `scratchdb` dialect.
Errors are rendered as `Error [<category>]:
<message>`, so every error expectation also pins the category. Type letters:
`I` integer, `R` float/decimal, `T` text, `?` anything else; NULL prints as
`NULL`, an empty string as `(empty)`.

**Fuzzing.** `zig build unit --fuzz=200K` runs the fuzz tests (tokenizer,
splitter, parser, Parquet decoders, codecs and mutated files) for that many
iterations; plain test runs, `zig build check` included, use only their
seed inputs. Long fuzz runs belong to CI (nightly), not to local work: a
run of 200K iterations takes about 10 minutes on the CI runner, keeps a
core busy and prints nothing until it ends. The fuzz tests share one test
binary (the library's shard `rest`; a fuzz test in a file of another shard
would make a second fuzz run) and are fuzzed as one run; its report names only the first test,
but its run count and coverage cover them all, and CI keeps the
coverage between runs in its cache. So a change's `tasks.md` asks for new fuzz tests
with seed inputs, never for a long local fuzz run; the next nightly CI run
counts instead, and a finding there is fixed like any failing test. A
short run (`--fuzz=5K`, about 30 seconds) is fine as a quick look after
writing a decoder.

**Conformance suites.** `zig build conformance` runs the suites in
`scripts/conformance.py` (a `uv` script; `SUITES` maps a name to a
function that yields one outcome per case) against a ReleaseSafe build
of its own, whatever `-Doptimize` says. Generated data goes to
`zig-out/conformance/` (made once per scale factor). A case listed in
`tests/conformance/<suite>/known-failures.txt` may fail; the run fails on
any other failure and on a listed case that passes, so the lists only
shrink. `tpch` runs DuckDB's 22 TPC-H-derived queries over Parquet files
written by DuckDB's `dbgen` (`--sf`, default 1; about 40 s on a Mac),
table names replaced by file paths, and compares each result with
DuckDB's (same columns and rows in order; non-integer numbers within a
relative 1e-9). `sqlite` runs SQLite's sqllogictest corpus (622 `.test`
files from a pinned commit of the GitHub mirror `gregrahn/sqllogictest`,
downloaded once and checked by SHA-256) file by file through
`scratchdb-slt --dialect sqlite` (also built ReleaseSafe and passed as
`--slt`); `--file <substring>` (repeatable) picks files. A case is a file,
and its known-failures line carries the number of records allowed to fail
(`index/view/10/slt_good_0.test 12  # views`): more fail the run, fewer
too ("IMPROVED: lower the count"). A whole run takes about 12 minutes on
a Mac, 10 of them `select5.test`'s timeout (joins of up to 64 tables, no
join reordering yet); the other files take about 100 s. The `sqlite`
dialect of the runner differs from ours: conditions name engines (ours is
`scratchdb`), results compare one value per line formatted by type letter
(`I` truncates, `R` is `%.3f`), and `N values hashing to <md5>` lines are
compared by MD5. `export` writes files with `COPY ... TO` into
`zig-out/conformance/export/` (every type with NULLs, 300,000 rows in
three row groups, NaN, CSV quoting with `,` and `;`, JSON value kinds)
and reads each back with DuckDB and, for Parquet, with pyarrow (its
table registered in DuckDB, so one check query serves both); a case is a
file and a reader, and passes when the reading equals scratchdb's result
for the source query (compared as text). DuckDB's `read_csv` needs
`allow_quoted_nulls=false` to read `""` as an empty string. `iceberg`
(the step 10.1 spike) builds `scratchdb-iceberg` (`tests/iceberg/tool.zig`,
passed as `--iceberg`; `zig build unit` compiles it too) and writes
Iceberg tables into `zig-out/conformance/iceberg/` with it: create,
append, copy-on-write delete, replace, an append and a delete started
from an older version (`--base N`); after each step scratchdb, pyiceberg
(`StaticTable.from_metadata`) and DuckDB's `iceberg` extension
(`iceberg_scan('<dir>')`) must read the same rows, the second delete must
fail with `conflict`, and pyiceberg must plan one of three files for a
filter; then pyiceberg writes a table through a SQLite catalog (appends,
a delete) and scratchdb must read it as pyiceberg does; finally the CLI
checkpoints a data directory (`CREATE TABLE ... AS`, `INSERT`, `UPDATE`,
`DELETE`, `CHECKPOINT`) and pyiceberg and DuckDB must read its table as
scratchdb does, as they must a checkpointed table of repeated values,
whose data file pyarrow must find `LZ4_RAW` (pyarrow says `LZ4`) with
dictionary pages, and a table altered after checkpoints (a column
dropped, retyped and added, then one renamed and a row added; case
`altered`), whose columns they must find by field id. A case is a step
and a reader. A new suite is a function in `SUITES` plus its
known-failures file, named in the step's `design.md`.

**Pending scenarios.** The `.slt` files were written ahead of the engine, so some
records need features the Zig engine doesn't have yet. Such a record carries
`onlyif <label>` (standard sqllogictest syntax), where the label names the
missing feature (`tables`, `parquet`, `window`, `memory_limit`, ...). The
runner runs only records whose labels the engine supports and reports how
many records wait on each missing label. All labels, with the step that
implements each, are in `known_labels` (`src/slt/runner.zig`); an unknown
label fails the run. A change that implements a feature adds its label to
`SessionEngine.supported` (`src/slt.zig`). Remove the `onlyif` lines once a
label is supported. Labels: `order_by`, `limit` (step 4.1);
`aggregates` (step 4.2); `joins` (step 4.3); `cte` (step 4.4.1); `window` (step 4.5.1); `types` (lists and series, steps 11.1 and 11.2: supported; no record carries it any more); `settings` (step 12.2: supported; no record carries it any more); `introspection` (step 12.1: supported; no record carries it any more); `tables` (step 8.1); `schemas`, `views` (step 8.2); `copy` (step 9);
`memory_limit` (step 13.1: supported; no record carries it any more); `server` (step 16.1: supported; no record carries it any more).

**Fixtures:** keep files in `testdata/` small (KBs, not MBs). Parquet
fixtures are written by `scripts/fixtures.py` (`zig build fixtures`); add a
new one there and describe it in `testdata/README.md`. The files of other
writers in `testdata/writers/` come from `scripts/writers.py`, run by hand
(`uv run scripts/writers.py testdata/writers`; it needs a JDK for Spark,
`PATH` with Homebrew's `openjdk` first, and network access), not by `zig
build fixtures`; it pins every writer's version, so a rewrite is
deliberate. Unit tests embed the
fixtures listed in `unit_fixtures` in `build.zig` with
`@embedFile("fixtures/<name>")`, so they need no file access. Large
benchmark data is generated, never committed.

**What "tested" means for a change:**
- every spec scenario has a test that would fail if the behavior regressed,
- NULLs, empty inputs and error paths are covered,
- `zig build check` passes.

## Code conventions

- `zig fmt` formatting; no platform-specific code outside a module that
  handles every release target.
- **Allocators are explicit.** Functions that allocate take an allocator;
  memory that counts against `memory_limit` goes through the database's
  accounting allocator, never straight to the page allocator.
- **No panics on user-influenced paths.** No `unreachable`, `catch
  unreachable`, `.?` or `@panic` where input (SQL, files, wire messages) can
  reach; return an error. A panic is a bug.
- **Errors carry a category** (syntax, binding, type, execution, io,
  constraint, conflict, permission, cancelled, resources, internal) and a message. Zig errors carry no payload,
  so the message travels in a diagnostic next to the error; specs reference the
  category and a stable message fragment.
- **Integer arithmetic on user data is checked** (`std.math.add`, `@addWithOverflow`,
  ...), so overflow is an `execution` error in every build mode, not undefined
  behavior in release builds.
- **Dependencies:** the database itself is our own code (see "Goals").
  Zig's standard library is always fine. Any other library or build-time
  tool (Zig or C) must be well established, maintained and permissively
  licensed (MIT/Apache-2.0/BSD/zlib/public domain), and **confirmed by the
  project owner before it is added**: ask first, with what it does for us,
  alternatives, and its binary-size cost. Once confirmed, it is built from
  source by `build.zig` for every release target, declared in
  `build.zig.zon` with a hash, listed under "Dependencies" with its
  binary-size cost, and justified in the change's `design.md`.

## Dependencies

| Dependency | Version | Used for | Size cost |
|---|---|---|---|
| Zig | 0.17.1 (exact) | compiler and standard library | — |
| `tls` | [tls.zig](https://github.com/ianic/tls.zig) (MIT), commit `99a8cd4` (`build.zig.zon`, pinned by commit and hash) | TLS 1.3 server and TLS 1.2/1.3 client of `serve` and `--connect` (change `tls-serve`); imported only by `server` (`src/server/tls.zig`) | left to the owner's spot check |

Zig breaks APIs between releases; upgrade it in a change of its own, with the
SQL logic tests as the regression net.

## Engine notes

How a statement runs (`src/session/session.zig`, `Session.execute`):
1. Interfaces split a script with `session.splitScript` (the tokenizer
   finds `;` outside strings, quoted names and comments).
2. `sql/parser.zig` parses one statement into an AST whose nodes keep byte
   spans of their text (column names and error messages quote it). A
   query is a body (`SELECT`, `VALUES`, an `ast.SetOperation`, or a
   query in parentheses under outer clauses, `Body.query`) plus its
   `ORDER BY`, `LIMIT`, `OFFSET` and `FETCH` clauses, also inside a
   derived table, preceded by an optional `WITH` (a list of `ast.Cte`;
   `WITH RECURSIVE` sets `Query.recursive`, `recursive` being the
   keyword only before a name, so `WITH recursive AS (...)` names a CTE;
   `Query.fetch` remembers that `limit` came from `FETCH`).
   `Parser.setExpression` reads operands (`SELECT`, `VALUES`, `(` query
   `)`) by precedence climbing (`INTERSECT` binds tighter than `UNION`
   and `EXCEPT`, all left-associative); `((q))` is `q` unless an outer
   clause applies to it; a set operator right after an operand's `ORDER
   BY`/`LIMIT`/`OFFSET`/`FETCH` (`Parser.clauses_end`) gets the
   "parentheses" message. After `(` in `FROM` or an expression a query
   must start with `SELECT`, `VALUES` or `WITH` (`queryAhead`), so
   `((SELECT 1) UNION ...)` is a syntax error there. In expressions, `(` before
   `SELECT`, `VALUES` or `WITH` starts a scalar subquery; `EXISTS (`, `IN
   (` with a query, and `ANY`/`SOME`/`ALL (` after a comparison operator
   are the other subquery forms (`ANY` and `SOME` stay names elsewhere).
   A call's window (`ast.Over`) is `OVER name` (`named_only`) or `OVER
   ([base name] [PARTITION BY] [ORDER BY] [frame])`; a frame
   (`ast.Frame`) is `ROWS`/`RANGE`/`GROUPS` with bounds and `EXCLUDE`,
   its bound order checked here (`syntax`); an offset before `AND` is
   parsed above `AND`'s precedence, as `BETWEEN` bounds are. `IGNORE
   NULLS`/`RESPECT NULLS` after the last argument or after `)` set
   `call.nulls` (only with `NULLS` after it: `lag(x) ignore` is an
   alias). `SELECT` takes `WINDOW name AS (...), ...` after `HAVING`
   (`Select.windows`). None of these words is reserved but `WINDOW`.
   `GROUP BY` is an `ast.GroupBy`: `ALL` standing alone, or
   `ast.GroupingElement`s. `ROLLUP (`, `CUBE (` and `GROUPING SETS (`
   start their forms only before `(`; at `(` an element is `()`, or a
   list when its matching `)` is followed by `,`, `)` or a clause end
   (`Parser.listAhead`; nested lists are flattened, as in PostgreSQL),
   else an expression (`(a + b) * 2`). `ORDER BY ALL` is
   `Query.order_all`. A call's `FILTER (WHERE ...)` (`call.filter`) comes
   after `)` or `IGNORE NULLS` and before `OVER`, only when `(` follows
   `filter`, so `count(*) filter` keeps it as an alias. `ORDER BY` after a call's last argument fills
   `call.order_by`; `WITHIN GROUP (ORDER BY ...)` after `)` (only before
   `GROUP (`, so `within` stays a name) fills `call.within_group`. `SELECT DISTINCT
   ON (...)` fills `Select.distinct_on` (`distinct` stays false);
   `QUALIFY` comes after `WINDOW` (`Select.qualify`). A star (`*`, `t.*`)
   carries `ast.StarModifiers`: `EXCLUDE` names (`ast.ColumnName`,
   optionally qualified) and `REPLACE` items (`expr AS name`), each one
   item or a list in parentheses. `exclude` and `replace` are no
   keywords: `starModifiers` reads them only right after a star (which
   takes no alias), `EXCLUDE` before `(` or a name, `REPLACE` before
   anything but a clause end.
3. `plan/binder.zig` resolves names (case-insensitive, exact spelling wins),
   types every expression, adapts quoted literals to their context, makes
   conversions explicit `cast` nodes, and names output columns. Type
   names in `CAST` and `::` are looked up in the `Database`'s type
   registry (`types/registry.zig`, through `Env.types`): a comptime table
   of built-in names and aliases with their parameter rules
   (`DECIMAL(p[,s])`, `FLOAT[(p)]`, `VARCHAR[(n)]`), then the types added
   at runtime (`SqlType.added`, a name over a core storage type that every
   operator handles as its storage type; it casts only from `NULL` and to
   itself, and combines with nothing else). Arithmetic casts `TINYINT`,
   `SMALLINT` and `INTEGER` operands to `BIGINT` and `REAL` ones to
   `DOUBLE`, so `exec` has no kernels for them; `sum`/`avg` cast the small
   integers to `INTEGER` and `REAL` to `DOUBLE` for the same reason. A Parquet
   path or `read_parquet(...)` in `FROM` is expanded here (`fs.glob`, if
   it is a pattern) into files; of each, only the footer is read (the
   last 64 KiB, a second read if the footer is longer; through the
   `Database`'s `std.Io`) and decoded by `parquet.File.open`. The files'
   schemas combine into one table (by name, lossless widening). The
   `key=value` directories of the paths (`plan/partition.zig`) add
   partition columns after the file columns (a file column of the same
   name is hidden), then a virtual `filename` column is added. Each file
   gets a `bound.Fill` per table column: one of its columns, or a
   constant (its partition value, its path, or NULL where it lacks the
   column); the bound source records which columns the query uses.
   `BYTEA` (`SqlType.bytea`, family `binary`) shares `VARCHAR`'s string
   layout and its `Value.varchar` (as `DATE` shares `.int`); only the type
   tells them apart (`value.writeText` writes `\x` and hex), so every
   string kernel and every sink that copies strings handles bytes too.
   `X'..'` is a `binary_string` token whose digits the parser checks; a
   quoted literal next to a `BYTEA` adapts through `text.parseBytea`; `||`
   of two `BYTEA` operands is a `concat` node of type `BYTEA`, and
   `length` counts bytes. `UUID` (`SqlType.uuid`, family `uuid`) is an
   `i128` in `Value.decimal`: the 16 bytes as a big-endian number with
   the top bit flipped (`types/uuid.zig`: `parse`, `format`, `fromBytes`,
   `toBytes`), so the `i128` kernels compare, sort, hash and join it in
   byte order; only value text, casts (to and from `VARCHAR` only) and
   the Parquet reader know the encoding. A list type (`SqlType.list`, a pointer to the
   element type) is interned in the `Database`'s `types.ListTypes`
   (through `Env.lists` into `parquet.File.open`), since a footer is
   decoded in the statement's arena and the `Result` keeps its column
   types. The parser reads `[` in prefix position (and `ARRAY` right
   before `[`) as a call of `list_value`, and `[` after an operand
   (power 13, above `::`) as `list_extract(l, i)` or `list_slice(l, a,
   b)` (a lone `:` is the `colon` token; a missing bound is `1` or `-1`);
   `[]` after a type name counts `TypeName.list_depth`. List types combine
   through `registry.commonType` (`Binder.commonType`), which interns a
   new list type when the common element type is neither side's; `[]` is
   `NULL[]`. A quoted literal next to a list is checked with
   `value.checkListText` and stays a `cast` of a `VARCHAR` constant
   (the binder cannot build vectors); `eval.convertToList` converts text
   (`text.splitList`) and lists element by element. Lists compare, sort,
   hash and group through `types.value.order` (NULL elements equal and
   last, a prefix first); `Binder.refuseList` is left only for
   `concat` and `concat_ws`. `min`/`max` of lists and `array_agg` keep
   every row in `aggregate.Ordered` (`min`/`max` as an `ORDER BY` of the
   argument), and the window runs them on the per-row path for sliding
   frames. The list functions (`list-functions`) are one
   `bound.Function` per behaviour, aliases in the name tables; variants
   travel in `call.option` (`list_concat` 1: the strict `||`; `list_sort`
   bit 0 descending, bit 1 NULLs first, folded from constant words by
   `sortWord`; `list_aggregate` the tag of its `AggregateFunction`, typed
   as that aggregate). `||` of two lists (or a list and `NULL`) binds as
   strict `list_concat`. `eval.listFunction` runs them row by row
   (`types.value.order` never takes NULL: compare through
   `orderNullsLast`), `eval.listAggregate` through `aggregate.States`.
   A struct type (`SqlType.struct`, a pointer to a `StructType`: field
   names and types) is interned by `ListTypes.structOf`, which copies
   the names; `registry.structOf` falls back to the arena without a
   `ListTypes` (unit tests). Its vector holds one vector per field with
   the struct's slots (`Data.struct`); a `Value.struct` (`StructRef`) is
   a slot of them, so `set(get)` copies field by field. The tokenizer has
   `{`, `}` and `:=`; `{key: value}` parses as a call of `struct_pack`
   with `call.arg_names`, as `struct_pack(k := v)` does (named arguments
   anywhere else are a `binding` error), and `ROW(...)` names its fields
   `f1`, `f2`, .... `.name` after an operand (`Parser.fieldName` takes
   reserved words, `q.inner`) is an `ast.Expr.field`; a column reference
   takes four parts, more are fields. `Binder.columnOrField` tries the
   whole reference as a column, then shorter prefixes with the rest as
   fields (the first error stands when nothing resolves); `fieldOf` binds
   `struct_extract(s, <index constant>)`, as do `s['a']` (a `list_extract`
   on a struct) and `struct_extract(s, 'a')`. `STRUCT(name type, ...)`
   type names come through `TypeName.fields` (`Binder.structType`); casts
   go through `eval.convertToStruct` (by field name; text by
   `value.structFields`). A Parquet group without annotation maps through
   `metadata.structField` to a `Column.Supported` with `fields` (one per
   field, recursively; leaves carry `max_def`), read by
   `scan.StructLeaves` (one `ColumnReader` per leaf, `File.leafRange`),
   NULL where the first leaf's definition level is below `struct_def`.
   The log, checkpoints (as a `binary` chunk, like lists) and the catalog
   file (`catalog_file.parseStruct`) keep struct columns.
   A map type (`SqlType.map`, a pointer to a `MapType`: key, value and
   the interned entry type `STRUCT(key K, value V)`) is interned by
   `ListTypes.mapOf`; its layout is a list of entry structs
   (`SqlType.elementType()` gives a list's element or a map's entry, so
   list vectors, `order`, hashing and the log encoding serve maps). The
   parser reads `MAP {k: v, ...}` (the name `map` right before `{`) as a
   call of `map` with a `list_value` of the keys and one of the values,
   and `MAP(K, V)` as `TypeName.map_types`. `Binder.mapCall` binds the
   map functions (table entries after the struct ones); `m[k]` (a
   `list_extract` on a map) and `map_contains` go through `mapLookup`,
   which combines the key with the map's key type and casts the map when
   its keys must widen. `eval.buildMap` builds every map (construction,
   casts through `convertToMap`) and fails on NULL or repeated keys
   (`execution`); lookups are linear. A Parquet `MAP` group of a primitive
   key and value maps through `metadata.mapColumn` (`fields`: the key and
   the value leaf, each with a list shape) and is read by
   `scan.mapVector`, both leaves through `readLists`. The catalog file
   parses `MAP(K, V)` (`catalog_file.parseMap`); the log tags maps 19.
   An array type (`SqlType.array`, a pointer to an `ArrayType`: element
   and size, 1 to 100,000) is interned by `ListTypes.arrayOf` and has the
   list layout; every non-NULL value holds exactly `size` elements, which
   `eval.convertToList` (casts and assignment from lists and list text)
   and `checkListText` enforce, and the log decoder checks. Type names
   carry their `[]`/`[n]` suffixes in order (`TypeName.suffixes`, null
   for `[]`); `VECTOR(n)` is `REAL[n]` (`Binder.typeOf`). Arrays combine
   with arrays of their size to an array, with anything list-like to a
   list (`SqlType.isListLike`); `Binder.listArgument` casts an array to
   its list, so every list function, `[i]`, slices and `unnest` take
   arrays. `array_value` binds as `list_value` with an array type. The
   distance functions bind as `vector_distance` (`option` a
   `bound.VectorMetric`), both arguments cast to `REAL[n]` or `DOUBLE[n]`;
   `eval.vectorSums` reads the child vectors' `f32`/`f64` storage
   (`vector.listChild`) eight lanes at a time.
   `DATE`, `TIME` and `TIMESTAMP` reuse the `i32`/`i64` layouts (days,
   microseconds), so they compare, sort, hash and join as integers; an
   `INTERVAL` (`types/interval.zig`: months, days, microseconds) has its
   own layout, compared, sorted and hashed by its length
   (`interval.normalized`, a month as 30 days), so `1 month` and `30
   days` group together. A typed literal (`DATE '...'`) is parsed as a
   cast of the string and folds to a constant; interval literals fold at
   bind time (`INTERVAL expr unit` is `expr × INTERVAL '1 unit'`). `+`, `-`,
   `*`, `/` with a date, time or interval operand become a `temporal`
   node (`bound.TemporalOp`, operands in a normal order, a `DATE` cast to
   `TIMESTAMP` where the result is one); a quoted literal next to such an
   operand of `+`/`-` is an `INTERVAL` (`arithContext`). `date_part`
   (`EXTRACT` is parsed as a call of it) and `date_trunc` resolve their
   field into `call.option` (`types.datetime.Field`); every rewrite of a
   `call` keeps it. `date_diff` puts its unit there too
   (`Binder.dateLibraryCall`, which also binds `age`, `last_day`,
   `dayname`, `monthname`, `to_timestamp` and `make_interval`; a `DATE`
   becomes a `TIMESTAMP`, one-argument `age` gets the `current_date`
   constant); `date_add` binds as `+` and `epoch(x)` as `date_part('epoch',
   x)`. Calendar math (`age`, `unitDifference`) and date/time text live in
   `types/datetime.zig`.
   `BETWEEN` becomes `>= AND <=`; `IN` an `in_list` with one comparison
   type (or an `OR` chain of `=`). The parser reads `IS [NOT]
   TRUE/FALSE/UNKNOWN` into `ast.Expr.is_null` with its `test` field
   (`unknown` is a word only after `IS [NOT]`); `Binder.booleanTest`
   requires a `BOOLEAN` operand and binds them as nodes the engine has:
   `coalesce(x, false)` (`IS TRUE`), `coalesce(NOT x, false)` (`IS
   FALSE`), `coalesce(x, true)` (`IS NOT FALSE`), `coalesce(NOT x, true)`
   (`IS NOT TRUE`), and `is_null` for `IS [NOT] UNKNOWN`, so no bound
   `is_null` carries a test. `ORDER BY` keys become column indexes
   into the projections: a key that is no output column is appended as a
   hidden projection (`bound.Query.hidden`). `LIMIT` and `OFFSET` stay
   constant `BIGINT` expressions, evaluated once when the query starts.
   Aggregate calls are bound to placeholders (`aggregate: index`) into the
   level's list (identical calls once); `Binder.agg` says where they may
   appear (collected in the select list, `HAVING` and `ORDER BY`; refused
   with the clause's name elsewhere; `nested` inside an aggregate's
   argument). A level with `GROUP BY`, `HAVING` or an aggregate is
   grouped: `bound.Query.aggregation` holds the keys and aggregate calls
   (over the source's columns), and the projections and `having` are
   rewritten onto the grouped row (keys, then aggregate results): a part
   equal to a key (`sameExpr`) becomes a key column, a placeholder its
   result column, any other input column is the "must appear in GROUP BY"
   error. `Binder.groupBy` binds each key of the `GROUP BY` elements once
   (`groupKey`) and expands the elements into `Aggregation.sets` (sorted
   key indexes; the elements combined by cross product; at most 4096,
   counted before anything is expanded); keys and lists alone leave
   `sets` empty, a plain `GROUP BY`. A key belongs to a select-list item
   (`GroupKey.item`: the one its position or alias names, else the first
   visible projection `sameExpr` to it), and keys are one when their
   items are, or, without an item, when they are `sameExpr`; so `g AS
   a1, g AS a2` gives two keys. With sets, `Grouping.item_keys` maps each
   visible projection to its own key, which the projection becomes in
   the grouped rewrite; without sets, equal keys are merged again and
   `item_keys` is empty. In a set's rows the keys outside it are NULL.
   Any other part equal to several keys becomes `coalesce` of their
   columns in `grouped` (the value while any of them is in the set), and
   `orderBy` does not match an expression key to an item-key projection
   (except under `DISTINCT`), so it goes through `grouped` too.
   `grouping(...)` is the stateless aggregate `AggregateFunction.grouping`,
   collected and placed like any aggregate; `checkGrouping` requires a
   `GROUP BY` and keys as its arguments; an argument's bit is 1 only when
   none of the keys equal to it is in the set. An aggregate's `FILTER` is
   `AggregateCall.filter`, bound with `agg` and `win` forbidden as
   `FILTER`, part of the call's identity (`AggregateCall.same`), and counted
   by `aggregateLevel` like the arguments; a window aggregate takes it as
   its last argument (`WindowCall.args`). `GROUP BY ALL` takes the visible
   projections with a source column and no aggregate or window as keys
   (none: no `GROUP BY`); `ORDER BY ALL` becomes one sort key per output
   column (`OrderClause`). A star expands through `expandStar`: its
   columns (`StarColumn`, an outer star's from `outerStarColumns`), each
   `EXCLUDE`/`REPLACE` name matched by `starMatches` (a qualified name
   only that table's columns; otherwise every column of that name, exact
   spelling first), excluded ones skipped, replaced ones bound as select
   items named after the column (no alias); a select list left empty is
   a `binding` error. `DISTINCT ON` keys are bound after `ORDER BY` by the
   same `keyColumn` (position, output name, or expression matched by
   `sameExpr` or appended as a hidden projection) into
   `bound.Query.distinct_on`. `QUALIFY` is bound after `HAVING` against
   the alias scope with aggregates and window calls collected, into
   `bound.Query.qualify`; a level without any window call fails after
   `ORDER BY`. It is rewritten by `grouped` and by `assembleWindow` (its
   `extra` expressions) like the projections, so it is over the window's
   row; decorrelation maps it with the projections and puts the domain
   columns first in `distinct_on` (keeping the sort and hidden keys a
   `DISTINCT ON` needs).
   A call with `OVER` (`Binder.windowCall`) is bound like an aggregate,
   to a placeholder (`window: index`) into the level's list of pending
   window calls (identical calls once); `Binder.win` says where they may
   appear (collected in a `SELECT`'s select list, `QUALIFY` and `ORDER BY`; refused
   with the clause's name elsewhere; `in_aggregate` inside an aggregate's
   argument, `nested` inside a window call). An aggregate with `OVER`
   goes through `aggregateSignature` but is not collected, so it does not
   group the level; aggregates in its arguments or keys are the level's
   (`sum(sum(x)) OVER ()`). A bare name in `PARTITION BY` or the window's
   `ORDER BY` is an input column, else an alias bound so far
   (`Binder.win_aliases`). After the grouped rewrite (which also rewrites
   the calls' parts), `assembleWindow` builds `bound.Window`: `inputs`
   (expressions over the level row, each once: the calls' arguments and
   keys, then the level columns the projections use) and the calls over
   input indexes; the projections are rewritten over `inputs` ++ one
   result column per call (`decorrelate.mapExpr` with `window_base`).
   Every `SELECT` resolves its `WINDOW` definitions first
   (`namedWindows`, each merged onto the one it builds on by
   `resolveOver` with PostgreSQL's rules) into `Binder.windows`, which
   only that `SELECT`'s calls see; after its `ORDER BY` every definition
   is bound once more for its errors (grouped check included) and
   dropped. `windowFrame` gives each call a `bound.Frame` (the default
   `RANGE UNBOUNDED PRECEDING .. CURRENT ROW` without a frame clause, and
   always for functions that ignore frames); offsets are constant
   expressions bound like `LIMIT` values (`constantExpr`): `ROWS`/`GROUPS`
   ones cast to `BIGINT`, `RANGE` ones to `range_type` (`DOUBLE`, or
   `DECIMAL(38,s)` with the larger scale of key and offset). Calls that
   differ in frame or `IGNORE NULLS` are different calls; they still
   share a specification (one sort) at execution.
   A `FROM` list (`Binder.fromList`) is bound item by item and combined
   left to right as cross joins; a join becomes a `bound.Join` source whose
   inputs are query levels with identity projections. Its output row is
   the left columns, the right columns, then the merged `USING` columns;
   the scope (`ScopeColumn.index` into that row) lists them in `*` order,
   and a side's `USING` column is `merged_away` (found only qualified). A
   join condition after a comma sees the earlier items as a fallback
   scope: a reference rebinds the item with them cross-joined to its
   leftmost table (`Binder.lateral`). After `WHERE` is bound,
   `plan/joins.zig` pushes its conjuncts (and the one-sided ones of `ON`)
   into the inputs or an inner join's condition where no result changes
   (never into a NULL-supplying side), splits each condition into key
   pairs (`=` across the sides) and a residual, and sets the `read` flags
   of Parquet inputs. A two-sided `OR` conjunct is taken apart first
   (`joins.splitOr`): conjuncts every branch shares (`bound.sameExpr`)
   are distributed on their own (`(a AND b) OR (a AND c)` as `a AND (b OR
   c)`, `a OR (a AND c)` as `a`), and the `OR` of each branch's conjuncts
   over one input only, if every branch has some, is pushed into that
   input where a one-sided conjunct could be (dropped elsewhere); the
   rest of the `OR` stays where it was.
   `WITH` (`Binder.withClause`) binds each CTE in order onto the stack
   `Binder.ctes` (each sees only those before it) and pops them when its
   query ends; every CTE is bound, also an unused one. A table name looks
   the stack up innermost first and becomes a `.cte` source; references
   are counted, and when the query ends a CTE is `materialize`d if its
   hint says so or, without one, if it is used more than once. Under
   `WITH RECURSIVE` (`recursiveCte`) the entry is pushed before its body
   is bound, with a `CteState` that says what a reference does:
   `wrong_form` (no `UNION [ALL]`) and `clause` (`ORDER BY`/`LIMIT`/
   `OFFSET`/`FETCH` on the whole) are errors, as is `starting` (the left
   operand and the body's own `WITH`); while the right operand is bound
   (`working`) a reference is a `.working` source of the CTE's slot,
   counted in `working_refs`, not `uses`. Without such a reference the
   body is an ordinary `UNION` (`combineSetOperation`); otherwise the
   CTE's query is a level over a `.recursive` source (`bound.Recursive`:
   both parts, `all`, the slot, and the CTE-slot and kept-build ranges
   bound inside the recursive part). Its column types are the left
   operand's (a quoted literal `VARCHAR`, a decimal `DECIMAL(38,s)`); the
   right operand's values convert by `recursiveConversion` (same type,
   NULL, a fitting literal, integer to integer or decimal, decimal to a
   scale not smaller, `REAL` to `DOUBLE`), anything else is a `type`
   error with a `CAST` hint. A correlated body fails (`binding`). While
   a recursive part is bound its slot is on `open_recursions`, and
   `subqueryQuery` refuses a subquery that `readsWorking` (through `.cte`
   bodies too). A
   subquery in an expression (`Binder.subqueryQuery`) is bound as a query
   of its own, with the agg, alias and join state saved and reset, under
   a `Frame` on `Binder.frames`: the scope around it, that level's
   aggregate state and the subquery's parameters. A derived table in
   `FROM` gets a frame too: a `lateral` one (it may reference the items
   before it, as the left side of its join or, before the comma item is
   rebound, as a fallback) or a `derived` one, where such a reference is
   the "without LATERAL" error. A name not found in its own scope is
   looked up through the frames from the inside out (`outerReference`):
   found in frame `k`, it becomes a parameter of frame `k` (a column over
   that frame's row) and is passed in as `.param j` through every
   subquery or LATERAL frame inside it (`chain`), so each level sees only
   parameters of the level around it. An aggregate call whose arguments
   reference only outer columns is bound in the innermost frame they
   reference and passed in the same way (`outerAggregate`); `LIMIT` and
   `OFFSET` refuse outer references (`limit_floor`); `grouped()` refuses a
   parameter that is not a key ("ungrouped"). A CTE body with parameters
   referenced from a deeper frame is copied with its parameters passed in
   (`cteReference`, `decorrelate.remap`). The subquery becomes a
   `.subquery` node (an index into `Plan.subqueries`, the operand of
   `IN`/`ANY`/`ALL`, and its `params` over the evaluating row); for those,
   the operand and the column are typed as by `compare`, a cast level
   wraps the subquery when the column needs converting, `= ANY` binds as
   `IN` and `<> ALL` as `NOT IN`. A subquery with the same text, kind,
   column type, CTEs in scope and parameters as an earlier one reuses its
   entry, so `GROUP BY` matches it and it runs once (per tuple). The
   expression walkers see the node's operand and parameters.
   A set operation (`Binder.setOperation`) binds each operand as a query
   of its own (`setOperand`: a plain `SELECT` operand binds with
   `keep_untyped`, which `select` reads and clears at once, so only its
   own select list keeps untyped literals, and not when it groups); `BY
   NAME` (`matchByName`) rearranges both operands' projections into the
   result columns (left names, then the right operand's others; a
   missing column is a NULL constant; an operand with `ORDER BY` gets a
   level around it first); then each column pair is unified as `VALUES`
   columns are (`unify`, `UNION column "a"`) and both operands'
   projections are coerced. The result is a level over a
   `.set_operation` source (`resultLevel`): identity projections, the
   left operand's names, `distinct` unless `ALL`, and `ORDER BY` over the
   output columns only (every name is checked first, so outer
   references and operand columns get the "can only use its output
   columns" message; aggregates and window calls are forbidden). `UNION`
   in a bound plan always runs as `UNION ALL` plus the level's distinct.
   A parenthesized query under `ORDER BY`, `LIMIT` or `OFFSET` gets the
   same kind of level over a `.query` source. Decorrelation rewrites
   both operands over the domain (an uncorrelated one as `domain ×
   operand`), so rows compare with their domain columns.
   A subquery or LATERAL input with parameters is rewritten by
   `plan/decorrelate.zig` into a query over a domain slot (`.domain`
   source: the distinct parameter tuples), whose output starts with the
   domain columns: an uncorrelated source becomes `domain ⋈ source` (its
   build side kept, `WHERE` pushed into it), an ungrouped aggregation
   `domain LEFT JOIN source` with the domain as keys and a `mask` column
   (so `count(*)` is 0 without matches; also a level with an empty
   grouping set, where the domain keys join every set and `mask_keys`
   keeps masked rows out of the sets with keys of their own), correlated
   derived tables, CTE
   bodies, `VALUES` and joins are rewritten recursively (null-safe domain
   keys), and `LIMIT` counts per domain row (`limit_groups`). A level
   with a window gets the domain columns as its first window inputs and
   the first partition keys of every call, so each domain row has its own
   partitions. A LATERAL
   input becomes the right side of a join with `lateral` set, whose first
   `null_safe` left keys are its parameters. A LATERAL derived table with
   no `FROM` item before it gets a derived frame instead (`tableRef`:
   `before`), so its outer references go to the frames further out.
   Table functions in `FROM` (`unnest`, `generate_series`, `range`;
   `tableFunction`) bind as a level over a `.generate` source
   (`Binder.generateLevel`, `bound.Generate`), their arguments bound under
   a lateral frame when items come before them (implicitly LATERAL),
   series arguments typed by `seriesType` (`BIGINT`, `TIMESTAMP`,
   `TIMESTAMPTZ`; one argument means `(0, stop)`); with parameters the
   level is decorrelated like a LATERAL subquery, and
   `decorrelate.generateSource` sets `Generate.domain`. The parser reads
   `WITH ORDINALITY` after a function (`with` only before `ordinality`)
   and skips `LATERAL` before `name(`. A select-list `unnest(l)` is a call
   of `Function.unnest` numbered by `option`, allowed only where
   `Binder.srf` collects (the select list's items; not inside aggregate or
   window arguments, nor another `unnest`); after the grouped and window
   rewrites `assembleUnnest` builds `bound.Unnest` (the lists, then the
   level columns the projections use) and rewrites the projections onto
   the expanded row (`Map.unnest`). `typeof(unnest(...))` keeps the call
   (`coalesce` of the name and a cast) so the row still repeats.
4. `exec/pipeline.zig` runs the bound plan as a push pipeline: a source
   (`VALUES`, one empty row, or the Parquet scan in `exec/scan.zig`) pushes
   batches of at most 2,048 rows through each query level's operators,
   filter (selection vector) → projection → distinct (`exec/distinct.zig`)
   → sort (`exec/sort.zig`) → offset/limit, into a sink; derived tables add
   their operators to the same pipeline. A join source
   (`exec/join.zig`) first runs its right input into the build side (rows
   copied into chunks, keys in a `hash.GroupTable` with `heads`/`next`
   chains; NULL keys kept only for right and full joins), then pushes its
   left input through the probe side: candidate pairs in buffers of
   `batch_size` (all pairs without keys: nested loop), residual, merged
   columns, then unmatched probe rows (left/full); `finish` emits the
   unmatched build rows (right/full). An empty build side skips the probe
   input of inner, right and cross joins. A join with `keep_build` takes
   its build side (`join.Build`) from the runner, filled by the first
   run only; the first `null_safe` key pairs match NULL with NULL. A
   LATERAL join (`runLateral`) runs its right input again for every left
   batch, into a fresh build side, with the batch's distinct parameter
   tuples as the domain. Build chains append (`tails`), so a key's build
   rows come out in input order (a lateral `unnest` keeps element order).
   A `.generate` source (`exec/generate.zig`, `push`) evaluates its
   arguments once (or over its domain batch) and builds output batches
   in an arena reset after each push. A level with `unnest` projects
   `Unnest.inputs` in its last stage, then `generate.Expand` repeats each
   row for its longest list, then a final stage evaluates the
   projections. A `.set_operation` source
   (`runSetOperation`): `UNION` runs the left operand into the level,
   then the right one unless a `stop` came back (`StopWatch`);
   `INTERSECT` and `EXCEPT` run the right operand into the build side of
   `exec/setop.zig` (a `hash.GroupTable` over all columns, a count per
   distinct row), then push the left one through its probe, which keeps
   a row by its count and counts down for `ALL`; an empty build side
   skips the left operand of `INTERSECT`. Distinct hashes only a level's
   output columns (its key types); hidden sort keys come with the first
   row of each group. `DISTINCT ON` is a `Distinct` over its key columns
   that passes on only the output columns (`Distinct.initOn`): in
   distinct's place without `ORDER BY`, else after a full sort (no top-N)
   that passes on every projection, so the first row per key in `ORDER
   BY` order survives. `QUALIFY` is the filter of the stage after the
   window (`post`). A grouped level pushes into hash
   aggregation (`exec/aggregate.zig`) instead, which runs the `WHERE`
   itself and keeps one `SetState` (group table and `States`) per
   grouping set, all filled on the same pass (keys and arguments
   evaluated once); `States.update` takes a call's `FILTER` as a trailing
   vector and drops the rows where it is not true (so window aggregates
   get it too), and a `grouping` call has no state; the variances and
   standard deviations share one `Moments` state (count, mean, `m2`:
   Welford's update, Chan's merge, over `DOUBLE`), and `bool_and`/`bool_or`
   are the minimum and maximum of booleans (`wanted` gives the direction). An
   aggregate's `ORDER BY` keys are arguments (`AggregateCall.order_by`
   indexes `args`, keys not among them appended by `Binder.withOrder`;
   only `string_agg` keeps them), and `AggregateCall.required` says which
   leading arguments drop a row when NULL. `string_agg` without keys
   appends to one string per group (`Concat`); with keys, and for
   `percentile_cont`/`percentile_disc`/`median` (`percentileSignature`:
   `args` are the value and the constant fraction), `Ordered` keeps every
   row and sorts them by group, keys and arrival at the first `finalize`.
   The window runs `string_agg` over sliding frames on the per-row path
   (as `DISTINCT`), since tree nodes and rows are fed out of order.
   Its `finish` pushes
   one row per group, set by set (keys outside the set NULL, `grouping()`
   a constant per set), into a stage of `HAVING` and projection, followed
   by the rest of the level. A level with a
   window (`exec/window.zig`) runs two stages: filter (or `HAVING`) and the
   projection of `Window.inputs` into the window, whose `finish` pushes
   every row with its results into the stage of the projections. The
   window copies its rows into chunks; per specification (calls with the
   same partition and order keys) it sorts row positions, finds partition
   and peer boundaries (and each row's peer group, `group_of`), and fills
   one result column per call. Frame offsets are evaluated once, before
   any call (NULL, negative and NaN are `execution` errors). For a call
   over a frame, `computeBounds` gives every sorted row its `[start, end)`
   (`ROWS` and `GROUPS` by arithmetic, `RANGE` offsets with one forward
   pointer per bound over keys in `range_type`; NULL keys get their peer
   group, sums beyond `i128` reach every row in that direction), and an
   exclusion cuts it into at most three pieces. `first_value`,
   `last_value` and `nth_value` read the pieces (with `IGNORE NULLS`
   through a prefix count of non-NULL rows, as `lag`/`lead` do).
   Aggregates use `aggregate.States` (hash aggregation's per-group
   states, split out of `Aggregate`) on one of four paths: whole
   partitions (one `finalize` each); a growing frame (start `UNBOUNDED
   PRECEDING`, no exclusion: rows added as the end moves, `finalize` per
   distinct end, never resetting a state, so an extension's `finalize`
   must not change it); any other frame through a segment tree (fanout
   16, built over all sorted rows with `update` for level 1 and
   `States.combine` above), whose pieces feed a fresh state per output
   row, ragged ends as rows and whole nodes by `combine`, batched per
   output batch; and for `DISTINCT` over such frames, every row of every
   frame again (O(n × frame)). Aggregation, the window and sort
   are the breakers: the sort copies every row it gets (top-N with a
   `LIMIT`: only `limit + offset` rows in a heap), and when the source has
   ended, `finish` pushes the sorted rows on without the hidden keys. Every push returns a `Flow`;
   `stop` (from a reached `LIMIT`) travels upstream and ends the source.
   Sort, distinct, the join's build side, the window and aggregation (groups, per-aggregate states, the
   tables of `DISTINCT` aggregates, extension states) hold their rows in
   the session's accounting allocator until the level is done; distinct
   and aggregation share `hash.GroupTable`. The scan opens one file at a time; per file and per row
   group, `exec/prune.zig` first checks the query's filter against the
   footer's statistics (and the file's constants: partition values,
   `filename`) and skips what cannot match. It
   then reads the byte ranges of the used column chunks (`fs.File.readAt`),
   decodes them into the table's types (widening `INTEGER` and decimals),
   and frees the chunk buffers after the row group. A list column
   (`Column.Supported.list`, a `metadata.ListShape`: per nesting level the
   definition level of a present list, the leaf's maximum) is read by
   `ColumnReader.readLists` into `parquet.Lists` (per level offsets,
   sizes and validity, then the leaf values), which `scan.listVector`
   wraps as nested list vectors without copying. List vectors
   (`vector.List`: offsets and sizes per row, a `Child` vector that grows
   by doubling in the allocator of the rows set) are shared by
   `eval.gather`; `Vector.set` of a `Value.list` copies the elements, so
   breakers (`sort.copyRows`, join build sides, window chunks) and the
   result sink copy lists through `set(get)`, and `vector.ownValue` keeps
   a value (scalar subquery results) beyond a push.
5. `exec/eval.zig` evaluates expressions per batch: typed loops for
   arithmetic and comparisons, row by row through `types/value.zig` for
   casts and functions; `CASE` and `coalesce` evaluate a branch only on the
   rows that reach it. `LIKE`/`ILIKE` is parsed as an `ast.like` node (at
   `BETWEEN`'s power, `ESCAPE` optional) and bound as a call of `like`
   or `ilike` with three `VARCHAR` arguments (the escape `'\'` when there
   is no `ESCAPE`), under `not` for `NOT LIKE`, so every plan walker
   treats it as a call; a constant pattern is compiled once per batch
   (`types/like.zig`: segments split at `%`, leftmost placement, no
   backtracking), others per row. The special call forms
   (`substring(s FROM a FOR n)`, `position(x IN s)`, `trim(LEADING c FROM
   s)`, `overlay(s PLACING r FROM a FOR n)`) are rewritten into ordinary
   calls by the parser (`substring`, `strpos`, `btrim`/`ltrim`/`rtrim`,
   `overlay`); `left(` and `right(` are calls in an expression's prefix
   position, join keywords elsewhere. String functions are checked by the
   signature table in `Binder.call` (`text`, `int` cast to `BIGINT`,
   `any`) and run in `types/strings.zig`; results that are part of an
   argument (`substring`, `left`, `trim`, `split_part`, ...) are slices of
   it, valid as long as the batch (sinks copy). Positions count code
   points; `types/utf8.zig` steps through invalid UTF-8 one byte per
   character. `upper`, `lower`, `ILIKE` and `initcap` use Unicode simple
   case mapping (`types/case.zig` over the generated
   `types/unicode_case.zig`, `zig build unicode`). The math functions bind
   in `Binder.call`: `abs`, `sign` and the rounding functions through
   `roundingCall` (integers become `BIGINT`, `REAL` `DOUBLE`; a decimal's
   result scale comes from a constant number of places, `constantInt`
   also folding `-2`), the others with `DOUBLE` arguments; `pi()` folds,
   `mod` binds as `%` and `log(x)` as `log10`. `exec/eval.zig` rounds
   decimals with `decimal.roundScaled` (half away from zero, as doubles
   by `roundDouble`) and checks the `DOUBLE` functions' domains per row
   (`checkDomain`; a non-finite result from finite arguments fails),
   naming the function as the call spells it (`calledName`).
   `greatest`/`least` fold the arguments with the comparison kernel.
   `~`, `~*`, `!~`, `!~*` (tokens of their own, parsed at `||`'s power)
   and `SIMILAR TO` (read only before `TO`) are `ast.like` nodes with a
   `LikeKind`; `likeExpr` binds the operators as `regexp_like(s, p,
   '' | 'i')` and `SIMILAR TO` as `similar_to(s, p, escape)`.
   `eval.regexCall` runs every regex function: a `RegexCache` keeps the
   previous row's compiled pattern (`types/regex.zig`: parser, compiler,
   Pike VM with capture slots, `similarToRegex`) and its `Matcher`
   (thread lists, reused per row), so a constant pattern compiles once
   per batch. Searches continue after an empty match one character later
   (`nextSearch`); results are slices of the input. `IN` lists compare item by item, or, for more than
   16 constant items, probe a hash set (`exec/hash.zig`, built per batch).
6. Subqueries and CTEs (`exec/subquery.zig`): `pipeline.run` creates a
   `subquery.Runner` per statement and passes it, with the allocator,
   text and diagnostic, as `pipeline.Exec` to every query it runs.
   `eval.Context.subqueries` reaches it (a function pointer: `eval`
   cannot import the pipeline). A subquery node with rows to compute
   asks the runner for its result, which runs the subquery's plan with
   `pipeline.runQuery` into a collector inside the current push: a
   scalar value (an error at a second row), an `EXISTS` flag (stops at
   the first row), or a set for `IN`/`ANY`/`ALL` (distinct non-NULL
   values in a `hash.GroupTable`, whether a NULL came, the row count,
   min and max), then keeps it for the rest of the statement. With no
   rows the node never asks, so a subquery that no row reaches never
   runs. `eval.decide` applies the three-valued rules per row. A node
   with parameters evaluates them on its rows and asks the runner for
   their entries (`correlatedEntries`): the runner keeps a
   `hash.GroupTable` of tuples per correlated subquery; the new tuples of
   a batch become the domain of one run of the decorrelated query, whose
   rows a collector files under their tuple's entry (a value, a row
   count, a set summary, and the (entry, value) pairs for `IN`). Entries
   last for the statement, so a repeated tuple runs nothing. A `.cte`
   source runs the CTE's query in place when it is inlined; a
   materialized one copies all its rows into the runner on first use
   (ignoring `stop`) and pushes them to each reference, from an arena per
   slot. A `.recursive` source runs `runRecursive` (`exec/pipeline.zig`):
   the starting part once into `Rounds` (behind a `Distinct` over all
   columns for `UNION`), which copies every batch it passes on into the
   next run's arena (two alternating arenas); then, while the last run
   added rows and nobody said `stop`, the runner's `working` table of the
   CTE's slot is set to them (`setWorking`, restored afterwards), the
   slot ranges are reset (`resetSlots`: CTE buffers and kept build sides
   bound inside the recursive part), and the recursive part runs with an
   `Exec` whose `gpa` is an arena reset per run. A `.working` source
   pushes the working table. Before run `Env.recursion_limit + 1`
   (1,000,000; unit tests lower it) it fails with `execution`.
7. The session's result sink copies batches into the `Result`'s arena; the
   statement's arena is freed.
8. `SET`, `SHOW` and `RESET` are not bound (nor is `LOAD`, below): `session/settings.zig`
   runs them. It describes every setting once (`Setting`: name, scope
   `session`/`global`/`bootstrap`, description, `parseText`, shown by
   `View.value`; names case-insensitive; `SET` takes a string literal,
   an integer for sizes, or `DEFAULT`, `LOCAL` for `SET TIME ZONE`; a
   list setting (`Setting.isList`, `Value.paths`, change `file-access`)
   a list literal of strings, which the parser made a `list_value` call,
   or one string, shown and saved as list text (`settings.listText`,
   read back through `types.text.splitList`)). The database keeps its
   own copies of path values (`Database.putOwned`, `OwnedValues`).
   A session's value is `Session.settings` (its own, optionals), else
   `Database.globals` (`SET GLOBAL`), else `Database.defaults`
   (`settings.View` combines them; `Session.timeZone()`). `settings.set`
   and `reset` change the session's own value at once and return a
   `GlobalChange` for `SET GLOBAL`/`RESET GLOBAL`, which
   `Database.changeGlobal` first saves through the main data directory
   (`Directory.saveSetting`: a log record of the change `setting`, tag 8,
   then `Directory.saved`, `storage/saved.zig`; checkpoints write the
   pairs into the catalog file's `settings`) and then puts into
   `globals`; `openDirectory` parses the saved pairs back (an invalid one
   is skipped). Sizes (`parseSize`, `formatSize`) are shown as DuckDB
   does (`16.0 MiB`). `SHOW` returns one row of `name`, `value`; `SHOW
   ALL` queries `information_schema.settings`, whose rows `Held.own` (the
   session's settings) gives `introspection.build`. The config file
   (`session/config.zig`, change `config-file`) is read by
   `Database.loadConfig` before `openDirectory`: `types/toml.zig` parses
   it line by line into entries (dotted key parts, value, line; only an
   array reads on into the next lines, `Parser.arraySpace`), each
   key's joined path is looked up with `settings.find`, and values go
   through `settings.parseText` as `SET`'s do, into `Database.file` (a
   `Globals`, the level between `globals` and `defaults` in
   `settings.View`); every error is prefixed `<path>:<line>:`. The CLI
   (`cli/run.zig`, `open`) reads a named file first and takes its
   `data_dir` (`config_data_dir`, relative to the file) when neither
   `--data-dir` nor `SCRATCHDB_DATA_DIR` gave one, else
   `<data-dir>/scratchdb.toml` if it exists (origin `data_dir`, which
   refuses `data_dir`); `storage.Directory`'s check for a new directory
   ignores `scratchdb.toml`. Before binding a query, `runStatement` reads the real
   clock once (`std.Io.Clock.real`, microseconds) and takes the session's
   zone; `binder.Env` gets `time_zone`, `zones` (the `Database`'s
   `types.Zones`), `now` and a `settings` callback (`current_setting`),
   `pipeline.Env` the zone and zones, every `eval.Context` (also those of
   aggregation, joins and windows) a `timezone.Context`, and the `Result`
   its `time_zone` for output. The clock words (`current_timestamp`,
   `localtimestamp`, `current_date`: names that are no column, checked
   last in `columnRef`), `now()` and `current_setting` fold to constants;
   `current_setting` in the setting's type (`Setting.sqlKind`,
   `View.typed`, passed as `binder.Env.SettingValue`; change
   `typed-current-setting`): a `VARCHAR` or `BIGINT` constant, or a list
   setting as `list_value` of `VARCHAR` constants (`[]` as a cast of
   `'[]'`, since `list_value()` is `NULL[]`).
   `TIMESTAMP WITH TIME ZONE` (`SqlType.timestamptz`) is UTC microseconds
   in an `i64`, so compare, sort, hash and join need nothing new; every
   conversion between it and `DATE`/`TIMESTAMP`/`TIME` is an explicit
   `cast` node (also for common types), folded with `b.env.tz()` or run
   per row by `eval.castInZone` with a `timezone.Cursor`; value text,
   `value.convert` and `value.toText` take the zone. `AT TIME ZONE` and
   `timezone()` bind to `.at_time_zone`, `make_timestamptz` to its own
   function; a constant zone is resolved into `call.zone` at bind time
   (unknown: `execution`), otherwise looked up per batch (`ZoneMap`).
   `tstz ± interval` (`tstz_add`/`tstz_sub`) and `RANGE` bounds over
   `TIMESTAMPTZ` keys go through `timezone.addInterval` (months and days on
   the local calendar); `tstz - tstz` is `ts_diff` on UTC values.
   `types.Zones.lookup` resolves `UTC`/`Z`/ISO offsets without files, then
   validates the name and reads `<zoneinfo>/<name>`, matching each path
   component exactly or, if there is exactly one, case-insensitively; the
   rules are cached for the database's life.
9. `LOAD '<path>'` is not bound: `session/extensions.zig` opens the file
   with `dlopen`, compares its `scratchdb_extension_build_id` with ours,
   then calls its `scratchdb_extension_init` with the host table;
   registrations are validated as they arrive and added to the
   `Database`'s registry (`plan/functions.zig`) only if the whole init
   succeeded. The binder looks up function names there after the built-in
   ones; `exec/external.zig` calls an extension function per batch with its
   arguments as Arrow `Utf8View` arrays and checks and copies the result.
   An extension aggregate (`register_aggregate`) has a fixed-size state per
   group, kept by `exec/aggregate.zig` in one aligned buffer: `update` once
   per batch with a state pointer per row (rows with a NULL argument
   dropped first unless it set `receive_nulls`), `finalize` per output
   batch, `destroy` for every state when the level ends, also after errors.
   Its required `combine` (a null pointer fails `LOAD`) merges states for
   window aggregates over sliding frames (the segment tree); it must leave
   its sources unchanged.
   During aggregate calls the host's `alloc` serves the database's
   allocator (states own memory across calls); during scalar calls, the
   batch arena. Errors fill a `types.Diagnostic` (category,
   message, hint) and return `error.Sql`; the session turns it into a
   `Failure`.
10. Tables (`exec/table.zig`): the catalog (`exec/catalog.zig`) is the
   one catalog `scratchdb`, a `Snapshot` (item 12): schemas (`public`
   first; it cannot be dropped), each with tables and views as `Entry`s
   in one namespace (names matched ASCII case-insensitively, spelling
   kept; `Schema.find` returns an `Entry`: a `TableEntry`, table and
   version, or a view). A `Table` (reference counted) has columns,
   defaults as SQL text and keys (`Key`: columns and a `hash.GroupTable`
   index of the newest committed keys); its rows are the `Version` its
   snapshot's entry lists, an immutable list of reference-counted
   `Segment`s of up to `batch_size` rows, each with its own arena.
   `runStatement` gives the binder `Env.tables` (a `find` callback over a
   `Held` list, taking a `binder.ObjectName` and returning a
   `binder.Lookup`: table, view, `missing`, `no_schema`, `no_catalog`): a
   name that is no CTE (only an unqualified name can be one) is looked up
   in the transaction's working snapshot and becomes a `.table` source
   with the table and version retained, released when the statement
   ends, so a statement reads every table as of its start; `pipeline` pushes each segment's
   `batch()` (its own vectors: never write into a pushed batch). `CREATE
   TABLE` (`Binder.bindCreateTable`: type names through the registry,
   column and key checks, each default bound once as a check; `... AS`:
   the query's columns, a `NULL` column as `VARCHAR`) and `INSERT`
   (`bindInsert`: the column list, then a plan whose projections are
   exactly the table's columns, each value through `assignConversion`
   (an explicit `cast` as `CAST` makes, an untyped literal adapted, else
   `type`), defaults parsed again from their text by `insertDefaults`)
   return plans that `exec/insert.zig`'s `Insert` runs: per batch `NOT
   NULL`, then each key (a `UNIQUE` key skips rows with a NULL): for a
   committed table `find` in its index, then `findOrInsert` into the
   transaction's private index of the key (`Transaction.privateKeys`); for
   a table the transaction created (`Table.committed` false), straight
   into the table's index. Then a copy into private segments
   (`Built.room`), the first one starting with the partly filled last
   segment of the version it builds on. `finish` returns the new version
   (`table.extend`), which `insertRows` puts into a new working snapshot;
   on failure `undoKeys` `GroupTable.truncate`s each target index to its
   size before the statement. `CREATE TABLE ... AS` and `CREATE OR
   REPLACE` build the table privately and put it into the snapshot only
   after the rows are in. `DROP TABLE` is not
   bound. `INSERT` and `CREATE TABLE ... AS` return one `BIGINT` column
   `count`. The parser reads the three statements into `ast.CreateTable`,
   `ast.Insert` and `ast.DropTable` (names are `ast.QualifiedName`s; none
   of their words reserved;
   `DEFAULT` in a `VALUES` row is a null item; `Parser.defaultExpr` ends a
   column's default before the next constraint: comparisons, but no
   `LIKE`/`IN`/`BETWEEN`/`IS`/`NOT`/`AND`/`OR` outside parentheses).
11. Schemas and views (`schemas-and-views`): `Parser.qualifiedAfter` reads
   a table or view name of one to three parts (`catalog.schema.name`), and
   `columnAfterName` a column reference of up to four (`ast.ColumnRef`:
   `catalog`, `schema`, `qualifier`, `name`); `qualified_star` carries the
   same qualifiers. `SCHEMA`, `VIEW`, `CASCADE` and `RESTRICT` are read
   only in their statements (`Parser.create`, `Parser.drop`). A table or
   view referenced without an alias gives its `ScopeColumn`s its schema's
   name (`ScopeColumn.schema`), which `qualifierMatches` checks for a
   schema-qualified reference (and `ScopeColumn.catalog` for a
   catalog-qualified one);
   `FROM t, s.t` is allowed, as tables of different schemas
   (`collectAliases`). `CREATE SCHEMA`, `DROP SCHEMA`, `DROP VIEW` and
   `DROP TABLE` are not bound (`session.zig`: `createSchema`, `dropSchema`,
   `dropObject`). A view is stored as the text of its query
   (`CreateView.query_span`) and its column list; a reference binds it
   again (`Binder.viewQuery`): parsed with `parser.parseQuery` from
   `<spaces as long as Binder.text><view text>`, `Binder.text` grown by the
   text (so `bind` returns `b.text` as the plan's text, not the
   statement's), bound by `isolatedQuery` (agg, window, alias, join, CTE
   and frame state saved and emptied: the view sees nothing of the reading
   statement), its column list applied by `renameColumns`, a `.query`
   source like a derived table. `binding` and `type` errors inside get the
   prefix `view "<name>": ` (`Diagnostic.prefix`). `Binder.expanding`
   holds the views being bound (and the one `CREATE VIEW` creates, pushed
   first by `bindCreateView`); a name on it fails with "refers to itself"
   before any lookup.
12. Transactions (`transactions`, `session/transaction.zig`): catalog
   values are immutable and reference counted (`Snapshot` → `Schema`, with
   an `id` that copies keep → `Entry`); every change builds a new
   snapshot that shares what it does not change (`Snapshot.with`,
   `withEntry`, `Schema.with`). Each catalog's `Catalog.current` is its
   last committed snapshot (made on first use; item 16). `Session.execute` holds `Database.lock`
   (`std.Io.Mutex`), so statements that write run one at a time and plain
   reference counts suffice: they change only under the lock, also for
   queries, which run their pipelines outside it (item 37); results
   are freed outside it (the accounting allocator counts atomically).
   `ast.Transaction` statements (`transactionStatement`) are not bound,
   nor are `SET`/`RESET`/`SHOW`/`LOAD`, which stay outside transactions.
   Every other statement runs in `Session.transaction` or, without one,
   in a `Transaction` of its own that commits at its end (autocommit). A
   `Transaction` holds per catalog it uses a `Part` (allocated, so its
   address is stable): `base` (the catalog's current snapshot at the
   part's first use; the main catalog's at `BEGIN`) and `work` (base plus
   its changes, which every statement reads and replaces); and it holds
   its private key indexes, and `now`, the clock at its start, which the
   binder's `Env.now` takes. A failed statement puts back every part's
   `work` it started with (`mark`/`restore`; parts it began go back to
   their base) and `Insert.undoKeys` takes its keys out. Only one part
   may change (`writable`, checked before each write: `execution`).
   `commit` works on that part (`changedPart`): nothing changed, nothing to do; `base` still current,
   `work` becomes current as it is; otherwise `catalog.merge` compares
   `base` with `work` (schemas by `id`, entries by name: created,
   dropped, replaced, or the same table with a new version: rows
   inserted), validates each change against the current snapshot (a
   `conflict` names the object) and replays it onto a copy of it, rows
   inserted meanwhile by others first (`table.rebase` refills a partly
   filled last segment). Then the private keys are checked against the
   committed indexes (`GroupTable.firstIn`: `constraint`) and added
   (`addAll`), and tables the transaction created are marked
   `committed`. `ROLLBACK`, a failed `COMMIT` and `Session.deinit`
   release everything.
13. `COPY ... TO` (`data-export`): the parser reads `COPY name TO` as the
   query `SELECT * FROM name` (`ast.Copy.query`), the path as a string
   literal and the options as names with an optional word, string or
   number (`ast.CopyOption`); nothing may follow. `plan.binder.bindCopy`
   checks options, the path and the format (`CopyPlan`), then binds the
   query; for Parquet a list column is a `type` error. The session runs
   it inside the transaction (`copyTo`): `fs.Output.create` checks the
   target and creates a temporary file through `std.Io.Dir.createFileAtomic`,
   `exec/copy.zig` runs the plan into its sink (CSV and JSON rows
   written through `types.text_formats`; Parquet rows appended per column
   to `parquet.Writer`, which splits row groups at 122,880 rows and pages
   at 1 MiB of values), and `Output.commit` flushes, syncs and links
   (no `OVERWRITE`) or renames (`OVERWRITE`) the file into place; the
   deferred `abort` deletes the temporary file on any failure. It
   returns `count` like `INSERT`.
14. Data directory (`persistence`, `src/storage/`): `Database.init` is
   in memory; `Database.openDirectory(path)` (before any session: the
   CLI's `--data-dir`/`SCRATCHDB_DATA_DIR` through `cli/run.zig`'s
   `openDatabase`, the SLT runner's `load`; the data directory `:memory:`,
   `config.memory_dir`, from the option, the variable or the config file
   opens none, `cli.run.isMemory`, change `memory-data-dir`) runs
   `storage.Directory.open`:
   create the path, resolve it (`data_dir` shows the absolute path),
   refuse a directory that is neither empty nor has the marker
   `scratchdb.format`, take `flock` on `scratchdb.lock` (writing the
   process id; a second open fails with it), set up a new directory in a
   safe order (`scratchdb.wal` with its header and `fsync`, then the
   marker written atomically, then the directory synced), check the
   format, and replay the log into a snapshot that becomes
   `Database.current`; `next_id` continues after the largest table id.
   Tables have ids (`Table.id`, from `Database.next_id`), which the log
   addresses rows by. A commit (`Database.commit`) takes the
   `transaction.Commit` from `Transaction.commit` (next snapshot and key
   marks, tables not yet marked committed), lets
   `Directory.commit` compute the difference between the current and
   the next snapshot (`storage/changes.zig`: schemas, entries created,
   dropped or replaced, rows appended per table) and append it as one
   record (`storage/log.zig`: length, CRC-32, payload of commit number
   and changes; streamed at the end, header written last, then `fsync`);
   then `Commit.finish` publishes, or on failure `Commit.undo` truncates
   the key indexes and the transaction ends with `io`. A failed write is
   cut back; when even that fails the log is broken and every later
   commit fails until the database is opened again. Nothing changed:
   nothing written. Replay (`storage/replay.zig`) reads the records in
   order (`log.Records`): a torn tail (a header cut off, a record past
   the end, a bad checksum in the last record) is cut off, damage
   anywhere else fails the open with `io` and leaves the file as it
   was; rows go through `exec/insert.zig`'s `Insert` with the tables'
   own key indexes, so segments are refilled and keys checked as in a
   live insert. Rows are encoded column by column per segment
   (`exec/encoding.zig`; types by tag, lists recursively); a type
   added at runtime cannot be logged (`internal`).
15. Checkpoints (`persistence`, `storage/checkpoint.zig`): `CHECKPOINT`
   (`ast.Statement.checkpoint`, a statement's first word only; not
   bound, outside transactions, nothing to do in memory), a commit after
   which the log is at least `Database.checkpoint_threshold` long, and
   `Database.deinit` (unless `checkpoint_at_close` is off, as tests that
   simulate a crash set it) call `Directory.checkpoint`. It writes the
   current snapshot: for each table that is new or whose version has
   more rows than `Directory.stored` (per table id: location, Iceberg
   version, rows) records, `storage/tables.zig`'s `write` appends the
   rows after the stored count as one Parquet data file (field ids
   1..n; `TINYINT`/`SMALLINT` as `int`, `INTERVAL` as text, lists as
   `binary` holding a one-row chunk of the log encoding; written with
   `tables.table_file_options`: `LZ4_RAW`, dictionaries, change
   `table-file-layout`) and commits an Iceberg version (`retry = false`, summary `scratchdb.commit` = the
   commit number; a new table's directory comes from
   `catalog_file.tableLocation`, escaped names, and gets the properties
   `scratchdb.sql-types` and `scratchdb.table-id`). Then
   `catalog_file.write` writes `scratchdb.catalog` (JSON, `format` 2)
   atomically, and the log is truncated to its header (`Log.truncate`;
   failing that, the log is broken). On failure the versions written
   are removed (`tables.settle`) and new table directories deleted.
   Compaction (change `table-file-layout`): when an append finds the
   table's newest files (by sequence number) to be at least
   `merged_files - 1` (7) small ones (under `small_file_rows`, 983,040),
   `write` removes them and writes their rows with the new ones, as a
   rewrite does (`kept` the files before them); `iceberg.Table.commit`
   drops carried-over manifests without live entries. The writer's
   dictionary (`writer.Dictionary`) keys each value's `PLAIN` bytes (a
   string's with its length) in a hash map whose keys live in a per-chunk
   arena; while it is active only the first page also keeps `PLAIN`
   bytes (for the decision in `closePage`), and pages close by
   `page_plain`, the `PLAIN` size, in either mode.
   `Directory.open` (format 1 is upgraded to 2) runs
   `checkpoint.restore` before replay: the catalog file is parsed
   (types by name through `catalog_file.parseType`; locations must stay
   under `tables/`), each table is settled (versions above the stored
   one carrying a `scratchdb.commit` above the catalog's are removed;
   one without it fails with `io`, "changed by another tool") and
   loaded (`tables.load`: data files by sequence number, columns by
   `field_id`, through `exec.scan.push` into `Insert`), and replay
   (`Start.after`) skips records up to the catalog's commit.
   Cleanup (`table-file-cleanup`): checkpoint commits pass
   `Change.keep_snapshots = tables.kept_versions` (2), which trims
   `snapshots`, `snapshot-log` and `metadata-log`; `tables.sweep` opens
   the newest two versions, collects the file names they reference
   (metadata files, manifest lists, manifests, live data files, plus
   `version-hint.text`) and deletes the rest of `metadata/` and `data/`,
   never failing (a kept version it cannot read stops it). It runs for
   every written table after the catalog file is written, for every
   table a rollback settled, and for every table at opening; then
   `checkpoint.write` deletes the directories of table ids no longer
   stored (`removeTable`) and `restore` everything under `tables/` the
   catalog file does not list (`removeUnlisted`, also without a catalog
   file).
   Stored rows (`persistence`, change `tables-from-files`): a `Segment`
   with `stored` set (`stored.Place`: a reference-counted `stored.File`,
   the footer and column mapping of one data file, and the first row) has
   no vectors; `Segment.store` turns a held segment into a stored one in
   place (or re-points a stored one), so lineage and every version
   sharing it stay valid. After a checkpoint's catalog file is written,
   `tables.storeSegments` stores each written table's segments that lie
   within one of its files (`Stored.files`, in row order); `restore`
   builds versions of stored segments (`tables.open`; no key column is
   read, item 30). The table source calls
   `stored.push`: held segments as batches, runs of stored segments of
   one file read row group by row group (`TableScan.read` from
   `joins.markRead`; a row group skipped when `prune` rules out
   `q.filter` and no positions are wanted; values converted from the
   read types). Anything else that needs a segment's vectors goes through
   a `stored.Cursor` (`Rewrite`, `rebase`, the key merge,
   `tables.write`), which keeps its column readers and its last segment
   between calls; `Built.room` never refills a stored segment, and the
   log refuses stored rows (`error.StoredRows`: new rows are always
   held). Files a version no longer lists go to `Directory.retired`
   while segments still point to them; `checkpoint.settleRetired` (at
   every `Directory.checkpoint`) releases them and sweeps or removes
   their tables, and sweeps keep the ones still in use.
16. Attached catalogs (`catalog`, `session/catalogs.zig`, change
   `attach`): `Database.main` is the main catalog `scratchdb` (a
   `Catalog` inside the `Database`), `Database.attached` the ones `ATTACH`
   opened (allocated, reference counted: the database and every
   transaction part hold one). A `Catalog` has `current`, `next_id`, a
   `directory` and `detached`; commit, checkpoints (`CHECKPOINT [name]`:
   all, or one) and close work per catalog. `ATTACH`/`DETACH` are not
   bound and run outside transactions (`Database.attach`, `detach`):
   `ATTACH` checks the name (`catalogs.defaultName` without `AS`) and
   compares the real path with the open directories before
   `storage.Directory.open`; `DETACH` checkpoints, closes the directory
   (releasing the lock) and sets `detached`, so a transaction that
   changed it fails at `COMMIT` with `conflict`. Names resolve in
   `session.zig`'s `resolveName` (used by `Held.find` and `targetOf`
   for DDL): `c.s.n` in catalog `c`; `x.n` in schema `x` of the default
   catalog, else catalog `x`'s `public`, both: `ambiguous`; `n` in the
   default catalog's `public`. The default catalog is
   `ObjectName.default_catalog`: null (main), or the view's catalog
   while `Binder.viewQuery` (and `bindCreateView`) binds its text
   (`Binder.default_catalog`). `catalogPart` looks a name up among the
   transaction's parts first, so a transaction keeps reading a catalog
   detached under it. `TableInfo`/`ViewInfo` carry the catalog's name;
   `ViewKey` compares catalog, schema and name.
17. `DELETE` and `UPDATE` (`table-storage`, change `delete-and-update`):
   the parser reads `ast.Delete` (`USING` items) and `ast.Update`
   (`SET` assignments, a null value for `DEFAULT`; `FROM` items); a SET
   column is a bare name (`SET t.a` is a `syntax` error), and an alias is
   read only when the next word is not `set`. `Binder.dml` binds both as
   a query over the target table (never a view) with
   `positions_target` set, so the target's scan
   (`bound.TableScan.positions`) adds a nameless `BIGINT` column of row
   positions (`pipeline.pushWithPositions`), followed by the `USING`/`FROM`
   items as a `FROM` list and `WHERE` with join pushdown; the projections
   are the position, then for `UPDATE` each column's new value
   (`assignConversion`, a default through `insertDefaults`, or the column
   itself). `exec/dml.zig`'s `Dml` collects positions (and new rows,
   checking `NOT NULL`), sorts them in `finish` (a repeated position:
   counted once by `DELETE`, an `execution` error for `UPDATE`) and builds
   the next version with `table.Rewrite`: untouched segments shared, the
   rows of touched ones copied, order kept. No row matched: the version
   stays (`count` 0). `session.changeRows` then rebuilds the key indexes
   over the new version's held rows (`table.buildKeys`; a duplicate is
   `constraint`; item 30 for stored rows)
   when the table has keys and rows went away or a key column was
   assigned, and `transaction.setKeys` hands them to the transaction:
   private keys in mode `full` replace the committed indexes at commit,
   after taking the rows others appended meanwhile (`mergeKeys`;
   `Commit.swaps`, undone by `Commit.undo`); a table the transaction
   created gets them directly. Segment `lineage` (a process-wide
   counter; `Built.room`'s refilled copy keeps it) and `Segment.prefix`
   (a fresh segment that `Rewrite.copyRows` starts with an old segment's
   first rows) make `table.sharedRows`/`unchangedPrefix`/`appended`, which
   tell whether a version only grew: `catalog.merge` combines a rewrite
   with rows others appended (and an append onto a rewrite) and
   `validate` makes two rewrites of a table a `conflict`; `changes.compute`
   logs a version that did not only grow as `rewrite` (tag 7: `keep`
   runs of old row positions and `rows` runs of new rows, `runsOf`),
   which replay applies with `Rewrite` and rebuilt keys (runs outside the
   old version are damage); `Stored.layout` (per segment lineage and
   length of what the last checkpoint wrote, in memory, set at opening)
   gives `tables.unchangedRows`, and `tables.write` keeps the data files
   that end before it and writes the rest as one file in an `overwrite`
   (or `delete`) snapshot.
18. Upserts (`table-storage`, change `upserts`): `ast.Insert` carries
   `alias` (`AS` only), `or_action` (`INSERT OR IGNORE`/`OR REPLACE`) and
   `on_conflict` (target names, `nothing` or `update` with the
   assignments `Parser.assignments` shares with `UPDATE`). The session
   passes each table's keys in `TableInfo.keys`; `Binder.conflictClause`
   resolves the arbiter key (a target must equal a key's column set; no
   target: every key for `DO NOTHING`, the only key for `DO UPDATE`) and
   expands `OR REPLACE` into `SET c = excluded.c` for the non-key columns
   (none left: `DO NOTHING`). `DO NOTHING` sets `InsertPlan.skip`, and
   `Insert.skipConflicts` makes the sink drop, per row in order, a row
   whose skipping key is in the committed index, the target index or the
   per-batch `seen` tables (truncated back when a later key drops the
   row), then gather the kept rows. `DO UPDATE` (`Binder.upsertPlan`)
   binds the insert's bound query as `excluded` (`Binder.excluded`, taken
   by the next unqualified `FROM` name `excluded`) LEFT JOIN the target
   with positions, ON the key's equalities built as AST; `excluded`'s
   scope columns are `merged_away` (only qualified); the filter is
   `pos IS NULL OR condition`, each projection `CASE WHEN pos IS NULL THEN
   excluded.c ELSE <SET value or t.c> END`. `Dml` kind `upsert` splits
   rows by a NULL position into `new_rows`; `finish` fails ("a second
   time") on a repeated position or a repeated new key
   (`checkNewKeys`). `session.upsertRows` inserts the new rows through the
   insert sink when nothing was updated, else `table.rebase`s them onto
   the rewrite and `publishRewrite` rebuilds every key.
19. `MERGE` (`table-storage`, change `merge`): `MERGE` is a statement's
   first word only (`merge`, `matched`, `source`, `target` stay names);
   `ast.Merge` holds the target, its alias, the source (one
   `ast.TableRef`; a join or comma after it is a `syntax` error) and its
   `ast.Merge.Clause`s (kind, condition, action), each action checked
   against its kind by the parser. `Binder.merge` builds the AST join
   `target <kind> JOIN source ON condition` (inner, right for `NOT
   MATCHED`, left for `BY SOURCE`, full for both), the target first so
   it takes `positions_target`; with `BY SOURCE` clauses the source is
   wrapped as `(SELECT *, TRUE AS "" FROM source) AS <its name>`, whose
   last column (marked `virtual`) is NULL for a target row without a
   source row. Projections: the position, the action (`CASE` over the
   clauses' guards, codes `binder.merge_update`/`merge_delete`/
   `merge_insert`, 0 for none, which the filter drops), then per column a
   `CASE` over the same guards (the `SET` or inserted value, else
   `t.c`). `Binder.markRead` sets the Parquet `read` flags of every DML
   plan. `Dml` kind `merge` reads the action (`drops`: deleted positions
   left out of the rewrite) and fails on a repeated position;
   `session.upsertRows` runs it as an upsert without `checkNewKeys`.
20. Introspection (`sql-admin`, change `introspection`): `resolveName`
   turns the schema name `information_schema` (in any catalog; checked
   before user schemas) into `Resolution.system`, and `Held.systemTable`
   builds the named table once per statement (`session/introspection.zig`:
   rows from every catalog's working snapshot, appended into fresh
   segments of a `Version` that `Held.release` frees) and returns it as a
   `TableInfo` with `system` set, which `Binder.readOnly` refuses as a
   write target; `targetOf` refuses DDL there, `createSchema`,
   `dropSchema` and `attach` the name. `columns` binds `SELECT * FROM`
   each view through `Held.env`; a `columns` reference while `columns` is
   being built gets an empty one (`building_columns`), so a view over
   `columns` does not recurse. `SHOW TABLES`/`SCHEMAS`/`DATABASES`
   (`ast.ShowList`) run fixed query texts through `runInTransaction`;
   `DESCRIBE` (`ast.Describe`: a query, a `FROM` item parsed as `SELECT *
   FROM` it) binds the query and lists `p.query.columns`, `is_nullable`
   from `bound.TableScan.not_null` or the Parquet files' repetition
   (`session.notNull`). `version()` folds `Env.version`.

21. Memory limit (`memory-management`, change `memory-limit`): the
   global setting `memory_limit` (`settings.zig`: sizes as
   `checkpoint_threshold`, plus `<n>%` of `Defaults.total_memory`, at
   least 1 MiB) is enforced by `AccountingAllocator` (`limit`, checked
   in `reserve` on every allocation and growth; frees never refused;
   `exceeded` set on a refusal). `Database.applyMemoryLimit` sets it
   from `globals`, the config file or the default (80% of
   `system_memory.total`: `hw.memsize` on macOS, `sysinfo` lowered to the
   cgroup's `memory.max` on Linux) after `init`, `loadConfig`,
   `openDirectory` (which loads with the limit suspended) and every `SET
   GLOBAL`/`RESET GLOBAL` (run suspended, so raising always works;
   `changeGlobal` refuses a `memory_limit` below `tableBytes`).
   `Session.execute` clears `exceeded` first and turns an
   `error.OutOfMemory` with it set into the static failure `memory limit
   exceeded` (`limitFailure`). `tableBytes` walks every catalog's current
   snapshot (`Table.bytesHeld`: segments' arena capacity and key indexes'
   `GroupTable.bytesAllocated`). `scratchdb_memory()` binds in
   `Binder.tableRef` to a one-row `.values` source of constants read
   through `Env.memory`.
22. Sort spills (`memory-management`, change `sort-spills`): the global
   setting `temp_directory` (`settings.Value.path`; `parsePath` makes a
   relative path absolute against `Parsing.base_dir`, the config file's
   directory, or the working directory; `''` is off) lives in
   `Globals.temp_directory`, pointing to a copy the `Database` owns
   (`putOwned`: `globals_temp_directory`, `file_temp_directory`); the
   default (`View.tempDirectory`) is `<data_dir>/tmp`, else
   `Defaults.temp_directory` from `Options.temp_dir` (`TMPDIR`, given by
   `main.zig`; `/tmp`). `runStatement` sets `pipeline.Env.spill`
   (`spillOf`: only with a limit and a directory) with a gauge over the
   accounting allocator (`available`: limit minus used; `refused`: swaps
   `exceeded` to false), and `runQuery` gives it to the sort
   (`Sort.spilling`). At its first push the sort takes `budget` = half of
   `available`, at least 1 MiB; after a push that leaves more than a
   batch of rows held (`held`: arena capacity, refs, chunk list) above
   it, or when `add` failed and `refused` says the limit did it
   (`spillOr`; then `add` runs once more), `spillRun` sorts the refs
   (top-N: cut to `keep`, and from then on rows are collected as a full
   sort does), writes them through a `RunWriter` (`Builder` batches of
   `batch_size` rows, `encoding.Encoder` with `checksum` off) at the end
   of `files[current]` and frees the arena, refs and chunk list. `finish`
   with runs spills the held rows too, merges groups of `fanIn` runs
   (budget / (2 × largest chunk + 64 KiB), at least 2) into the other
   file while there are more (`mergePass`, truncating the file read),
   then merges all through `Cursors` (one `Cursor` per run: a positional
   reader, a `Decoder`, the decoded chunk in an arena reset per chunk; a
   binary min-heap by `orderRows`). `exec/spill.zig`'s `TempFile.create`
   makes the directory (`makeDir`), creates `scratchdb-<hex>.tmp`
   exclusively and deletes the name at once.
23. Aggregation spills (`memory-management`, change
   `aggregation-spills`): `Exec.spilling()` gives a `spill.Spilling`
   (io, the session's `Spill`, the diagnostic, a test `budget`) to every
   `Aggregate`, `SetOp` and `Distinct` the pipeline makes, except the
   `DISTINCT ON` after a sort and the `Distinct` of a recursive CTE
   (order-bound); `runQuery` calls `Distinct.finish` after the
   aggregation and window have finished and before the sort's, and
   `runSetOperation` calls `SetOp.finish` after the probe. Each takes
   `takeBudget()` (half of `available`, at least 1 MiB) at its first
   push and freezes after a push that leaves it above: `Distinct` and
   `SetOp` measure `GroupTable.bytesAllocated` (plus counts),
   `Aggregate` everything it allocates, through a `spill.Counter`
   around the allocator given to `init` (`Aggregate.gpa` is the counted
   one, `backing` the other; the batch arena is counted too). Frozen,
   a row whose key the table holds goes on as before, any other is
   written by `Partitions.add` (one chunk per partition per batch,
   `spill.flat` flattening constants, `partitionOf(hash, depth)`: four
   bits from the top) into the operator's `SpillFile` (created on the
   first spill; deeper levels of `Distinct`/`SetOp` borrow it).
   `Distinct.finish` and `SetOp.finish` run each partition (pair)
   through a fresh operator at `depth + 1`. `Aggregate.addRows` is the
   one path for pushed and spilled rows: keys dense over the rows,
   `members` (rows of the set; masked rows left out of `skip_masked`
   sets), `update` (rows that update aggregates, over which `args` are
   dense) and a `Mode` (`open`, `frozen`, `spill_all`). A spilled row
   holds the set's keys, every call's arguments and `FILTER` (not
   `grouping()`'s) and, with a mask, a boolean "updates aggregates"
   (`row_types` per set). `finish` emits the held sets, resets them
   (`resetSet`) and `drain`s each partition: a pass (`SetState` with
   its own `Counter`) fed from the chunks, frozen beyond the budget,
   emitted, its partitions drained one level deeper. Merge mode
   (`merge_groups`: a `Concat` or `Ordered` state and no `DISTINCT`
   call): the aggregation freezes at half the budget, spills every
   member row (`spill_all`), and each pass first `takeOver`s the prior
   set's groups of its partition (keys inserted, `States.combine`;
   `Ordered.combine` copies rows in order), its budget what the budget
   leaves beside `Aggregate.counter`, at least an eighth; a frozen pass
   is the prior of the passes below it; a held set of one group never
   freezes. Frozen (the level or a pass), a `DISTINCT` call does not
   update held groups: `spillPairs` writes their new (group id,
   arguments) pairs, after the `FILTER`, NULL and frozen-`seen` checks,
   to `SetState.pairs[i]` (hashed over the pair); `drainPairs` runs
   before the set's `emit`, frees the `seen` tables and counts each
   partition through a fresh table swapped into `seen`
   (`drainPairPart`), splitting deeper beyond the budget (change
   `distinct-aggregate-spills`). `feedDistinct` into a frozen level
   spills too.
24. Join spills (`memory-management`, change `join-spills`): `runJoin`
   sets `Join.spilling` for joins with keys whose build side is their
   own (not `keep_build`; LATERAL joins never). The join takes its
   budget at the first build push and, after each, compares
   `Build.bytesHeld` (storage capacity, lists, `GroupTable.bytesAllocated`)
   with it. Beyond it `freeze` hashes every held row's right keys
   (`hash.hashRow`); if all land in one partition (`spill.partitionOf` at
   the join's depth) it sets `unsplittable` and stays in memory, else it
   writes every held row (`spillRows`, the right columns) to
   `build_parts`, `Build.release`s the build side and is `frozen`: later
   build rows go to `build_parts`, probe rows (left columns, hashed by
   the left keys, which have the right keys' types) to `probe_parts`;
   rows with a NULL key outside `null_safe` only when the join keeps
   them (outer sides). `finish` then `drain`s: per partition pair a fresh
   `Join` at `depth + 1` (sharing the `SpillFile`) is built from the build
   chunks, probed with the probe chunks and finished; pairs that cannot
   produce rows are skipped. `pipeline.Env.spill_budget` forces every
   hash operator's budget in tests (`join.test_freezes` counts freezes).
25. Window spills (`memory-management`, change `window-spills`): the
   window gets `spilling` from `runQuery`, takes its budget at the first
   push and compares `bytesHeld` (storage, `chunks`, `refs`, plus
   `finish_bytes_per_row` and `finish_bytes_per_call` per held row) with
   it. `freeze` picks `spill_columns` (`chooseColumns`: the calls'
   `partition` list that `covers` the most calls, fewest columns on a
   tie; none: `unsplittable`), and, as the join does, stays in memory
   when every held row hashes to one partition, else writes all rows
   (every input column) to `parts` and frees them; later pushes go to
   `parts`. `finish` then `drain`s: the calls `covers(spill_columns)`
   serves form `first_plan` (`bound.Window` over the same inputs), each
   partition runs through a `Window` of it at `depth + 1` (sharing the
   file and `spill_columns`); the other calls form a second `Window`
   whose inputs are the inputs plus placeholder columns of the served
   results, fed by the first stage and spilling by its own choice, and
   `Permute` puts its output columns back in call order; `Watch` ends the
   partitions on a `stop`. Stage plans live in an arena of `drain`.
26. Temporary file cap (`memory-management`, change `temp-file-cap`):
   the global setting `max_temp_directory_size` (`settings.TempCap`:
   bytes, or a percentage; default `90%`, shown as `90% of available
   disk space`, saved as `<bytes>` or `<n>%`) reaches `exec` through
   `spillOf` as `spill.Spill.cap`, with `usage` pointing to
   `Database.temp_bytes` (atomic, all sessions). Temporary files are
   made with `TempFile.open`, which takes both and resolves a percentage
   into `limit` once (`fs.disk_space.available` on the open file, plus
   the counter; unsupported platforms: no limit). `grow(end)` after
   every write (the sort's runs and merged runs, `Partitions.add`)
   counts the growth and fails with `resources` beyond `limit`;
   `truncate` and `close` uncount, so a failing statement frees its
   share as its operators deinit. `spill.formatBytes` copies
   `settings.formatSize` for the message (`exec` cannot import
   `session`).
27. Table byte cache (`memory-management`, change `table-byte-cache`):
   `exec/cache.zig`'s `Cache` lives in `Database.cache` and is installed
   by `Database.cacheFor` (the first statement under a memory limit; none
   without one) with the accounting allocator, which gets it as its
   `Reclaimer`: `reserve` asks it to free the missing bytes before
   refusing. Entries are column chunks keyed by (`stored.File.id`, row
   group, file column), the bytes as stored; `stored.push` passes
   `Reading.cache` to `Group.open`, which pins a hit (`get`) or reads a
   miss into a buffer from `Cache.gpa` and hands it over (`put`; refused:
   the group keeps and frees it), `Group.deinit` unpins; `Cursor` passes
   none. Segmented LRU: `put` enters the probationary list, `get` moves
   to the protected one and `demote`s its tail while it holds more than
   80% of cached bytes plus `room` (limit minus used); `reclaim` frees
   unpinned entries probationary first; a reclaim inside an allocation
   of the thread holding the cache's lock (`Cache.owner`) frees
   nothing, one from another thread waits for the lock (with `tryLock`
   it gave up, and a parallel scan failed at the limit with cached bytes
   to spare).
   `File.release` calls `dropFile` (pinned entries freed at the last
   unpin). `Database.available` (spill gauge) adds `evictable()`;
   `applyMemoryLimit` calls `accounting.trim()`; `Database.deinit` frees
   the cache after the catalogs. `scratchdb_cache()` and
   `scratchdb_cache_stats()` bind in `Binder.tableRef` as `.values`
   through `Env.Memory.cache`/`cache_stats`; `Database.cacheRows` names
   entries from the current snapshots' stored segments.
28. Streaming loads (`persistence`, change `streaming-loads`): with a
   data directory, `insertRows` gives the insert sink a `Loader`
   (`insert.Loader`, implemented by `storage/loads.zig`'s `Writer`).
   When `Insert` holds `insert.load_rows` (122,880) new rows,
   `startLoad` writes them (without the refilled prefix of the version's
   last segment) into `<data_dir>/loads/<16 hex>.parquet` through
   `fs.Output` and the table file layout, frees them, and writes every
   later batch there; `finish` commits the file (synced, directory
   synced), opens it as a `stored.File` with `load` set (its column
   summaries; `release` deletes the file at the last reference unless
   `load.delete` is off) and extends the version with stored segments
   over it. A failed statement or a rollback drops the last reference,
   so the file goes. `changes.compute` logs appended stored segments as
   `load` changes (tag 9: table, file reference: name and per-column
   summaries, first row, count) and in rewrites as run kind 2; a
   `Directory.commit` retains each new file in `Directory.loads` until
   the next checkpoint (`close` turns `delete` off first, so the files
   stay for replay). Replay (`replay.loadFile`) opens the named files
   (a name with a path separator is damage; a missing file fails the
   open; their keys go into no index, item 30); `Directory.open`
   deletes files in `loads/` no record names. `table.rebase` shares
   whole stored segments and `Built.room` never refills one, so a load
   committed after other inserts stays on disk. At a checkpoint's plain
   append, `tables.piecesOf` splits the rows after the stored ones into
   load files covered whole (`linkDataFile`: hard link to a new data
   path, statistics from the summaries; writing the rows when the link
   fails) and the rows between them (`writeDataFile` over a row range),
   one data file each in row order (`Written.paths`); rewrites and
   compaction write one file as before.
29. Deletion vectors (`persistence`, change `deletion-vectors`): a
   stored segment's `stored.Place` has `span` (rows of the file from
   `row`) and `deleted` (a bitset over the span, null when none);
   `Segment.len` counts visible rows. `stored.push` reads a run's row
   groups as before and gathers live rows (`eval.gather`) per batch;
   `Cursor.columns` copies live rows only. `Rewrite.keepRows` keeps a
   range of a stored segment by masking (`pending`, flushed as the old
   segment when nothing was deleted, dropped when nothing is kept, else
   `createMasked`); `Segment.store` always unmasks. `Dml.finish` appends
   the new versions of stored rows after every segment (`tail`), so an
   updated stored row moves to the end. `changes.runsOf` matches a masked
   segment to the old one of the same file, row and span (`mask` run,
   kind 3: a bit per old row, replayed as `Rewrite.keep` per kept range);
   a new masked load segment gives `load` runs of its live ranges. At a
   checkpoint `tables.write` first `walk`s the version over `Stored.files`
   (stored segments in file order with rising rows, then anything else):
   files whose deleted count changed get deletion vectors in one Puffin
   file (`iceberg.dv.puffin`, `Table.newDeletePath`; `Change.deletes`),
   files without live rows are removed, unless from the first changed
   file on deleted rows ≥ live rows (then one new file from there).
   `Written` carries `kept` (file indexes) and `from` (the first row the
   new files hold) for `storeSegments`. `iceberg.Table` writes format
   version 3 (`next-row-id`, `first-row-id`, manifest list field 520),
   accepts 1 to 3 when reading, attaches each deletion vector to its data
   file (`DataFile.dv`, `liveRows`), refuses other delete files, and
   checks `Change.deletes` on every attempt; `tables.open` reads each
   vector (`readVector`) into masked segments, `sweep` keeps Puffin files.
30. Keys of stored rows (`persistence`, change `keys-from-files`): a
   committed table's `Key.index` holds the keys of every held live row of
   its current version and only keys of live rows (it may hold keys of
   rows stored since). `table.buildKeys` indexes held segments only;
   `table.indexHeld` rebuilds a table's indexes over its held rows, best
   effort (after a checkpoint's `storeSegments`, and after a commit for
   the tables in `Transaction.loaded`, which `insertRows` fills when an
   insert loaded). `tables.open` and replayed `load` records index
   nothing. Keys of stored rows are checked by `exec/keycheck.zig`:
   `scan` takes the stored segments of a list into a temporary version
   and runs `stored.push` per key over the key's columns with
   `Reading.ranges` (per column the minimum and maximum of the probe's
   keys from its `from` on, none for `REAL`/`DOUBLE`), which skips a row
   group whose statistics lie outside a range; each live row's key is
   looked up in the probe (`GroupTable.find`), and a hit at an id at or
   after `from` goes to a callback (`checkStored`: the `constraint`
   failure of `insert.duplicate`). Inserts call `Insert.checkStored`
   after their plan ran (probes: the targets from their marks, against
   `onto`); `ON CONFLICT DO NOTHING` probes each batch's keys of each
   skipping key first (`Insert.storedKeys`). `publishRewrite` probes the
   rebuilt held indexes against the version's stored rows unless the
   statement only deleted. At commit, `mergeKeys` probes an appending
   transaction's private keys against the stored segments of the
   current version that `base` does not list (`newStored`, by pointer);
   a `full` one only looks up the keys of others' appended stored rows
   (`addRows`) and checks others' appended keys against its own new
   stored segments (`ownLoads`).

31. Parallel regions (`query-execution`, change `parallel-scans`):
   `pipeline.runQuery` asks `parallel.tryRun` before running a level's
   source. `chainOf` walks `.query` and inlined `.cte` sources whose
   levels only filter and project (`streaming`) down to a `.parquet` or
   `.table` source (no positions); every expression threads evaluate must
   pass `safe` (no `.subquery`, no `.external_call`). With
   `Env.threads > 1` and at least two morsels (`scan.morsels`: row
   groups after pruning; `stored.morsels`: held segments up to
   `Env.morsel_rows`, a stored run per row group with its deletion bits
   and their offset), a `Region` runs `work` on `threads - 1` tasks of
   `std.Io.Group.concurrent` and on the statement's thread. Each worker
   has its own `Diagnostic`, `Exec` copy (`wx.d`) and `Stage`s; `take`
   hands out morsels in order, at most `2 × threads` ahead of
   `next_emit` (a `std.Io.Condition`). Modes: `stage` (the level's first
   stage per thread, then `GateSink`), `gate` (the chain only, into the
   level's own first operator) and `partial` (`PartialSink` into a
   per-thread `Aggregate` with `position` set: `(morsel << 64) | (batch
   << 16)`, a new group's row added, recorded in `SetState.first`). The
   gate: the worker of `next_emit` pushes under the region's mutex after
   flushing its buffer; others copy batches into their morsel's
   `Buffer`; `finished` advances `next_emit` over done morsels, flushing
   them. `fail` keeps the earliest morsel's failure (copied into
   `failure_arena`) and lowers `limit`; failures downstream of the gate
   or in the level's aggregation stop the region (`stopped`). At the end
   `merge` sorts every partial's groups by position and the level's
   `Aggregate.absorb`s them (keys inserted even when frozen,
   `States.combine`); keyless sets combine partial by partial. With a
   budget, a partial above `budget / (2 × threads)` is absorbed at once
   (`absorbHeld`); once the level's aggregation is frozen (`raw`),
   workers push their batches into it under the mutex.
   `Aggregate.mergeable` excludes `DISTINCT`, ordered, list/struct
   `min`/`max` and extension aggregates and masks. The recursive part of a
   recursive CTE runs with `threads = 1` (its `gpa` is an arena).
   `parquet.brotli.Dictionary.get` publishes its words with a
   compare-and-swap.
32. Parallel joins (`query-execution`, change `parallel-joins`): a chain
   is a list of `parallel.Step`s, bottom-up: `level` (filter and
   projections) or `join` (a probe). `chainOf` passes a `.join` source
   that is not LATERAL, has no `keep_build`, whose keys, residual and
   merged columns are `safe`, and whose left input is streaming (join
   step, then the left level). `runChain` makes the chain's `Join`s and
   builds them outermost first (`buildJoin`, which `pipeline.runJoin`
   uses too); an empty inner/right/cross build stops there (nothing
   below it is read). `buildJoin` runs a right input that is a chain as
   a region with the `collect` top: per worker a `join.Collector`
   copies rows and keys into `Build.arenas[w]`, hashes them and groups
   the rows by `tablePart` (counting sort: `order`, `starts`), each
   chunk tagged (morsel + `Run.base`, batch); `prepareParts` sorts the
   chunks by tag, numbers the rows, and makes `table_parts` (64) key
   tables (`Build.parts`; one for serial builds), which `forEach` fills
   with `insertPart` (one thread per table, rows in id order,
   `GroupTable.adopt`/`insertHashed` without copying keys). Probes
   hash once and look up their table (`Build.lookup`). Each thread has
   a `join.Probe` per join step (`Steps`), the build side read only;
   `matched` is set with `@atomicStore`. The work runs as segments
   (`Run.segment`), cut at frozen joins: the first reads the source
   and ends in the frozen join's probe (`Mode.none`: probe rows to
   `Join.slots[w]`), later ones read `Source.partitions` (16 pairs,
   `Join.drainPair`, a deeper join with its own slot, budget / threads,
   reading with `SpillFile.readInto`). After each segment its in-memory
   right and full joins run `Probe.unmatched` as `Source.finishes`
   morsels on one thread. Collectors freeze the join together: bytes in
   `Join.held`, spread over spill partitions in `first_spill`/`spread`;
   beyond the budget `freezing` is set and each collector writes its
   rows to its slot (`spillCollected`).
33. Parallel `DISTINCT`, set operations and `DISTINCT` aggregates
   (`query-execution`, change `parallel-distinct`): `runQuery` gives
   `parallel.Top.distinct` (key types and columns) when the first stage
   feeds the level's `DISTINCT` (or `DISTINCT ON` without `ORDER BY`);
   in `stage` mode each thread puts a `distinct.Local` before the gate,
   dropping rows whose key it passed before (a thread's rows come in
   source order), cleared beyond 4 MiB and off after a clear that
   dropped under one row in eight. `runSetOperation` gets the result
   level and its `Top`: `parallel.tryRunOperand` runs an operand that is
   streaming as a chain (its own chain, `.level` operand, for
   `INTERSECT`/`EXCEPT` without `ALL` and a build side not frozen a
   `.setop` step: a per-thread `setop.Reader`) into the result level's
   stage; `parallel.buildSetOp` counts the right input in `count` mode
   (`CountSink`: a `setop.Local` per thread, handed to `SetOp.absorb`
   under the lock beyond `share` and at the thread's end). `Aggregate.mergeable`
   admits `DISTINCT` calls of functions whose states combine; partials
   set `States.collect_distinct` (a `DISTINCT` call only fills `seen`),
   `absorb` skips `DISTINCT` calls and fills a map of where each group
   went, and `parallel.merge` then runs `mergeDistinct`: a
   `DistinctMerge` (`bucket` per call and partial, `mergePart` per call
   and partition through `forEach`, `finish` combining partition states
   into the level's), or `feedDistinct` on one thread after an early
   absorption (`Region.serial_distinct`). `runChain` gates an
   aggregation with `DISTINCT` calls when a join of the chain keeps build
   rows (a second region would merge again).

34. Parallel sorts and windows (`query-execution`, change
   `parallel-sort-and-window`): a `Sort` orders ties by position
   (`Sort.order` after the keys): in memory per chunk (`Pos.base`, the
   first row's; `Pos.rows` after a top-N `compact`), in spilled runs a
   hidden `BIGINT` column after the columns with an ascending key after
   the query's (`column_types`/`keys` hold both, `inputTypes`/`inputKeys`
   not; `Builder.addPositioned` writes it). On one thread `position`
   counts pushed rows; `parallel.PositionSink` sets it before each push
   to `(morsel << 40) | (batch << 16)`. `exec/workers.zig`'s `Workers`
   (`io`, `threads`) has `forEach` and `sort` (slices sorted by `pdq` on
   threads, merged in rounds split by `coRank`; under 16,384 items, or
   without a buffer, `pdq` on the caller's thread, the gauge refusal then
   cleared). `pipeline.runQuery` sets `workers` on sorts and windows when
   `threads > 1` and `Top.sort` when the first stage feeds the sort (no
   `DISTINCT`); `tryRun` then runs `Mode.sort`: per thread the stage, a
   `PositionSink` and a `Sort` (`newSort`: budget `budget / threads`,
   `host` = the region's `sort_mod.Host`), whose `spillRun` writes into
   the level sort's file under the region mutex (`writeRun(from, refs)`);
   after the region the level sort `adopt`s each (chunks, positions,
   refs rebased, arenas kept in `adopted`, `collected` set, so no heap).
   `Window.finish` sorts positions per specification (`SortContext`
   ties by arrival index) with `Workers.sort`, `computeRanges` cuts at
   the first partition start `range_rows` (32,768) on, and each `Range`
   computes in a view (`Window` copy with its own `storage`,
   `batch_arena`, `Diagnostic`) through `forEach` (one thread with an
   extension aggregate); compute functions write at the sorted index
   (`k`), `SpecResult` keeps the last specification's positions and the
   others' inverse, `emit` finds a value through `rangeOf`. The failure
   kept is the lowest call slot, then the lowest range. `drain`'s
   windows inherit `workers`.

35. Parallel writes (`data-export`, `persistence`, change
   `parallel-writes`): `exec/writes.zig`'s `Ahead(Ctx, Block)` cuts a
   writer's rows into blocks of `Block.block_rows` (a Parquet row group;
   `copy.TextBlock`: 32,768 CSV/JSON lines), `encode`s each full block's
   rows and `seal`s it on a task of its own (`std.Io.concurrent`, a
   future per slot; in place when none can be had) and `emit`s blocks in
   order on the caller's thread (`emitOldest`), so files do not depend on
   the thread count and a failure is the earliest block's (copied from
   the slot's `Diagnostic`). Slots form a ring of up to `threads + 1`
   (`slotAt`, `rotate`); rows are copied into the slot's arena
   (`copy`, `sort.copyRows`) unless `stable` (a table's held segments).
   With `threads = 1` blocks are encoded in place as rows arrive. Every
   slot allocates through its `spill.Counter`; under a limit
   (`Writing.gauge`: `pipeline.Env.gauge`, `Database.gauge`) the first
   block is encoded in place (`Slot.in_place`) and gives `peak`; a later
   one goes to a task only when the gauge leaves `(count + 2) × peak`,
   else the blocks in flight are emitted and it is encoded in place.
   `parquet.writer.Encoder` encodes one row group and `take`s it into a
   `Group` (per chunk the encoder's dictionary page and pages, borrowed
   until its next page closes, so pages are not copied; statistics
   swapped out); `Writer.addGroup` appends it and
   merges the statistics into `files` (`summary`); `Writer` keeps an
   `enc` of its own for `append*`/`endRows`. Users: `copy.ParquetBlock`
   and `TextBlock` (`COPY TO`), `tables.FileBlock` (`writeDataFile`, and
   `loads.Writer`, which takes `env.threads`), checkpoints at
   `Database.writing()` (the global `threads`), passed through
   `Catalog.checkpoint`, `Directory.checkpoint`, `checkpoint.write` and
   `tables.write`.

36. The Flight SQL server (`server`, `flight-sql`, change
   `flight-sql-server`): `cli/serve.zig` parses the options after
   `serve`, opens the database as the CLI does (`--memory` or a data
   directory is required), takes the listener list (`--listen`, else
   `SCRATCHDB_LISTEN`, else the config key `listen`; `session/listen.zig`
   parses all three into up to 16 `Entry`s, each a protocol and an
   `IpAddress`; change `listen-beyond-localhost`) and the password,
   refuses a listener that is not loopback (`listen.isLocal`) without a
   certificate unless plaintext is allowed (`--allow-plaintext`,
   `SCRATCHDB_ALLOW_PLAINTEXT`, the config key `allow_plaintext`), binds
   every entry through `server.Server.init` (one `Io.net.Server` each, in
   order; on a failure the earlier ones are closed and `failed` names
   the address), calls `Server.start` (a task of `acceptors` per listener
   after the first, waiting on the `go` event until `run`), sets
   `Database.serving` (read by the settings `listen`, `flight_port`, the
   first listener's port, and `allow_plaintext`, and by `LOAD`, refused
   while serving), installs the SIGINT/SIGTERM handlers (they set an
   atomic flag that a watcher task polls) and writes a warning per
   plaintext listener beyond localhost, a `listening on` line per
   listener and the hint (the first listener, a wildcard as loopback:
   `listen.reachable`). `Server.run` sets `go` and accepts the first
   listener's connections on the caller's task, each other listener on
   its acceptor task (spawning into `connections` under `Server.lock`);
   each connection runs `http2.Connection`
   on a task of its own (its reader on that task, frames written under
   `write_lock`), and each complete request (`END_STREAM`) goes to a call
   task: `flight_sql.Service.handle`. A call checks the gRPC request,
   decodes its one message, and finds its session by the bearer token
   (`sessions.Registry.acquire`; the `Handshake` makes the token and a
   `Session`). `GetFlightInfo` of a `CommandStatementQuery` splits the
   text (exactly one statement), opens it under the entry's `call_lock`
   with `Session.open`, keeps the `sessions.Held` (a collected `Result`,
   or a bound `*Query`, change `streamed-results`) under a ticket (`t` and
   16 hex digits, `Entry.hold`) and answers with its schema
   (`total_records` -1 for a query); `DoGet` takes it (once) and sends
   it: the schema, then batches cut by `results.Sender` (at most 2,048
   rows, a body under 4 MiB), each array built from the column's values
   (`results.build`), the body's buffers sent as they are after
   `FlightData.writeHead`; a query is started (`Query.stream`) and its
   chunks sent as `Query.next` gives them, each checked for `INTERVAL`s
   too long for Arrow (`checkIntervals`) first; a failed send returns,
   and `Query.deinit` cancels the query. Failures become a
   status by category (`flight_sql.statusOf`) with the CLI's text.
   `Server.stop` wakes every listener's `accept` by connecting to it (a
   wildcard through `listen.reachable`), sends
   `GOAWAY`, waits up to a second for running calls, then shuts the
   sockets down. With TLS (change `tls-serve`): `cli/serve.zig` takes
   `--tls-cert`/`--tls-key` (else `SCRATCHDB_TLS_CERT`/`_KEY`, else the
   config keys, `Database.config_tls_cert`/`_key`), both or neither,
   and `server.tls.load` reads and checks both files (our own PEM and DER
   checks before the library's key parser; `Bundle.parseCert` without a
   clock, so an expired certificate is kept for its warning; public keys
   compared) into a `tls.Pair` that `Server.init` gets. `serveConnection`
   registers the connection in `open` first (`ready` once HTTP/2 runs,
   so `stop` sends `GOAWAY` only to ready ones), peeks at the first three
   bytes (a handshake record, else closed), runs `tls.accept` (TLS 1.3,
   ALPN `h2`) on the connection's task, and gives HTTP/2 the
   connection's cleartext reader and writer; the library writes and
   flushes a record per write and keeps its state atomic, so the call
   tasks' writes under `write_lock` and the reader's task need nothing
   more. `Database.startServing` keeps the absolute paths for the
   settings `tls_cert`/`tls_key`.

37. Queries outside the lock (`query-execution`, change
   `concurrent-queries`): in `runInTransaction`, once a query's plan is
   bound and its result columns are set, `Database.leave` waits while
   `waiting > 0` (`changed`, a `std.Io.Condition` on the lock), counts the
   query in `running`, unlocks and runs `test_running` (a test hook); the
   pipeline runs; a deferred `Database.enter` locks again and counts it
   out, so `Held.release`, the mark's restore and the transaction's end
   run under the lock. `copyTo` does the same around creating, writing
   and committing the file. Nothing in `exec` retains or releases
   versions, segments, tables or stored files while a pipeline runs, so
   their plain reference counts stay safe; `stored.File.cache` is written
   and read atomically, and `spillOf` copies `temp_directory` into the
   statement's arena (`SET GLOBAL` frees the database's copy).
   `tables.storeSegments` changes segments in place, so checkpoints run
   only with `running` at 0: `commit` skips its automatic checkpoint
   otherwise, and `Database.checkpoint` and `detach` call
   `waitForQueries` (counts itself in `waiting`, waits until `running`
   is 0). `execute` takes a memory failure for the limit's when
   `AccountingAllocator.refusals` grew while it ran (`exceeded` is left
   to the spill gauge). Every other statement keeps the lock to its end.
   `Session.open` (change `streamed-results`) runs a statement as
   `execute` does with a `pending` `Query`: at the point where a query's
   pipeline would run, `runInTransaction` moves the plan, the `Held`
   list, the pipeline `Env` and the columns into it (`bound`), and
   `runStatement` hands it the statement's own transaction (never
   committed; rolled back by `Query.deinit`). The query owns a copy of
   the statement text (plans point into it) and the statement arena.
   `Query.stream` runs `produce` on a task of its own (`io.concurrent`;
   none to be had: inline, with no bound): `leave`, the pipeline into a
   `ChunkSink` (each batch copied into a `stream.Chunk` with its own
   arena), `enter`. `stream.Buffer.put` waits while 4 MiB or more are
   queued, unless cancelled or `Database.draining` is above 0:
   `waitForQueries` raises it and wakes the buffers registered in
   `Database.streams` (lock order: the database lock, `streams_lock`, a
   buffer's mutex), so a client that stops reading holds no checkpoint
   up. `next` returns the failure only after every chunk before it.

38. Prepared statements (`prepared-statements`, change
   `statement-parameters`): the tokenizer reads `?` and `$<digits>` as
   `parameter` tokens, the parser numbers them (`?` from left to right;
   `parameter_form` refuses mixing) into `ast.Expr.parameter` and keeps
   the highest number. `parser.parse` refuses a statement with a
   parameter unless it is `PREPARE`; `parsePrepared` (`EXECUTE`, and
   interfaces) allows them in queries and DML only, as `PREPARE` does.
   `PREPARE`, `EXECUTE` and `DEALLOCATE` are a statement's first word
   only. `Session.prepared` holds `Prepared`s (name, text, types, a
   query's columns, in an arena each); `DEALLOCATE` is run before any
   transaction, `PREPARE` inside one (`prepareStatement`, after the
   binder `Env` is made), `EXECUTE` by `executePrepared`, which parses the
   kept text from `<spaces as long as the EXECUTE text and a newline><text>`
   and runs it through `runParsed` with `Env.parameters` and the binder
   text `<EXECUTE text>\n<text>`. Preparing binds twice: first with
   unfixed parameters as untyped placeholders (`VARCHAR` constant `''`,
   `bound.Expr.parameter` set), which `coerce` and `adaptTo` turn into a
   typed NULL constant while fixing `Parameters.types` (`fixParameter`;
   next to a decimal `DECIMAL(38,s)`), unfixed ones then `VARCHAR`;
   second with all fixed, for the result columns. Executing, a
   parameter binds its value once per binder (`Binder.parameter_values`)
   through `constantExpr` and `parameterConversion` (a quoted literal as
   one of the type, else assignment rules). `Session.prepare` runs the
   same path under the name `""` (which no user can write) and pops it.

39. Flight SQL updates and prepared statements (`flight-sql`, change
   `flight-sql-prepared-statements`): `DoPut` gets the whole body
   (`flight_sql.Service.doPut`: `FlightData` messages, the first one's
   descriptor names the command; schema and batches read by
   `readParameters`). `CommandStatementUpdate` runs one statement unless
   `Session.returnsRows` (parse only) says it returns rows, and answers
   `Result.count` (set by `countResult`; 0 without one). The actions
   `CreatePreparedStatement`/`ClosePreparedStatement` keep a
   `session.Prepared` from `Session.prepare` under a handle (`h` and 16
   hex digits) in the token's `sessions.Entry` (`addHandle`,
   `findHandle`, `closeHandle`; `PreparedHandle.bind` copies the bound
   values). `server/params.zig` turns Arrow arrays into
   `session.ParameterValue` rows (a `Utf8` value is untyped, read like a
   quoted literal; every buffer read is bounds-checked). The binder takes
   them as `Env.Parameters.constants`: `runPreparedValues` writes their
   text as the first line of the binder text (spans point there) and
   copies strings into the statement arena. `Session.openPrepared` serves
   `GetFlightInfo` of `CommandPreparedStatementQuery` (the reply shared
   with statement queries, `replyOpened`); `Session.executeRows` runs
   `CommandPreparedStatementUpdate` once per row, several rows inside
   `BEGIN`/`COMMIT` when no transaction is open (a failing row rolls all
   back). A statement update is answered before its request stream ends
   (`http2.Handler.early`, `flight_sql.answersEarly`; the stream is
   `early`, later data is dropped).

40. Flight SQL metadata (`flight-sql`, `sql-admin`, change
   `flight-sql-metadata`): `metadata.Request.decode` turns the metadata
   commands into a `Request` (null for any other command);
   `GetFlightInfo` answers `Request.fields` with the command as ticket
   and `total_records` -1, and `DoGet` runs `metadata.answer` under the
   entry's `call_lock`: catalogs, schemas, tables and primary keys are
   `Session.execute` of queries over `information_schema` (`Where`:
   values as literals with `'` doubled, patterns through `LIKE`, whose
   default escape `\` and case-sensitive match are the protocol's;
   absent filters add nothing, so the catalog `""` matches nothing),
   their cells copied (`Cell`) before the result is freed, the table
   types filtered in Zig. `include_schema` opens `SELECT * FROM
   "c"."s"."n"` per object with `Session.open` (bound, released at once)
   for `results.fields`, nullability from `information_schema.columns`.
   `metadata.build` makes the arrays (`utf8`, `binary`, `int32`,
   `uint8`, `bool`, a list of `utf8`) per batch of 2,048 rows. Keys are
   `information_schema.table_constraints` and `key_column_usage`
   (`introspection.keyName`: table, columns, `_pkey`/`_key`; the primary
   key first).

41. Bulk ingest (`flight-sql`, change `bulk-ingest`): `DoPut` of
   `CommandStatementIngest` (`flight_sql.Service.bulkIngest`) refuses a
   transaction id, `temporary` and missing or `UNSPECIFIED` options
   first, reads the schema and batches (`readStream`; a dictionary batch
   or a type the IPC reader lacks is a `type` error), maps the fields to
   SQL types (`server/ingest.zig`'s `columns`, nested types interned in
   `db.lists`; `UInt64` as `DECIMAL(20,0)`, `FixedSizeList(n)` as an
   array, `arrow.uuid` as `UUID`) and checks every array of every batch
   (`readers`: buffer sizes, offsets, child lengths, values in range,
   map keys) before building `Node` readers whose `get` cannot fail (a
   list or map gives a `ListRef` over the child node, a struct a
   `StructRef`). `Session.ingest` (`RunMode.ingest`, `runIngest`, its own
   transaction or the open one with mark and restore) copies the
   batches into a `Version` (`session/ingest.zig`'s `buildStream`),
   looks the target up (`resolveName`) and runs generated SQL through
   `ingestStatement`: `DROP TABLE` for `REPLACE`, `CREATE TABLE` with
   every column's type text, `INSERT INTO <target> (<fields>) SELECT *
   FROM "ingest stream"`. While that runs, `Session.ingest_stream` is set
   and `Held.find` resolves the unqualified name `ingest stream` to the
   version as a system table; targets are always written with catalog
   and schema, so a user table of that name is never shadowed.

42. CLI client mode (`cli-shell`, change `cli-client-mode`): `cli/run.zig`
   reads `--connect`/`--password` (refusing `--data-dir`/`--config` with
   `--connect`, ignoring their variables), parses the address with
   `server.client.Address.parse` and takes the password from the option,
   `Io.password` or `Io.secret` (`terminal.Interactive.readSecret`: `ECHO`
   off, canonical mode kept). `server.Client.connect` signs in once; the
   script runner and the shell take a `shell.Runner` (`Runner.local` over a
   `Session`, or `executeRemote` over the client), so splitting, printing
   and stopping at failures are one code path. `Client.execute` sends
   `GetFlightInfo` of a `CommandStatementQuery` and `DoGet` of its ticket
   (every statement kind: the server runs non-queries at `GetFlightInfo`),
   reads the schema and batches with `ingest.columns` (`null_type`) and
   `ingest.readers`, and builds the `Result` with `session.ingest.resultOf`
   in the client's own `types.ListTypes`, the zone from the first
   `TIMESTAMP WITH TIME ZONE` field through its own `types.Zones`. A
   status text `Error [<category>]: ...` becomes a `Failure` again
   (`client.parseFailure`); any other status, and connection errors, are
   `io` failures naming the URI; after an HTTP/2 error the client is `lost`.
   `close` sends `CloseSession`. `grpc+tls://` (`Address.tls`) loads the
   roots first (`--tls-ca`/`SCRATCHDB_TLS_CA` through
   `Bundle.addCertsFromFilePath`, else `Bundle.rescan`), then runs
   `tls.lib.client` (host as server name, ALPN `h2`) and HTTP/2 over its
   cleartext reader and writer; a refused certificate (an error whose name
   contains `Certificate`) becomes `the server's certificate is not
   trusted (...)`.

43. Users and sign-in (`users`, change `users-and-sign-in`): the parser
   reads `CREATE USER [IF NOT EXISTS] name [WITH] PASSWORD '...'`,
   `ALTER USER name [WITH] PASSWORD '...'`, `DROP USER [IF EXISTS] name`
   and `SHOW USERS` (`user` and `password` stay names elsewhere; `ALTER`
   is read only before `USER`). `runParsed` runs them before any
   transaction, as `SET GLOBAL` (`session/users.zig`: `create`, `alter`,
   `drop`; `drop` refuses `Session.user`). Users are a
   `storage.saved.Saved` map of name to PHC string
   (`std.crypto.pwhash.argon2.strHash`, argon2id,
   `Database.password_params`: m=19 MiB, t=2, p=1; tests set
   `users.test_params`, or debug builds spend 130 ms a hash): the main
   catalog's `Directory.users` (`saveUser`: a log record of the change
   `user`, tag 10, a null hash dropping it; the catalog file's `users`
   object), else `Database.memory_users`; attached catalogs' users are
   ignored. Names compare ASCII case-insensitively (`users.find`) and keep
   their spelling. `Held.source` lists them for
   `information_schema.users` (`user_name` only, in every catalog).
   `binder.Env.user` (`Session.user`, null in the local CLI) folds
   `current_user`/`session_user` like the clock words.
   `server.sessions.Registry` holds a `users.Credentials` (a dummy hash
   made at `Server.init`); `handshake` copies the stored hash under the
   lock (`Database.userHash`), verifies outside it, verifies the dummy for
   an unknown name (same time, same message `password authentication
   failed for user "<name>"`), and opens `Database.sessionAs(<stored
   spelling>)`. `serve` calls `Database.firstAdmin` (the user
   `scratchdb`, with `SCRATCHDB_PASSWORD` or a generated password) only
   when `hasUsers()` is false; `--connect` signs in as `--user`, else
   `SCRATCHDB_USER`, else `scratchdb` (`server.client.default_user`).

44. Privileges and roles (`privileges`, change `privileges-and-roles`):
   everything lives in access stores (`session/access.zig`), one
   `storage.saved.Saved` map per catalog: `Directory.access` (log change
   `access`, tag 11; the catalog file's `access` object), or
   `Catalog.memory_access` without a data directory. Keys are a kind and
   lower-cased, length-prefixed parts (`access.key`, `access.decode`):
   `role/`, `admin/`, `member/<role>/<member>` (main catalog only),
   `owner/schema/`, `owner/object/`, `grant/catalog|schema|object/.../
   <grantee>` with the letters `siudc` as value; `format` marks a store
   written by this version (`Database.markAccess` before the first user
   or role; `migrateAccess` makes the users of a store without it admins
   at opening). `access.rightsOf` gives a statement's `Rights` (null user:
   everything; an admin; else the lower-cased names whose grants count:
   the user, `public`, the closure of its memberships). `runParsed`
   refuses admin-only statements first (`requireAdmin`); user and role
   statements, `GRANT` and `REVOKE` run outside transactions
   (`grantStatement` resolves objects in a `Transaction` of its own,
   never committed, so they see the committed catalogs; each object's
   entries go to its own catalog's store). `Database.commit` takes the
   session's user: `access.commitPairs` gives owners of names new in the
   next snapshot and drops the entries of names gone, written in the
   commit's own log record (`Directory.commit`'s `access`). An object
   the transaction created (absent from its part's `base`,
   `access.createdSince`) is the session's. DDL checks are in
   `session.zig` (`mayCreate`, `mustOwn`, `mustOwnSchema`); reads and
   writes in the binder through `Env.access` (null for admins, and while
   `Session.unchecked` is set, which Flight SQL's `include_schema` uses):
   `checkAccess` in `tableRef` (not for a DML target, `positions_target`;
   not for system tables), `insert`, `dml`, `merge`, and `checkFiles` in
   `parquetFiles`. `Binder.acting` is `.owner` of a view while
   `viewQuery` binds it (`ViewInfo.owner`, null for a view of no one: an
   admin's rights), and a `permission` error inside gets the view's
   prefix. `Held` implements the callbacks and `introspection.Access`
   (owners, `visible`); `Held.source` lists roles, memberships and the
   grants the rights see (`access.grants`). `SHOW GRANTS` and `SHOW
   ROLES` are queries over `information_schema`.

45. File access (`privileges`, change `file-access`): the binder checks
   every file it opens through `Env.Access.files(who, path, mode)`
   (`Binder.checkFile`): `parquetFiles` checks a glob's fixed directory
   (`fs.glob.parse(...).dir`) before listing and every matched file
   after, `bindCopy` the target. `Held.accessFiles` allows admins and
   views of admins or of no one; for anyone else it builds a
   `files.Policy` once per statement (the directories of
   `file_read_directories`/`file_write_directories` and the protected
   ones, every open catalog's `Directory.path` and `temp_directory`, each
   lexical and real) and `Policy.check` compares the path as written
   (absolute, normalized), then its real form (`files.realOf`: a missing
   path through its longest existing ancestor, dangling links followed),
   by whole components. `Env.access` is null for admins and the local
   CLI, so they are never checked.

46. Cancelling statements (`query-execution`, change
   `statement-cancellation`): `exec/cancel.zig`'s `Cancel` holds a
   `Reason` (atomic, the first request wins: `timeout`, `killed`,
   `client`) and an optional deadline on the awake clock; `requested`
   turns a passed deadline into `timeout`, `check` into the `cancelled`
   failure. `Session.run` reads the clock before taking the lock and
   makes the token in the statement's activity record (item 47) and,
   once it holds the lock, sets its deadline from the session's
   `statement_timeout` (`setTimeout`)
   (`settings.View.statementTimeout`, milliseconds; `parseTimeout`,
   `cancel.formatMillis`), as `Session.cancel` while it runs;
   `runInTransaction` checks it on entry and puts it into
   `pipeline.Env.cancel`. Checks (`Exec.check`): `Stage.push`, the
   `Checked` sink `pipeline.run` puts in front of the statement's sink
   (also when it answers `stop`), each run of `runRecursive`, and
   `join.Probe.flush` (`Join.cancel`, set where joins are made). A
   streamed query's `stream.Buffer.token` makes `put` wait with
   `waitTimeout` until the deadline and stop. Statements that never
   reach `runInTransaction` (`SET`, `SHOW`, `LOAD`, `CHECKPOINT`, users,
   grants, transaction statements) are not checked, and nothing checks
   after it returns, so a commit is never stopped. Flight SQL answers
   `cancelled` with `CANCELLED`.

47. Sessions, running statements and `KILL` (`sql-admin`, change
   `sessions-and-kill`): `Database.activity` (`session/activity.zig`)
   lists `SessionRecord`s (`Session.record`, made by `Database.session`,
   `sessionAs` and `sessionFor`, the server's, with the client's address
   from `http2.Connection.remote`; out of memory by the first statement)
   and `StatementRecord`s, each owning its statement's `Cancel` token
   and a copy of its text; records and the lists are allocated through
   `AccountingAllocator.unlimited`, which counts but never refuses, so a
   statement under a used up limit still gets its limit failure.
   `Session.run` adds the record before taking the database lock
   (`addStatement`) and ends it at its end (`Database.endStatement`),
   unless the statement became a bound `Query`, which ends it in
   `deinit`; the record points to the query's buffer (`waiting` while
   `put` waits) and is `unstarted` until `Query.stream`. The activity's
   mutex is taken under the database lock, never the other way round,
   and a buffer's mutex under it. The token counts rows (the `Checked`
   sink) and memory: `exec.cancel.current` (thread-local) is set by
   `Session.run`, `Query.produce` and every task a statement starts
   (`parallel`'s workers, `workers.Workers`, `writes.Ahead` slots), and
   the accounting allocator adds each allocation's size to it; a chunk
   handed to a consumer leaves the count. `KILL` (`ast.Kill`, a
   statement's first word) runs before any transaction
   (`killStatement`): `Activity.kill` treats an id the viewer does not
   see as unknown, requests `.killed` and wakes the buffer, or for a
   session sets `killed`, unlists it and stops its statements;
   `Session.run` then rolls the transaction back and fails every
   statement. Flight SQL's `dispatch` closes the token of a killed
   session and answers `UNAUTHENTICATED`.

48. Flight SQL limits (`flight-sql`, `sql-admin`, change
   `flight-sql-limits`): the global settings `ticket_timeout`,
   `stream_timeout`, `idle_session_timeout` (timeouts as
   `statement_timeout`, `Setting.isTimeout`) and `max_sessions`
   (`Value.count`) are copied into `Database.limits` (atomics) by
   `applyServerLimits`, which `applyMemoryLimit` calls wherever globals
   change. `dispatch` parses `grpc-timeout` (`grpc.parseTimeout`) into
   `grpc.Call.deadline` and sets the request stream's `stall_ns` and
   `deadline`; `http2.Connection.sendData` waits for window at most
   until the earlier of "now + `stall_ns`" (per wait) and the deadline,
   then resets the stream with `CANCEL` (`error.StreamClosed`). Every
   `call_lock` is taken through `Service.lockFor`, which sets
   `Session.call_deadline`; `Session.run` copies it into
   `Cancel.call_deadline` (reason `deadline`; `Cancel.wakeAt` is the
   earlier of both deadlines, which `stream.Buffer.put` waits for), and
   `DoGet` moves a bound query's to its own call (`Query.limitTo`).
   `statusIn` answers `cancelled` after the call's deadline as
   `DEADLINE_EXCEEDED`. `Entry.take` lists a query in `Entry.streaming`
   until `endStream`; `cancelTicket` (`CancelFlightInfo`) drops a held
   ticket or calls `Query.cancelByClient`. Held results keep `since`,
   entries `last_active` (set by `acquire` and `release`);
   `Server.expireLoop` (a task in `acceptors`, ended by the event
   `ended`) runs `Registry.expire` every 250 ms. `Registry.handshake`
   checks `max_sessions` before and when adding the entry, sleeps
   `delayFor(failures) × delay_unit_ns` for its host (`hostOf`,
   `attempts`), and checks the password under `checks`, a semaphore of
   `max_checks` (4) permits.

49. `ALTER TABLE` (`table-storage`, `catalog`, `persistence`, change
   `alter-table`): `ast.AlterTable` holds the name, `if_exists` and its
   `ast.AlterAction`s (`ALTER` is read only before `TABLE` or `USER`;
   `RENAME TO x` is a table rename unless `to TO name` follows, a
   column named `to`). `runInTransaction` runs `alterTable` with the
   statement's binder and pipeline `Env`s: `targetOf`, `mustOwn`,
   `writable`, then `session/alter.zig`'s `Working` applies the actions
   to a copy of the old definition (each column's source: `old` index,
   `converted` expression text, or `added`; defaults checked by
   `binder.checkDefault`, types by `binder.bindTypeName`; a retyped old
   column takes `next_field_id`). Columns carry Iceberg field ids
   (`exec.table.Column.field_id`, 0 in a `Definition` meaning "by
   position"; `Table.next_field_id`), which `stored.File.open`,
   `tables.columnSpecs`, `tables.open` and the catalog file use. With
   `keepsLayout` (same field ids in order) `checkKeptRows` runs
   generated queries (`firstRow`) for tightened `NOT NULL` columns and
   added keys, `buildKeys` fills the new table's indexes, and the new
   `Table` (same id, `committed` false) takes the old version; otherwise
   `rebuildQuery` (`SELECT "a", CAST((expr) AS <type>) ... FROM
   "c"."s"."t"`, types written by `{f}`) is bound and run by
   `insertRows` into an empty version, `type` failures prefixed with the
   converted columns. The old name is removed from the work first. Views
   (`viewsBefore`): with renames, every view of the catalog is bound
   (`SELECT * FROM` it, access off) with `binder.Env.watch` (a
   `binder.Watch`), whose `tableRef`/`findColumn` record edits inside
   the watched view's text (a table name as `new AS old`, a bare select
   item as `new AS old`, other references as `new`); `Watch.apply`
   rewrites the text and `viewsAfter` puts new `View`s in, then binds
   every view that bound before (a failure is `binding`, "would fail").
   `access.commitPairs` copies a renamed table's owner and grants
   (`renamedFrom`, by id). `changes.compute` finds a table of an old id
   under a new object and logs `alter_table` (tag 12: the definition
   with field ids, `next_field_id`, keys, `keep_rows`) after the old
   name's `drop_entry`, then the rows (a difference with `keep_rows`,
   else all); a table created and altered in one commit gets
   `create_table` then `alter_table`. Replay keeps the tables dropped in
   a record (`State.dropped`) for `alterTable`. Checkpoints write a table
   whose `tables.shapeOf` (field ids, names, `NOT NULL`, types) changed:
   `tables.write` commits `schemaOf` and `sqlTypes` as the new schema and
   properties, without a snapshot when no file changed
   (`iceberg.Change.snapshot`). `DESCRIBE` reads `bound.TableScan`'s
   `defaults` and `keys`; `SHOW CREATE` (`showCreate`) prints
   `alter.createTableText`/`createViewText`.

50. `EXPLAIN` (`query-execution`, change `explain`): `EXPLAIN` is a
   statement's first word only; `Parser.explain` reads `ANALYZE`, or an
   option list when the `(` does not start a query (`queryAhead`, or `(`
   again), then any statement (`ast.Explain`). `runInTransaction` runs
   `explainStatement`: it binds the inner statement by its kind (a query,
   `bindInsert`, `bindDelete`, `bindUpdate`, `bindMerge`,
   `bindCreateTable` with a query, `bindCopy`; anything else is the
   `binding` error `explainRefused`) and, for a write, makes the
   `explain.Top` row (`insert`/`upsert`, `delete`, `update`, `merge`,
   `create table`, `copy`). `exec/explain.zig`'s `build` walks the plan
   level by level as `runQuery` builds it (limit, sort and `DISTINCT ON`,
   distinct, the unnest and window stages, the first stage, aggregation,
   the source; a stage that neither filters nor computes is left out),
   expressions as their spans (`exprIn`: one without text of its own is
   `#n`, its input's column name, a constant's value or `(generated)`),
   names from `bound.TableScan.name`/`names`, `bound.Parquet.names`,
   `bound.Cte.name`; it predicts a scan's threads from `scan.morsels`/
   `stored.morsels`. Under `ANALYZE` the session sets
   `Session.explain_profile` (an `exec.profile.Profile`), which
   `runInTransaction` puts into `pipeline.Env.profile` and
   `spill.Spill.written`; a query runs into a counting sink outside the
   lock, a write through `runInTransaction` with a scratch `Result`.
   `runQuery`, `runJoin`, `runLateral`, `runSetOperation`,
   `runRecursive`, the subquery runner and each parallel worker
   (`workOrFail`) put `profile.Edge`s between operators (`wrap`: none
   without a profile), counters keyed by (bound object, `Op`); breakers'
   `finish` and leaf sources time themselves; `Run.region` records threads
   and morsels on the scan level's counter. `pipeline.run` keeps a copy of
   the first plan (`Profile.plan`) and its top query's address
   (`Profile.root`), which the builder maps the copy's top level to.

Pitfalls:

- **A plan on the stack:** callers of `pipeline.run` often hold the
  `bound.Plan` in a local or a by-value parameter (`changeStatement`'s
  `DmlPlan`), so anything that keeps the plan past the call keeps a copy
  of the struct; its parts live in the statement's arena. `EXPLAIN
  ANALYZE` of a `DELETE` crashed reading a dangling `*const Plan`.
- **A database's backing allocator and threads:** parallel regions
  allocate from the session's accounting allocator on several threads,
  so the backing allocator must be safe for threads (`std.process.Init.gpa`
  and `std.testing.allocator` are); an `ArenaAllocator` is not, which is
  why the recursive part of a recursive CTE runs on one thread.
- **A plaintext client of a TLS server:** tls.zig reads the HTTP/2
  preface `PRI * HTTP/2.0` as a record header announcing 8,264 bytes and
  waits for them while the client waits for an answer; the server peeks
  at the first bytes and closes unless they start a handshake record.
- **Blocking socket writes cannot time out:** std's threaded `Io`
  treats `EAGAIN` from a blocking socket write as a bug (`errnoBug`), so
  `SO_SNDTIMEO` cannot bound a write; `stream_timeout` bounds only the
  wait for HTTP/2 window (change `flight-sql-limits`).
- **A stopped server still listens:** `Server.stop` ends the accept
  loop, but the listening socket stays bound until `Server.deinit`; a
  client that connects in between gets a connection that nobody accepts,
  and the client (which has no timeout) waits forever. A test of "no
  server" frees the server first.
- **`reuse_address` is also `SO_REUSEPORT`:** `IpAddress.listen` with
  `.reuse_address = true` sets both on POSIX, so two of our own
  listeners may bind one port (on macOS `0.0.0.0:p` and `[::]:p` both
  succeed); a port taken by another process still fails. `listen.parse`
  refuses an entry repeated with the same address and port for that
  reason.
- **`createDirPath` and symbolic links:** `std.Io.Dir.createDirPath`
  checks an existing part of the path without following symbolic links,
  so it fails with `NotDir` for `/tmp` on macOS (a link to
  `/private/tmp`) and for anything under it; `spill.makeDir` creates the
  parts itself and opens an existing one to check it is a directory.

- **Positional file writers:** `std.Io.File.writer` is positional;
  set `fw.pos` before streaming and flush before writing elsewhere in
  the file. The log streams a record's payload after the space of its
  header, then writes the header with `writePositionalAll`, so a crash
  in between leaves a zero or short header, which replay treats as a
  torn tail.
- **Iceberg data files come back newest first:** a new version lists
  its new manifest first, so `tables.load` sorts data files by
  sequence number, or row order changes after a second checkpoint.
- **Iceberg paths are absolute:** a data directory that was moved holds
  metadata naming the old place; `iceberg.Table` relocates paths under
  the location its metadata names (`moved_from`).
- **Storage tests and the import direction:** `storage` cannot import
  `session`, so its tests build snapshots by hand
  (`src/storage/tests.zig`); scenarios that need SQL are session tests
  or `.slt` files with `load`/`restart`.
- **`std.Io.File.Atomic`:** `createFileAtomic(.{ .replace = true })` is
  required before `Atomic.replace` (it asserts otherwise); on Linux
  without `replace` the file is an unnamed `O_TMPFILE` that `link`
  materializes (failing with `PathAlreadyExists`), on macOS a file named
  by 16 hex digits in the target's directory, deleted by `deinit`. Call
  `deinit` after a successful `link`/`replace` too.
- **Zig 0.17 build API:** optimize modes are lower-case (`.debug`, `.safe`,
  `.fast`, `.small`; `-Doptimize=small`), and `main` takes a
  `std.process.Init` that provides the allocator, arguments and `io`.
- **Mixed `strip` settings crash the compiler:** Zig 0.17.1 segfaults in
  release modes when the modules of one executable differ in `strip`. Every
  module in `build.zig` sets `strip = optimize != .debug`.
- **Standard streams need streaming I/O:** `std.Io.File.writer`/`reader`
  are positional; for stdin, stdout and stderr use `writerStreaming` and
  `readerStreaming`, or processes sharing one output file overwrite each
  other's output.
- **Out of memory is reported without allocating:** the failure uses static
  strings; anything else would fail too. The memory limit's failure
  (`limitFailure`) does the same.
- **The limit counts results:** a `Result` is allocated through the
  accounting allocator, so a test that sets a small `memory_limit` and
  then reads many rows fails at the limit; `RESET GLOBAL memory_limit`
  at the end of a test file's limited part keeps later records apart.
- **Parquet strings point into page bytes:** string views from the scan
  reference the file buffer, a column reader's decompressed page or its
  copies of long `DELTA_BYTE_ARRAY` strings, which are freed after the batch
  has been pushed (`ColumnReader.releaseRetired`), or its dictionary page,
  freed with the reader. Anything that keeps strings beyond a push copies
  them, as sinks do.
- **Unsigned Parquet columns:** `UINT_8`/`UINT_16`/`UINT_32` (`INT32`)
  and `UINT_64` (`INT64`) are read as the next wider signed type
  (`SMALLINT` ... `DECIMAL(20,0)`): the raw value is reinterpreted as
  unsigned and checked against the annotation's range
  (`Column.Supported.integer`, the `*_to_*` kinds in `file.zig`; a value
  outside it is a corrupt file). Their deprecated `min`/`max` statistics
  were written in signed order by old writers and are never used; their
  `min_value`/`max_value` are read as unsigned. pyarrow writes no
  deprecated statistics for them at all.
- **Parquet dates and times:** `Column.Supported.temporal` names the
  stored unit; values and statistics convert through
  `metadata.temporalValue` (nanoseconds round half up to the later
  instant, `floor((ns + 500) / 1000)`), and a value outside the years 1
  to 9999 fails with `execution` naming the column. pyarrow writes
  `TIME` and naive `TIMESTAMP` with `isAdjustedToUTC=false`; UTC-adjusted
  ones stay unsupported until step 5.3. `INT96` (Impala) is 12 bytes:
  nanoseconds of the day, then the Julian day (2,440,588 is 1970-01-01);
  its statistics are never used.
- **What the Parquet reader reads:** data pages v1 and v2, a dictionary page
  per chunk (decoded once, then indexed), and every current value encoding,
  each chosen per page (`ValueDecoder` in `src/parquet/file.zig`); codecs in
  `src/parquet/codec.zig`. Brotli (`src/parquet/brotli.zig`, RFC 7932)
  decodes a whole page into its output buffer, without a ring buffer;
  its 122,784-byte static dictionary is embedded Brotli-compressed
  (`brotli_dictionary.bin.br`, which makes no dictionary reference),
  unpacked on first use into `Database.brotli` and passed to every
  `ColumnReader` through `pipeline.Env.brotli` (without it a Brotli page
  fails with `internal`). Bytes after the last meta-block are refused,
  as the `brotli` CLI does. The deprecated `LZ4` codec is read as Arrow
  C++ does: Hadoop frames (8-byte big-endian lengths, each block on its
  own) if they fill the page exactly, else one raw LZ4 block. `UUID`
  (`FIXED_LEN_BYTE_ARRAY(16)`) and `INTERVAL` (`FIXED_LEN_BYTE_ARRAY(12)`,
  converted type 21: months, days, milliseconds, unsigned little-endian;
  months or days above `i32` fail with `execution`) never use their
  statistics' bounds. Nothing is allocated in proportion to counts a
  page header declares: delta byte arrays are decoded in two streaming
  passes (check, then read).
- **std decompressors:** `std.compress.zstd.Decompress` in direct mode needs
  `min(window, 128 KiB)` free bytes after the output in its writer, so zstd
  pages are decoded into a buffer with that headroom and shrunk;
  `verify_checksum = true` panics (not implemented in std). `std.compress.flate`
  reads but does not check the gzip trailer: `codec.zig` checks CRC32 and
  length of every member.
- **Parquet page quirks of real writers:** v2 pages keep levels outside the
  compressed section, and a compressed section may be empty (not a valid
  Snappy stream: do not decompress it). Old Impala and parquet-mr files name
  `BIT_PACKED` as the repetition-level encoding (and for required columns
  the definition-level one), where no levels exist: ignored. Some v2 pages
  of flat columns carry a few bytes of repetition levels anyway
  (`rle_boolean_encoding`): skipped. `dictionary_page_offset` 0 means none.
- **Parquet files from pyarrow:** an empty table is written as one row group
  of 0 rows whose column chunks have `data_page_offset` 0; the reader skips
  chunks without values instead of checking their offsets.
- **A default's spans:** spans must point into the text the binder
  holds, but a default's text is not part of the `INSERT`. So
  `insertDefaults` parses `<spaces as long as the statement> SELECT
  <default>` and binds it with the statement's text plus ` SELECT
  <default>` as `Binder.text`. Anything that re-parses stored SQL text
  inside a statement needs the same arrangement, and the plan must carry
  the grown `Binder.text`, since execution errors quote spans (a view's
  `6 / (a - 2)`).
- **A bound plan points into its text:** literals and the spans error
  messages quote are slices of the statement's text, so a plan that runs
  after its caller's text is gone (`Session.open`'s `Query`) keeps a copy;
  without it a constant `LIKE` pattern read garbage at `DoGet`.
- **The catalog's first snapshot:** `Database.current` is made by the
  first statement that is not `SET`/`SHOW`/`RESET`/`LOAD`, a plain
  `SELECT 1` included, so a test that compares `bytesUsed` runs one
  statement before measuring.
- **Every session ends with `deinit`:** it rolls back an open transaction,
  and `Database.deinit` asserts (in safe builds) that no session is left.
  Sessions on several threads need a thread-safe backing allocator
  (`std.testing.allocator` is one).
- **`END` is reserved:** it closes `CASE`, so `SELECT 1 AS end` is a
  syntax error (as in PostgreSQL); `BEGIN`, `COMMIT`, `ROLLBACK`, `ABORT`,
  `START`, `SAVEPOINT` and `RELEASE` are names everywhere but as a
  statement's first word.
- **`sameExpr` and volatile functions:** `joins.splitOr` takes a
  conjunct out of an `OR` when `bound.sameExpr` finds it in every branch,
  and `GROUP BY` matching relies on it too. No function is volatile yet;
  when one is (`random()`), `sameExpr` must not treat two of its calls as
  one.
- **Comptime floats:** `0.1 + 0.2` written as constants is computed at
  compile time in higher precision (`0.3`); tests of floating-point
  behavior need runtime values (`var a: f64 = 0.1; _ = &a;`).
- **Fuzzing needs LLVM:** Zig's own x86_64 backend, the debug default on
  x86_64, ignores `-ffuzz`: the test binary has no coverage instrumentation,
  the fuzzer runs blind, and the report fails with `corrupted coverage
  file ...: pcs_len was zero`. So the unit tests in `build.zig` set
  `use_llvm = true`. aarch64 uses LLVM by default, so a Mac does not show it.
- **Test runs are cached:** `zig build unit` reports `cached` when nothing
  changed; to see test counts, change an input (e.g. `-Dbatch-size=2047`;
  one window test counts rows per batch and fails at that size, which
  says nothing about the change under test).
- **Parquet list columns:** a list column is one leaf with repetition and
  definition levels; its chunk's `num_values` counts levels, not rows, and
  its statistics describe the elements (`null_count` counts NULL
  elements), so the scan never prunes on them. v1 pages may continue a row
  on the next page. pyarrow's `compression="lz4"` writes `LZ4_RAW`, and
  pyarrow writes three-level lists (`list`/`element`); the legacy forms
  come from rewriting the footer (`lists_legacy_footer` in
  `scripts/fixtures.py`). In SQL logic tests, list columns take the type
  letter `?`, `BYTEA` columns `T`.
- **`dlopen`:** pass an absolute path (for a name without a slash it searches
  the library path, not the working directory); open with `RTLD_NOW` so
  missing symbols fail at `LOAD`, not mid-query, and `RTLD_LOCAL` (Linux has
  no such flag field: it is the default); the same file gives the same
  handle under any spelling of its path, which is how a repeated `LOAD` is
  recognized. `std.DynLib` is not used: it opens lazily and its `close`
  reaches `unreachable` when `dlclose` fails. Two databases loading one
  library share its globals, so an extension must not keep per-database
  state in globals (the host passes its context with every call). macOS
  `dlopen` accepts an executable; Linux refuses it ("cannot dynamically load
  executable").
- **`builtin.link_libc` on macOS:** true for every native macOS build
  (libSystem), so the extension loader is compiled in; only the static
  musl build lacks it.
- **Zone files and case:** macOS file systems are case-insensitive, so
  opening `europe/berlin` succeeds and would show the wrong spelling;
  `Zones` resolves names component by component against directory
  listings instead. `/etc/localtime` on macOS links to
  `/var/db/timezone/zoneinfo/<zone>`, so the zone is the part after the
  last `zoneinfo/`. `zic -b slim` files end their transitions early: later
  instants need the footer's POSIX rule, whose times may be negative or
  beyond 24 hours.
- **A per-batch arena that only grows:** `reset(.retain_capacity)`
  keeps the largest batch's capacity for the operator's life (a cast to
  `VARCHAR` takes about 400 bytes a row, so ~1 MB a batch); a spilling
  operator counts it as held. `retain_with_limit` instead frees and
  allocates every batch, which the debug allocator makes ten times
  slower.
- **Allocations per run cost in debug builds:** Zig's debug allocator
  records a stack trace per allocation, which on macOS means DWARF
  unwinding, about 30 µs each. A recursive part that set up its pipelines
  from the session allocator took 0.3 ms per run in debug (2 µs in
  release), so 1,000,000 runs took minutes; it now allocates from an
  arena reset per run. Code that runs a pipeline many times per statement
  should do the same. The unit tests and the SLT runner record no stack
  traces (see "How the gate stays fast"), so a test does not show this.
- **Connecting to 127.0.0.2 on macOS:** only 127.0.0.1 is configured on
  macOS's loopback interface, so a connect to 127.0.0.2 waits for the
  75-second connect timeout (Linux routes all of 127/8 to loopback and
  refuses at once); `std.Io` has no connect timeout yet (it panics with a
  TODO). The serve process checks test "not reachable on other addresses"
  on Linux only.
- **A kept build side outlives the join that fills it:** `join.Build`'s
  lists grow with the build's own `gpa` (the runner's), never the join's,
  which may be a per-run arena.
- **`Database` is returned by value:** anything set up in `Database.init`
  must not capture `&db.accounting`; the zone cache therefore allocates
  through the backing allocator.
- **No `**` operator:** Zig 0.17 has no array repetition operator (`"ab" ** 3`
  is a syntax error); build repeated strings with a comptime loop, or
  `@splat` for an array of one value.
- **An array literal that reads its own target:** `d.last = .{ x,
  d.last[0], d.last[1], d.last[2] }` writes the target's slots before it
  reads them (result location semantics), so the values shift wrongly;
  copy first (`const prev = d.last;`). The Brotli distance ring buffer
  hit this.
- **Terminal mode switches keep input:** the shell enters raw mode per
  line and leaves it while a statement runs; `tcsetattr` uses `.DRAIN`
  (TCSADRAIN), never `.FLUSH` (TCSAFLUSH), which discards input that has
  arrived but is not read yet and so cut pasted multi-line statements off
  after their first lines. `script` pipes deliver input in one read and do
  not show this; a pty driver that writes the paste in small chunks
  without reading the shell's output does.
- **The interactive shell on a real terminal:** `zig build test` drives the
  shell and editor through readers and writers; to try raw mode by hand
  without a terminal, run the binary on a pseudo-terminal with `script`
  (`(sleep 0.5; printf 'SELECT 1 AS a;\r.quit\r') | TERM=xterm script -q
  /dev/null zig-out/bin/scratchdb`), and always end the input with `.quit`,
  or the shell waits for more.

## Client protocol notes

What real clients do, independent of the engine. Details in the archived `design.md` files.

- **Server:** install signal handlers before announcing that the server is
  ready, or a signal sent right after the announcement is lost.
- **Waking `accept`:** on macOS, `shutdown` of a listening socket does not
  end a blocked `accept`; connect to the listener instead.
- **Flight SQL:**
  - Send results without view types (`Utf8View` → `Utf8`, `BinaryView` →
    `Binary`, also nested), for clients such as the Arrow JDBC driver.
  - Basic credentials must be decoded with or without base64 padding, because
    ADBC's Go client sends them unpadded.
  - ADBC's `Handshake` carries no request message (HEADERS, then an empty
    DATA frame with `END_STREAM`): do not wait for a `HandshakeRequest`.
    It reads the token from the response header `authorization: Bearer ...`.
  - At connect ADBC asks `GetSqlInfo` for `FLIGHT_SQL_SERVER_TRANSACTION`
    and reads it from the union member `int32_bitmask`: 1 makes it call
    `BeginTransaction`, 0 (`NONE`) makes it warn "Cannot disable
    autocommit" and go on.
  - ADBC's `cursor.execute` first tries the action
    `CreatePreparedStatement` and falls back to `GetFlightInfo` with a
    `CommandStatementQuery` on `UNIMPLEMENTED`; `close()` sends the action
    `CloseSession`, then `GOAWAY`. With parameters it binds them by
    `DoPut` with `CommandPreparedStatementQuery` (one row) or runs
    `CommandPreparedStatementUpdate` (`executemany`: all rows in one
    batch).
  - The Flight SQL JDBC driver prepares every statement, also a plain
    `Statement`'s query; an empty dataset schema makes it treat the
    statement as an update. `Statement.executeUpdate` sends `DoPut` with
    `CommandStatementUpdate` and ends its request stream only after the
    `PutResult` has come (Arrow Java 20: `startPut`, `read`,
    `getResult`, no `completed`), so a server that waits for
    `END_STREAM` hangs; its prepared statements call `completed` first.
  - grpc-go sends a `PING` around each call (bandwidth estimation) and a
    connection-level `WINDOW_UPDATE` after each response: limits on
    `PING`s must stay far above that rate.
  - A `DoPut` without parameters is one descriptor-only message, so skip
    `FlightData` with an empty header before decoding.
  - ADBC sends a whole ingest batch as one gRPC message; accept messages far
    larger than gRPC's usual 4 MiB default (up to 256 MiB).
  - ADBC's `adbc_ingest` modes map to the table definition options:
    `create` is (`CREATE`, `FAIL`), `append` (`FAIL`, `APPEND`),
    `replace` (`CREATE`, `REPLACE`), `create_append` (`CREATE`,
    `APPEND`); it sends the schema with the descriptor in the first
    `FlightData`, then the batches, and no transaction id.
  - An empty catalog filter (`""`) matches nothing ("objects without a
    catalog"); clients that mean any catalog leave the field out (ADBC,
    JDBC with `null`), so the optional fields of metadata commands must
    tell absent from empty.
  - ADBC's `adbc_get_objects(depth="all")` and `adbc_get_table_schema`
    call `GetTables` with `include_schema` and read the columns and their
    nullability from each row's `table_schema`; JDBC's `getColumns` does
    the same and filters columns itself.
  - SQL `TIMESTAMP WITH TIME ZONE` has no zone unless the session sets one;
    ingest keeps an Arrow field's zone.
  - TLS: ADBC takes the trusted roots as PEM text in the database option
    `adbc.flight.sql.client_option.tls_root_certs` with a `grpc+tls://`
    URI; the Flight SQL JDBC driver takes a path, `useEncryption=true&tlsRootCerts=<file>`.
    Both offer ALPN `h2` and check the host against the certificate's
    IP address entries for `127.0.0.1`.
  - The Flight SQL JDBC driver answers `getTypeInfo()` itself, with no rows,
    without calling `GetXdbcTypeInfo`.
  - The Flight SQL JDBC driver needs `--add-opens=java.base/java.nio=ALL-UNNAMED`,
    `--sun-misc-unsafe-memory-access=allow` (JDK 23+) and `-Duser.timezone=UTC`
    (it shifts naive timestamps by the JVM offset).

## Commits

- **Branch:** commit and push to `main`. The earlier Rust implementation
  is abandoned; its last commit is tagged `rust-final`.
- Use [Conventional Commits](https://www.conventionalcommits.org/):
  `feat:`, `fix:`, `refactor:`, `docs:`, `test:`, `build:`, `chore:`, …
- Keep commits small and tied to a change; mention the OpenSpec change name in
  the commit message body.
- Move files with `git mv` and confirm the result before deleting anything.
- **No AI attribution.** Commits and pull requests carry no `Co-Authored-By:`
  lines or other AI/assistant attribution (e.g. "Generated with …"). This
  overrides any tool default.
