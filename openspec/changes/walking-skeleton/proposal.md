## Why

scratchdb has no running code yet. Before building tables, network interfaces
and persistence, we need one thin path that works end to end: a single binary
that takes SQL, runs it on the chosen engine (DataFusion) and returns results,
with a test harness that turns spec scenarios into automated tests. Every later
change builds on this path and on its test harness.

## What Changes

- Add a `scratchdb` binary with an interactive SQL shell and a non-interactive
  mode (`-c`, piped stdin) with table, CSV and JSON output.
- Add an engine-facing session layer on top of DataFusion that all future
  interfaces (HTTP+JSON, MCP, Postgres wire) will share.
- Run SQL queries without tables (literals, expressions, CTEs, window functions)
  with DataFusion's SQL dialect.
- Query Parquet files directly by path (`FROM 'file.parquet'`) and through a
  `read_parquet(...)` table function that accepts globs.
- Make the system inspectable and configurable through SQL: session settings
  (`SET`, `SHOW`), `information_schema`, `SHOW TABLES`, `DESCRIBE` on Parquet
  files, and `version()` reporting scratchdb's version.
- Report errors with a stable category (`syntax`, `binding`, `type`,
  `execution`, `io`, `internal`) on every interface.
- Add a SQL logic test runner so `cargo test` executes `tests/slt/**/*.slt`.
- Add checked-in Parquet fixtures and a generator for them.
- Record the foundation architecture decisions (engine, interfaces,
  persistence, write path, SQL-first operation, roadmap) in this change's design.

Non-goals:
- `CREATE TABLE`, `INSERT` or any in-memory tables (next change).
- HTTP+JSON, MCP and Postgres wire interfaces (later changes).
- Persistence, Iceberg, object storage (S3), authentication.
- Restricting which file paths a query can read (needed before network
  interfaces, not for a local CLI).
- Custom names for unaliased expression columns (DataFusion defaults stay for now).

## Capabilities

### New Capabilities
- `query-execution`: running SQL statements through the session layer: results
  with named, typed columns, NULL behavior, and categorized errors.
- `parquet-reader`: querying Parquet files by path, by `read_parquet` with
  globs, including empty files, NULLs and failure cases.
- `sql-admin`: inspecting and configuring the system through SQL: settings,
  `information_schema`, `SHOW TABLES`, `DESCRIBE`, `version()`.
- `cli-shell`: the `scratchdb` binary: interactive shell, `-c` and stdin
  execution, output formats, meta commands, exit codes.

### Modified Capabilities
<!-- none: no specs exist yet -->

## Impact

- New crates: `scratchdb-core` (session layer, errors, Parquet functions),
  `scratchdb` (binary), `xtask` (fixture generation). The placeholder crate
  `crates/scratchdb` is replaced.
- New dependencies: `datafusion`, `tokio`, `sqllogictest`, `clap`, `rustyline`,
  `thiserror`; dev-only `assert_cmd`, `predicates`, `tempfile`.
- `openspec/config.yaml` and `AGENTS.md` are updated to reflect the DataFusion
  foundation, the SQL-first principle and user-facing capability names.
