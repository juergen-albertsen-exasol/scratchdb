## Context

The repository holds only a placeholder crate and the OpenSpec setup. This
change creates the first runnable product slice and fixes the foundation that
all later changes build on. The foundation decisions below were made in an
explore session; they are recorded here and copied into project-level docs
(`AGENTS.md`, `openspec/config.yaml`) so they outlive the archived change.

Product goal: an analytics database that is easy to use for agents and humans,
offers rich SQL, ships as a single binary, has a path to compute/storage
separation and horizontal scaling, and can be operated entirely through SQL.

## Goals / Non-Goals

**Goals:**
- One binary, `scratchdb`, that runs SQL on DataFusion over Parquet files.
- A session layer (`scratchdb-core`) that every interface will use.
- Stable error categories across interfaces.
- `cargo test` runs SQL logic tests from `tests/slt/`.
- Reproducible Parquet fixtures.

**Non-Goals:**
- Tables created inside scratchdb, persistence, network interfaces, auth.
- Sandboxing file access (required before HTTP/MCP ship).
- Performance work or benchmarks.

## Foundation decisions

These apply to the whole project, not only this change.

**F1. Engine: Apache DataFusion.** It provides SQL parsing, planning,
optimization and vectorized execution over Apache Arrow, with broad SQL
(CTEs, window functions, subqueries, many built-in functions), and it embeds
as a Rust library. scratchdb owns everything around it: interfaces, catalog,
table storage, persistence and, later, distribution.
- Alternatives: own engine on Arrow + `sqlparser-rs` (months to reach DataFusion's
  SQL coverage, no product edge for our goals); DuckDB via FFI (C++ build,
  not Rust-native, harder to extend for distribution).

**F2. Interfaces: CLI, HTTP+JSON, MCP, Postgres wire**, all built on one
session layer. Order: CLI (this change), HTTP+JSON and MCP (agents are the
primary audience), then Postgres wire (`pgwire` crate) for BI tools and drivers.

```
 CLI  ─┐
 HTTP ─┤
 MCP  ─┼─► scratchdb-core::Session ─► DataFusion SessionContext ─► catalog / tables / files
 PG   ─┘     (errors, limits, auth later)
```

**F3. Storage: tables in memory, persisted as Parquet**, on local disk first
and object storage (S3) later. The same files become the shared storage tier
when compute nodes are scaled out.

**F4. Writes: full DML via Apache Iceberg** (`iceberg-rust`) for atomic
commits, `UPDATE` and `DELETE` on Parquet. Its write path is still maturing,
so a spike precedes adoption; Delta Lake (`delta-rs`) is the fallback.

**F5. Scale-out path:** compute/storage separation through object storage plus
Iceberg, then distributed execution of DataFusion plans (Ballista or
`datafusion-distributed` as reference points). Not designed in detail yet; the
session layer must not assume a single process owns the data.

**F6. Everything through SQL.** Every capability (querying, loading and
exporting data, configuration, introspection, storage and catalogs, users and
permissions, monitoring, cluster management) SHALL be reachable through SQL
statements. Interfaces (CLI, HTTP, MCP, PG) are thin transports; they add no
operations of their own, only presentation (output format, line editing) and
client-side conveniences (`.help`, `.quit`). The single exception is
bootstrapping the process: how to start it, where its data directory is, and
which ports it listens on are command-line options, with their effective values
readable through SQL.
- Why: one surface to learn, document and test; agents only need SQL; every
  interface gets every feature for free.
- Consequence: each change states its SQL surface (statements, functions,
  system tables) in its specs. Where DataFusion lacks a statement, scratchdb
  adds it in the session layer (custom statement parsing before DataFusion).

**Roadmap** (one change each), with the SQL surface each one adds:

