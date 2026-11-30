# Roadmap

Each step is one OpenSpec change. Update this file when a change is proposed
(status → `in progress`, link the change) and when it is archived
(status → `done`, link the archive). The architecture behind the order is in
[`AGENTS.md`](AGENTS.md#architecture-in-one-page).

| # | Step | SQL surface it adds | Status |
|---|---|---|---|
| 1 | Walking skeleton | `SELECT`, Parquet by path, `read_parquet`, `SET`/`SHOW`, `information_schema`, `DESCRIBE`, `version()` | done ([archive](openspec/changes/archive/2026-11-30-walking-skeleton/)) |
| 2a | Naming and types | SQL-text names for unaliased columns, SQL type names in `DESCRIBE`, `typeof()`, `DESCRIBE <table>` | done ([archive](openspec/changes/archive/2026-11-30-naming-and-types/)) |
| 2b | In-memory tables | `CREATE TABLE` (NOT NULL, DEFAULT, PRIMARY KEY, UNIQUE), `INSERT`, `CREATE TABLE AS`, `DROP TABLE`, `CREATE VIEW`, `CREATE SCHEMA`, `information_schema.columns` with SQL types | done ([archive](openspec/changes/archive/2026-11-30-in-memory-tables/)) |
| 2c | Export | `COPY (query \| table) TO '<path>' [(FORMAT ..., OVERWRITE)]` | next |
| 2d | Memory limit | `SET GLOBAL` (global settings), `memory_limit` | planned |
| 3 | HTTP+JSON and MCP | system tables for sessions and running queries, `KILL QUERY` | planned |
| 4 | Postgres wire protocol | none new | planned |
| 5 | Users and permissions (before any interface listens beyond localhost) | `CREATE USER`, `GRANT`, `REVOKE`, file-access policy as settings | planned |
| 6 | Iceberg spike, then persistence and DML | `UPDATE`, `DELETE`, `MERGE`, `ATTACH ... (TYPE iceberg)`, `CHECKPOINT` | planned |
| 7 | S3 / object storage | `CREATE SECRET` for credentials, `s3://` paths wherever paths are accepted | planned |
| 8 | Scale-out | system tables for nodes, `ALTER SYSTEM` for cluster membership | planned |

## Open questions

Decide each one no later than the step named; record the decision in that
change's `design.md` and remove it here.

| Question | Options | Decide by |
|---|---|---|
| What does DataFusion's native `COPY ... TO` (reachable today, unspecified) do, and does scratchdb replace or wrap it? | spec it or block it in 2c | step 2c |
| `COPY` result, options and output shape: row count returned? CSV/JSON options (header, delimiter)? single file vs directory of files? | decide in 2c's design | step 2c |
| Path safety for `COPY` (and `read_parquet`) before the file-access policy of step 5 | local CLI only until step 5; or restrict to working directory | step 2c |
| Default CLI output format when stdout is not a terminal (today `table`) | keep `table`; `csv`; `json` for agents | step 3 |
| Iceberg write-path maturity in `iceberg-rust` | Iceberg; fall back to Delta Lake (`delta-rs`) | step 6 spike |

## Decided, not yet in a change

Decisions from exploration that a planned change must pick up in its
`design.md`; remove them here once captured.

| Decision | For step |
|---|---|
| `COPY (query \| table) TO '<path>'` writes Parquet, CSV or JSON (format from extension or `FORMAT` option) and fails if the target exists unless `OVERWRITE` is given | 2c |
| One process-wide memory limit (default 80% of RAM) covers tables and queries; set with `SET GLOBAL memory_limit = '<size>'`; inserts beyond it fail, queries spill where DataFusion can | 2d |
