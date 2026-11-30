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
| 3a | Postgres wire protocol | `scratchdb serve`; read-only bootstrap setting `pg_port`; error SQLSTATEs | next |
| 3b | Postgres catalog for clients | `pg_catalog` subset for psql `\dt`/`\d` and one BI tool | planned |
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
| Postgres wire listens on 127.0.0.1 only until step 4; file access (`read_parquet`, Parquet paths, `COPY TO`) stays unrestricted, protected by a password | 3a |
| Password from `SCRATCHDB_PASSWORD`, else generated at startup and printed to stderr with a ready-to-use `psql` connection string; never shown through SQL | 3a |
| Authentication SCRAM-SHA-256 with one fixed user `scratchdb` (other names fail with a message naming it); it becomes the built-in admin user in step 4 | 3a |
| `scratchdb serve` runs the server in the foreground until Ctrl-C/SIGTERM, logging to stderr; data is loaded over the wire; shell and `-c` stay unchanged with their own database; HTTP and MCP later become more listeners of `serve` | 3a |
| Default port 5433, override with `--pg-port`; a taken port fails at startup naming the port and the option; readable as read-only `SHOW pg_port` | 3a |
| Compatibility targets: psql (queries in 3a; `\dt`, `\d <table>` in 3b), the main drivers (psycopg, JDBC; node-postgres if cheap) for connect, query, parameters and types (3a), one BI tool such as DBeaver or Metabase browsing schemas and tables (3b); check whether `datafusion-pg-catalog` fits DataFusion 56 for 3b | 3a, 3b |