| Change | SQL surface |
|---|---|
| Walking skeleton (this) | `SELECT`, `read_parquet`, `SET`/`SHOW`, `information_schema`, `DESCRIBE`, `version()` |
| In-memory tables | `CREATE TABLE`, `INSERT`, `CREATE TABLE AS`, `DROP TABLE`, `CREATE VIEW`, `COPY ... TO` (export) |
| HTTP+JSON and MCP | none new; system tables for sessions and running queries, `KILL QUERY` |
| Postgres wire | none new |
| Users and permissions (before any network interface is exposed beyond localhost) | `CREATE USER`, `GRANT`, `REVOKE`, file-access policy as settings |
| Iceberg spike, persistence and DML | `UPDATE`, `DELETE`, `MERGE`, `ATTACH ... (TYPE iceberg)`, `CHECKPOINT` |
| S3 | `CREATE SECRET` for credentials, `s3://` paths everywhere paths are accepted |
| Scale-out | system tables for nodes, `ALTER SYSTEM` for cluster membership |

## Decisions for this change

**D1. Crate layout.**
- `crates/core` (package `scratchdb-core`): `Session`, `QueryResult`,
  `Error`/`ErrorCategory`, `read_parquet`, file-path table resolution.
  No I/O formatting, no terminal code.
- `crates/cli` (package `scratchdb-cli`, lib): shell, `-c`/stdin runner,
  output formatting.
- `crates/scratchdb` (package `scratchdb`, binary `scratchdb`): argument
  parsing; wires the interface crates into the single binary. Later interfaces
  (`crates/http`, `crates/mcp`, `crates/pgwire`) plug in here the same way.
- `xtask`: developer tasks, starting with `cargo xtask gen-testdata`.
- The placeholder `crates/scratchdb` is removed.
- Alternatives: one crate with a binary target (rejected: HTTP/MCP/PG will be
  separate crates depending on `scratchdb-core` without CLI dependencies);
  binary as root package for a plain `cargo install` (rejected: Cargo no
  longer supports bare `cargo install`; `just install` covers it).

**D2. Session API.** `Session::new(config)` wraps a DataFusion
`SessionContext`. `Session::execute(sql) -> Result<Vec<QueryResult>, Error>`
splits the input into statements and runs them in order, stopping at the first
error. `QueryResult` holds the Arrow schema and record batches (fully
materialized for now; streaming results come with network interfaces). Async
on `tokio`; the CLI uses a multi-threaded runtime.

**D3. Error categories.** `Error { category, message }` built by walking
DataFusion's error chain to the root cause:

| Root cause | Category |
|---|---|
| `SQL(ParserError)` | `syntax` |
| `Plan`, `SchemaError` (unknown table/column/function, wrong arguments) | `binding` |
| Arrow `CastError`, type coercion failures | `type` |
| `Execution`, Arrow compute errors (divide by zero, overflow) | `execution` |
| `IoError`, `ObjectStore`, `ParquetError` | `io` |
| anything else | `internal` |

The mapping is tested only through spec scenarios; when DataFusion changes its
errors, the scenarios catch it.

**D4. Parquet by path.** Enable DataFusion's dynamic file catalog
(`enable_url_table`) behind a custom `UrlTableFactory` that only accepts paths
ending in `.parquet` (no CSV/JSON in this change) and returns an `io` error
naming the path when the file does not exist (DataFusion's default would report
"table not found").

**D5. `read_parquet`.** A table function (`TableFunctionImpl`) that takes one
string literal, expands globs locally (`glob` crate) and builds a
`ListingTable` with `ParquetFormat` over the matched files. No matches → `io`
error naming the pattern. Non-string argument → `binding` error naming the
function. Paths are local files only; object-store URLs come with S3.

**D6. CLI.** `clap` for arguments, `rustyline` for line editing and history.
Statement completeness in the shell is decided by `sqlparser`'s tokenizer
(statement ends with a `;` token outside strings and comments), not by a naive
line check. Output via Arrow's writers: `arrow::util::pretty` for `table`,
`arrow::csv` for `csv`, `arrow::json::ArrayWriter` for `json`, all through
DataFusion's re-export to avoid version skew. The shell's read-eval loop is
written against a line-source trait so it can be tested with scripted input.

