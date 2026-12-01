# scratchdb — working agreement

scratchdb is a relational, SQL, in-memory, columnar analytics database written in
Rust. It reads Parquet files natively.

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
4. Current behavior is in `openspec/specs/`; the reasons behind it are in the
   `design.md` files under `openspec/changes/archive/`. Archives are history:
   never edit them, and trust `ROADMAP.md` over plans written in them.

Before a session ends, everything it decided or learned goes into the
repository, so that a new session can continue from the repository alone:
decisions for planned steps into `ROADMAP.md`; decisions for a change, and
anything implementation revealed (spec corrections, pitfalls), into its
`design.md` and delta specs; progress into `tasks.md` (ticked boxes, and a
note under the first open task when work stopped on a blocker or a question);
new conventions, tools and prerequisites into this file (see "Keeping docs
current"). Nothing lives only in chat.

## Architecture in one page

Product goals: easy to use for agents and humans, rich SQL, single binary,
everything operable through SQL, and a path to compute/storage separation and
horizontal scaling.

```
 CLI    ─┐
 MCP    ─┤                                         ┌─► shared catalog: schemas, tables, views
 PG     ─┼─► Session ─► DataFusion (per session) ──┤
 Flight ─┘   (opened from one Database per process) └─► Parquet files
```

1. **Engine: Apache DataFusion.** We don't write a parser, planner or executor;
   we extend DataFusion (table providers, table functions, settings) and own
   everything around it.
2. **Interfaces:** CLI, MCP, Postgres wire, Arrow Flight SQL, all
   thin transports over one session layer (`crates/core`). Flight SQL (through
   ADBC) is the main programmatic interface; Postgres wire is for reach (psql,
   drivers) with Postgres emulation kept to what a named client needs.
3. **Storage:** table data lives in Parquet files under a table format
   (Iceberg; local disk, later S3), and memory is a cache of Parquet bytes, so
   tables can be larger than memory. Until step 4c ships, tables are held
   entirely in memory.
4. **Writes:** full DML via Apache Iceberg, copy-on-write (decided by the 4a spike; see `ROADMAP.md`).
5. **Scale-out later:** object storage + Iceberg as shared storage, then
   distributed DataFusion plans. Don't assume one process owns the data.
6. **Everything through SQL.** Every capability (data, settings, introspection,
   users, monitoring, cluster) is reachable via SQL statements, functions or
   system tables. Interfaces add presentation only. The sole exception is
   process bootstrap (start, data dir, ports), and those values are readable via SQL.

Roadmap and open questions: [`ROADMAP.md`](ROADMAP.md), the only authoritative
plan. Rationale for the foundation decisions:
`openspec/changes/archive/2026-11-30-walking-skeleton/design.md` (archives are
history; their roadmap tables are superseded by `ROADMAP.md`).

## How we work: spec-driven with OpenSpec

All behavior is specified before it is built. We use
[OpenSpec](https://github.com/Fission-AI/OpenSpec) (`openspec` CLI, schema
`spec-driven`).

```
openspec/
├── config.yaml        # project context + per-artifact rules (read it)
├── specs/             # source of truth: what the system does TODAY
│   └── <capability>/spec.md
└── changes/           # proposed changes, one folder each
    ├── <change-name>/
    │   ├── proposal.md   # why + what, scope, non-goals
    │   ├── specs/        # delta specs (ADDED/MODIFIED/REMOVED requirements)
    │   ├── design.md     # how: data layout, algorithms, trade-offs
    │   └── tasks.md      # checklist, tests first
    └── archive/       # completed changes
```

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
| adds, moves or removes a crate or module | "Repository layout" below and the crate's `lib.rs`/`main.rs` doc comment |
| adds or renames a capability | capability names under "Rules" and the naming rule in `openspec/config.yaml` |
| changes how statements flow, or hits a DataFusion pitfall | "DataFusion integration notes" |
| adds a `just` recipe, tool or prerequisite | `justfile`, "Building and testing", prerequisites |
| pins a dependency (exact version or git rev) | "Pinned dependencies" |
| makes, defers or raises a decision | `ROADMAP.md` ("Decided" table, open questions) |
| changes user-facing usage | `README.md` |
| establishes a new convention | this file |

`scripts/check-docs.sh` (part of `just check`) fails when the mechanical parts
drift: capabilities missing from either capability list, crates missing from
the layout, `just` recipes missing from the build section, pinned
dependencies missing from "Pinned dependencies".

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
Cargo.toml            # workspace root; shared lints and dependency versions
crates/core/          # scratchdb-core: Database, Session (collected and streamed results), prepared statements, credentials (auth), catalog, catalog listing, bulk ingest, pg_catalog, tables, DDL, settings, memory limit, naming, types, errors, Parquet (no I/O formatting)
crates/cli/           # scratchdb-cli: shell, -c/stdin runner, output formats
crates/pgwire/        # scratchdb-pgwire: Postgres wire server (auth, simple/extended query, type encoding, SQLSTATEs)
crates/flight/        # scratchdb-flight: Arrow Flight SQL server (handshake and tokens, statements, prepared statements, streamed DoGet, gRPC status)
crates/scratchdb/     # the single scratchdb binary: parses args (shell, -c, serve --listen), wires interface crates
xtask/                # developer tasks: cargo xtask gen-testdata
tests/slt/            # SQL logic tests (*.slt) — the main behavioral test suite
tests/compat/         # client compatibility programs (psycopg, pgjdbc, ADBC, Flight SQL JDBC), run by just compat
testdata/             # small, checked-in fixtures (regenerate: cargo xtask gen-testdata)
scripts/check.sh      # the full verification gate (just check)
scripts/check-docs.sh # mechanical doc-drift checks, part of the gate
scripts/compat.sh     # client compatibility tests over Postgres wire and Flight SQL (just compat)
openspec/             # specs and changes (see above)
```

New crates are introduced by an OpenSpec change whose `design.md` explains the
boundary. Don't split crates speculatively.

## Building and testing

Prerequisites: Rust stable, at least 1.95 (`rust-version` in `Cargo.toml`, set by arrow/DataFusion), [`just`](https://github.com/casey/just)
(`brew install just`), `openspec` CLI (`npm install -g @fission-ai/openspec`).
For `just compat` only: `psql` (`brew install libpq`), [`uv`](https://docs.astral.sh/uv/)
(`brew install uv`) and a JDK (`brew install openjdk`), plus network access to
fetch psycopg, ADBC, pyarrow and the pgjdbc and Flight SQL JDBC jars.

Tasks live in the `justfile`; `just` lists them.

```sh
just build                  # debug build
just test                   # all unit + integration + SQL logic tests
just slt [filter]           # SQL logic tests only, optionally by path substring
just run -c "SELECT 1"      # run the binary
just fmt                    # format
just check                  # full gate (fmt, clippy, tests, openspec); run before calling work done
just clean                  # remove build output (target/)
just release                # release build: Cargo defaults, stripped
just dist                   # distribution build: fat LTO, stripped (slow: ~6 min)
just install                # install crates/scratchdb from the release profile (location: install.root in ~/.cargo/config.toml)
just testdata               # regenerate Parquet fixtures
just compat                 # psql, psycopg, pgjdbc, ADBC and Flight SQL JDBC against scratchdb serve (not in check; run when crates/pgwire or crates/flight changes)
cargo test -p <crate> <filter>   # focused run
```

### Test layers

| Layer | Where | Use for |
|---|---|---|
| Unit tests | `#[cfg(test)] mod tests` next to the code | Internal functions: tokenizer, type coercion, encoders, kernels |
| Integration tests | `crates/<crate>/tests/*.rs` | Public crate APIs, cross-module behavior |
| SQL logic tests | `tests/slt/<capability>/*.slt` | **Anything SQL-visible.** Default choice for spec scenarios |
| Property tests | alongside unit/integration tests | Invariants: encode/decode round trips, operator equivalences |
| Compatibility tests | `tests/compat/`, run by `just compat` | Real clients (psql, psycopg, pgjdbc; ADBC, Flight SQL JDBC) against `scratchdb serve` |
| Benchmarks | `crates/<crate>/benches/` | Only when a spec states a performance contract |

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
The runner (`crates/core/tests/slt.rs`) gives each file a fresh session of a
fresh database (so `SET GLOBAL` does not leak between files), with the
repository root as working directory. Errors are rendered as
`Error [<category>]: <message>`, so every error expectation also pins the category.
Type letters: `I` integer, `R` float/decimal, `T` text, `?` anything else; NULL prints as `NULL`, an empty string as `(empty)`.

**Fixtures:** keep files in `testdata/` small (KBs, not MBs). Record how each
Parquet fixture was produced (generator script or tool + version) in
`testdata/README.md`, so it can be regenerated. Large benchmark data is
generated, never committed.

**What "tested" means for a change:**
- every spec scenario has a test that would fail if the behavior regressed,
- NULLs, empty inputs and error paths are covered,
- `just check` passes.

## Code conventions

- Edition 2024, `cargo fmt` defaults, clippy clean with `-D warnings`.
- `unsafe` only with a `// SAFETY:` comment explaining the invariant, and a test
  that exercises it. Prefer safe code until a benchmark proves the need.
- No `unwrap()`/`expect()` on user-influenced paths; return typed errors. Panics
  are bugs.
- Errors carry a category (syntax, binding, type, execution, io, constraint,
  resources, internal) and a
  message; specs reference the category and a stable message fragment.
- Dependencies: established crates are welcome (e.g. for Parquet decoding or SQL
  parsing). Prefer well-maintained, permissively licensed (MIT/Apache-2.0/BSD)
  crates, declare versions once in `[workspace.dependencies]`, and mention new
  ones in the change's `design.md`.

### Pinned dependencies

Every exact version (`"=x.y.z"`) and git revision (`rev = "..."`) in a
`Cargo.toml` has a row here: why it is pinned and when the pin can go.
`scripts/check-docs.sh` fails when one is missing. A git pin on `main` must be
a commit merged into the upstream repository's default branch; commits from
pull requests or forks are allowed only on branches that are never merged
(spikes), because they can be force-pushed away.

| Crate | Pinned to | Why | Unpin when |
|---|---|---|---|
| `datafusion` | `=56.0.0` | The engine; minor releases change plans and SQL behavior | Never: upgrade deliberately, in a change of its own, with the SQL logic tests as the regression net |
| `arrow-flight` | `=60.2.0` | Must use the arrow version DataFusion uses | Never: upgrade together with DataFusion |
| `tonic` | `=0.14.9` | The version `arrow-flight` requires | Never: upgrade together with `arrow-flight` |
| `pgwire` | `=0.42.3` | Pre-1.0; its handler traits change between releases | Never: upgrade deliberately and run `just compat` |
| `datafusion-pg-catalog` | git rev `9972f6e` | First commit on DataFusion 56 / arrow 60; no crates.io release on them | A crates.io release supports our DataFusion |

## DataFusion integration notes

How a statement runs in `crates/core/src/session.rs`: split into statements
(`sql.rs`) → scratchdb-only statements handled directly (transaction
statements as no-ops in `statement.rs`; `SET GLOBAL`, `SET`/`SHOW`
of `memory_limit`, `datafusion.runtime.memory_limit`, the read-only
`pg_port` and `flight_port` and the Postgres client settings `application_name` and
`extra_float_digits` (`client_settings.rs`), and `SHOW ALL` in `settings.rs`; `DESCRIBE <source>`;
`COPY ... TO` in `copy.rs`, which plans its source through the same rewrites
and runs DataFusion's copy plan) → parse with DataFusion → AST rewrites (`naming.rs` column names,
`info_schema.rs` `information_schema.columns`) → plan → `CREATE TABLE [AS]`
intercepted (`ddl.rs`) → DataFusion executes everything else. Statements that
mention the Postgres catalog (`pg_catalog`, a `pg_catalog` table name,
`current_user`, `::regclass`, ...; `pg_catalog::is_catalog_statement`) are
parsed instead as Postgres SQL with `datafusion-pg-catalog`'s rewrites and
skip `naming.rs`.

Prepared statements (`prepared.rs`, used by the Postgres extended protocol)
classify the statement the same way: statements scratchdb handles itself get a
fixed result schema and run from their text through `execute_statement`;
everything else is planned once, reports DataFusion's `$n` parameter types,
and runs with `with_param_values` through the same `CREATE TABLE`
interception. The Postgres simple protocol uses `execute_statement` directly,
so it behaves exactly like the CLI.

Flight SQL (`crates/flight`) prepares every statement the same way, after
numbering `?` placeholders as `$n` (`sql::number_placeholders`). Queries run
when their ticket is redeemed, through `execute_prepared_stream`, so `DoGet`
sends batches as DataFusion produces them. Other statements run before
`GetFlightInfo` returns. `execute_statement` and `execute_prepared` are the
streaming versions plus a collect, so every interface shares one execution
path.

Flight SQL metadata calls read the session's catalog through
`catalog_info.rs` (`Session::schema_names`, `catalog_objects`,
`object_schema`, `primary_key`). Their tickets are the command itself, and
the catalog is read at `DoGet`. Bulk ingest (`CommandStatementIngest`) runs
`Session::ingest` (`ingest.rs`), which works in this order:
1. resolves the target before reading the stream;
2. buffers the batches under an `ingest` memory reservation;
3. casts them to the table's columns batch by batch, with physical
   expressions (the same casts as `INSERT`);
4. publishes them with `ScratchTable::append_loaded`, which takes over the
   `ingest` reservation, as `insert_stream` does; a new or replacing table is
   registered only after that succeeded.

Pitfalls found so far (details in the archived `design.md` files):

- **Spans:** sqlparser 0.63 ends function-call spans before the closing `)`;
  `naming.rs` extends and re-parses slices to compensate.
- **Nullability:** DataFusion enforces column nullability while building
  `INSERT` input, with a generic error. `ScratchTable` therefore exposes an
  all-nullable schema and enforces NOT NULL itself; the declared schema
  (`table::declared_schema`) is what `DESCRIBE` and `information_schema` show.
- **Catalog:** DataFusion's `MemoryCatalogProvider` cannot drop schemas and its
  `DynamicFileCatalog` does not forward `DROP SCHEMA`, so `database.rs` has its
  own `ScratchCatalog`, which also resolves Parquet paths.
- **information_schema** is hard-wired into DataFusion's name resolution and
  backs `SHOW`; replace individual views by AST rewrite, not wholesale.
- **Table functions are synchronous** (`TableFunctionImpl`); in-memory catalog
  lookups are resolved without awaiting (`info_schema::now`).
- **Snapshots** are taken when the physical scan is planned, so snapshot tests
  plan a scan directly (`table.rs` tests) rather than going through `Session`.
- **COPY:** DataFusion writes a directory instead of a file when the target has
  no extension; `copy.rs` sets the `single_file_output` sink option. Its JSON
  writer leaves NULL values out of the object and cannot be told otherwise.
- **Memory:** all sessions of a `Database` share one `RuntimeEnv` whose pool
  (`memory.rs`, `ScratchMemoryPool`) enforces `memory_limit`; tables reserve
  their data in it. DataFusion's built-in pools have a fixed size, and `SET
  datafusion.runtime.memory_limit` would replace the session's pool, so
  `settings.rs` rejects it. Other `datafusion.runtime.*` settings rebuild the
  runtime but keep the pool. A failed query frees its memory asynchronously,
  as its aborted tasks wind down. Loads (`INSERT`, `CREATE TABLE AS`) go
  through `ScratchTable::insert_stream`, which reserves its input batch by
  batch while reading and hands the bytes to the table at publish; collecting
  first and reserving afterwards let a load larger than RAM crash the process
  before the limit was checked.
  `get_array_memory_size` reports a slice's whole underlying buffer, and
  scans re-slice a large stored batch to the session's batch size, so loads
  count memory with `memory::BufferCounter`, which counts each allocation
  once per load. Tables that share buffers (`CREATE TABLE b AS SELECT *
  FROM a`) are still counted separately, because dropping one does not free
  the other's rows. `ingest.rs` also converts batch by batch rather than
  through a `DataFrame`, so it does not create the slices in the first
  place.
- **Parameters:** `$n` placeholders in statements scratchdb intercepts (`SET`,
  `SHOW`, `COPY`, ...) are rejected with `syntax`; text parameter values are
  passed as `VARCHAR` and cast to the inferred type in `execute_prepared`, so
  bad values are `type` errors. VARCHAR columns are Arrow `Utf8View`; compare
  SQL type names (`types::sql_type_name`), not Arrow types, in tests.
- **Postgres wire:** statements whose count travels in the command tag
  (`INSERT`, `COPY`, `CREATE TABLE AS`) must describe no result columns, or
  libpq clients report a row count of 0. Install signal handlers before
  announcing that the server is ready (`tokio::signal::ctrl_c()` registers only
  when polled). tokio-postgres hides server parameters and the transaction
  status, so `crates/pgwire/tests/common` has a raw protocol client for those.
  pgjdbc runs `SET extra_float_digits` and `SET application_name` right after
  connecting and gives up if they fail; only `just compat` catches that.
- **pg_catalog:** one `ScratchPgCatalog` per `Database`, served by
  `ScratchCatalog` but never in its schema map (read-only, cannot be dropped).
  It builds `pg_namespace`, `pg_class` and `pg_attribute` itself (OIDs from the
  shared `Oids`, types from `types::pg_type`, the same mapping the wire uses,
  `NOT NULL` from `declared_schema`) and delegates other tables to the crate.
  `setup_pg_catalog()` is not used: it creates a provider per session, so OIDs
  would differ between connections. `information_schema.columns` skips
  `pg_catalog`. `datafusion-pg-catalog` is a git dependency pinned by rev until
  a crates.io release supports our DataFusion.
- **Null-typed columns:** `NullArray` has no null buffer, so `is_null` is
  false; use `logical_nulls()` when converting values (pgwire `column_values`).
- **Flight SQL:** results are sent without view types (`Utf8View` →
  `Utf8`, `BinaryView` → `Binary`, also nested) for clients such as the
  Arrow JDBC driver.
  - Basic credentials must be decoded with or without base64 padding, because
    ADBC's Go client sends them unpadded.
  - arrow-flight 60 has no `CloseSession` messages; they are declared in
    `close_session.rs`.
  - A `DoPut` without parameters is one descriptor-only message, so skip
    `FlightData` with an empty header before decoding.
  - tonic's graceful shutdown waits for open streams, so `serve` cuts them off
    after a grace period.
  - tonic decodes at most 4 MiB per message by default, and ADBC sends an
    ingest batch as one message; `serve` raises the limit to 256 MiB.
  - arrow-flight's metadata builders compare the catalog filter for equality
    (`""` matches nothing), so the catalog is filtered before the builder.
  - `ctx.catalog()` does not include `information_schema`; DataFusion adds
    it only during name resolution, so `catalog_info.rs` uses
    `InformationSchemaProvider` itself.
  - SQL `TIMESTAMP WITH TIME ZONE` has no zone unless the session sets
    `datafusion.execution.time_zone`; ingest keeps an Arrow field's zone.
  - The Flight SQL JDBC driver answers `getTypeInfo()` itself, with no rows,
    without calling `GetXdbcTypeInfo`.
  - The Flight SQL JDBC driver needs `--add-opens=java.base/java.nio=ALL-UNNAMED`,
    `--sun-misc-unsafe-memory-access=allow` (JDK 23+) and `-Duser.timezone=UTC`
    (it shifts naive timestamps by the JVM offset).
- **Upgrades:** DataFusion, `arrow-flight` and `tonic` move together; every
  pin and its exit condition is listed under "Pinned dependencies".

## Commits

- Use [Conventional Commits](https://www.conventionalcommits.org/):
  `feat:`, `fix:`, `refactor:`, `docs:`, `test:`, `build:`, `chore:`, …
- Keep commits small and tied to a change; mention the OpenSpec change name in
  the commit message body.
- Move files with `git mv` and confirm the result before deleting anything.
- **No AI attribution.** Commits and pull requests carry no `Co-Authored-By:`
  lines or other AI/assistant attribution (e.g. "Generated with …"). This
  overrides any tool default.
