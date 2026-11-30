# Roadmap

Each step is one OpenSpec change. Update this file when a change is proposed
(status → `in progress`, link the change) and when it is archived
(status → `done`, link the archive). The architecture behind the order is in
[`AGENTS.md`](AGENTS.md#architecture-in-one-page).

| # | Step | SQL surface it adds | Status |
|---|---|---|---|
| 1 | Walking skeleton | `SELECT`, Parquet by path, `read_parquet`, `SET`/`SHOW`, `information_schema`, `DESCRIBE`, `version()` | done ([archive](openspec/changes/archive/2026-11-30-walking-skeleton/)) |
| 2 | In-memory tables | `CREATE TABLE`, `INSERT`, `CREATE TABLE AS`, `DROP TABLE`, `CREATE VIEW`, `COPY ... TO` (export) | next |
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
| Column names for unaliased expressions (today DataFusion's, e.g. `Int64(1) + Int64(2)`) | keep; PostgreSQL-style `?column?`; derived from SQL text | step 2 |
| Type names in `DESCRIBE` and `information_schema` (today Arrow names, e.g. `Int32`, `Utf8View`) | keep; map to SQL names (`INTEGER`, `VARCHAR`) | step 2 (adds `CREATE TABLE`) |
| Default CLI output format when stdout is not a terminal (today `table`) | keep `table`; `csv`; `json` for agents | step 3 |
| Iceberg write-path maturity in `iceberg-rust` | Iceberg; fall back to Delta Lake (`delta-rs`) | step 6 spike |
