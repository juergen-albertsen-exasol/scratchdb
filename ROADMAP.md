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
| 2c | Export | `COPY (query \| table) TO '<path>' [(FORMAT ..., OVERWRITE, HEADER, DELIMITER)]` | done ([archive](openspec/changes/archive/2026-11-30-export-copy/)) |
| 2d | Memory limit | `SET GLOBAL` (global settings), `memory_limit`, `scratchdb_memory()`, error category `resources` | done ([archive](openspec/changes/archive/2026-11-30-memory-limit/)) |
| 3a | Postgres wire protocol | `scratchdb serve`; read-only bootstrap setting `pg_port`; error SQLSTATEs; transaction statements as no-ops; `application_name`, `extra_float_digits` | done ([archive](openspec/changes/archive/2026-11-30-pg-wire/)) |
| 3b | Postgres catalog for psql | `pg_catalog` subset for psql `\dt` and `\d <table>`; `current_database()`, `current_schema()`, `current_user` | next |
| 3c | Arrow Flight SQL | `scratchdb serve` also listens for Flight SQL (ADBC, Flight SQL JDBC); read-only bootstrap setting `flight_port` | planned |
| 4 | Users and permissions (before any interface listens beyond localhost); extends step 3a's `scratchdb` user and password instead of replacing them | `CREATE USER`, `GRANT`, `REVOKE`, file-access policy as settings | planned |
| 5 | Iceberg spike, then persistence and DML | `UPDATE`, `DELETE`, `MERGE`, `ATTACH ... (TYPE iceberg)`, `CHECKPOINT` | planned |
| 6 | S3 / object storage | `CREATE SECRET` for credentials, `s3://` paths wherever paths are accepted | planned |
| 7 | HTTP+JSON and MCP | system tables for sessions and running queries, `KILL QUERY` | planned |
| 8 | Scale-out | system tables for nodes, `ALTER SYSTEM` for cluster membership | planned |

## Open questions

Decide each one no later than the step named; record the decision in that
change's `design.md` and remove it here.

| Question | Options | Decide by |
|---|---|---|
| Default CLI output format when stdout is not a terminal (today `table`) | keep `table`; `csv`; `json` for agents | step 7 |
| Introspection surface: `scratchdb_*()` table functions (as `scratchdb_memory()` in 2d) or views in a system schema | keep table functions; system schema with views; both | step 7 |
| Iceberg write-path maturity in `iceberg-rust` | Iceberg; fall back to Delta Lake (`delta-rs`) | step 5 spike |

## Decided, not yet in a change

Decisions from exploration that a planned change must pick up in its
`design.md`; remove them here once captured.

| Decision | For step |
|---|---|
| 3b scope: psql `\dt` and `\d <table>` only. BI tools over the Postgres wire protocol (Metabase, DBeaver) are out of scope until one is a real requirement: each needs a different slice of Postgres emulation (Metabase alone needs `::regclass`, extra `information_schema` views, `SET SESSION CHARACTERISTICS` and a Postgres-shaped `SHOW`). `datafusion-pg-catalog`: the latest release (0.19.0, 2026-10-20) requires DataFusion 55; upstream `main` moved to DataFusion 56 / arrow 60 on 2026-11-26 (datafusion-contrib/datafusion-postgres#462) but is unreleased as of 2026-11-30. Decided: depend on it as a git dependency pinned to rev `9972f6ef7756e9d0662aa582a653bd332c79e1e5`, and switch to the crates.io release once one supports DataFusion 56 | 3b |
| Interface strategy: pg-wire stays for reach (psql, drivers) with capped Postgres emulation; Arrow Flight SQL becomes the main programmatic interface (agents, Python/Go/Java/R through ADBC, Arrow results without row encoding, metadata through typed calls instead of an emulated catalog). Server side with the `arrow-flight` crate, as a thin transport over `Session` like pg-wire; same password and localhost-only rule as 3a until step 4 | 3c |