**D7. SQL logic tests.** `crates/core/tests/slt.rs` with `harness = false`
uses the `sqllogictest` crate to run every `tests/slt/**/*.slt` file against a
fresh `Session`, with the working directory set to the repo root so fixture
paths resolve. Error expectations match `Error [<category>]: <message>`, so the
category is part of every error assertion.

**D8. Fixtures.** `cargo xtask gen-testdata` writes the fixtures listed in the
`parquet-reader` spec with Arrow/Parquet writers (via `datafusion` re-exports).
Files are committed; `testdata/README.md` records the generator. Byte-for-byte
reproducibility is not required, data equality is.

**D9. Introspection and settings (F6 for this change).**
- Enable DataFusion's `information_schema`; it provides `SHOW TABLES`,
  `SHOW <setting>`, `SHOW ALL` and `information_schema.{tables,columns,routines,df_settings}`.
- `SET` changes a setting for the current session only. Unknown setting names
  fail with `binding` naming the setting (checked in the session layer, since
  DataFusion's message does not name the full key).
- `DESCRIBE '<path>.parquet'` and `DESCRIBE read_parquet('<pattern>')` are
  handled in the session layer by planning `SELECT * FROM <source>` and returning
  its schema as `column_name`, `data_type`, `is_nullable`.
- `version()` is replaced by a scratchdb function returning
  `scratchdb <version> (DataFusion <version>)`.
- `data_type` values are DataFusion/Arrow type names for now (see Open Questions).

**D10. Dependencies** (versions pinned once in `[workspace.dependencies]`; latest
release at implementation time):
- `datafusion` (Apache-2.0): engine, also the source for `arrow` and `parquet`.
- `tokio` (MIT): async runtime required by DataFusion.
- `clap` (MIT/Apache-2.0), `rustyline` (MIT): CLI.
- `glob` (MIT/Apache-2.0): pattern expansion for `read_parquet`.
- `thiserror` (MIT/Apache-2.0): error types.
- `sqllogictest` (MIT/Apache-2.0): test runner.
- Dev: `assert_cmd`, `predicates`, `tempfile`, `serde_json` (MIT/Apache-2.0).

## Risks / Trade-offs

- [DataFusion releases often and breaks APIs] → pin exactly, upgrade in
  dedicated changes; the SLT suite is the regression net.
- [Error category mapping relies on DataFusion internals] → isolated in one
  module, covered by scenarios for each category.
- [Unaliased expression names are DataFusion-style, e.g. `Int64(1) + Int64(2)`,
  which is poor for agents and humans] → accepted for now; listed as open question.
- [Results are fully materialized] → fine for the CLI; revisit when network
  interfaces need streaming and row limits.
- [Statements DataFusion lacks (e.g. `DESCRIBE <path>`, later `CREATE USER`)
  need parsing in our session layer] → a small pre-parser that recognizes our
  statements and passes everything else to DataFusion; it grows with each change.
- [`read_parquet` reads any local file the process can access] → acceptable for
  a local CLI; file-access policy is a prerequisite for HTTP/MCP.
- [Large binary and compile time from DataFusion] → disable unused DataFusion
  default features where possible; accepted.

## Migration Plan

Not applicable: nothing is released yet.

## Open Questions

- Column naming for unaliased expressions: keep DataFusion's or adopt
  PostgreSQL-style (`?column?`) or SQL-text-based names? Decide before HTTP/MCP.
- Type names shown by `DESCRIBE` and `information_schema`: keep Arrow names
  (`Int32`, `Utf8View`) or map to SQL names (`INTEGER`, `VARCHAR`)? SQL names are
  friendlier; decide with the in-memory tables change, which adds `CREATE TABLE`.
- Default output format when stdout is not a terminal: keep `table`, or switch
  to `csv`/`json` for agents? Kept as `table` here for predictability.
