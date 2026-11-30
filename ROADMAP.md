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
| 3b | Postgres catalog for psql | `pg_catalog` subset for psql `\dt` and `\d <table>`; `current_database()`, `current_schema()`, `current_user` | done ([archive](openspec/changes/archive/2026-11-30-pg-catalog/)) |
| 3c | Arrow Flight SQL server | `scratchdb serve` also listens for Flight SQL (ADBC, Flight SQL JDBC): statements, prepared statements, streamed results, `GetSqlInfo`; `--listen` replaces `--pg-port`; read-only bootstrap setting `flight_port` | done ([archive](openspec/changes/archive/2026-11-30-flight-sql/)) |
| 3d | Flight SQL metadata and bulk ingest | `GetCatalogs`, `GetDbSchemas`, `GetTables`, `GetTableTypes`, `GetXdbcTypeInfo`, `GetPrimaryKeys`; bulk ingest (`CommandStatementIngest`, ADBC `adbc_ingest`) | next |
| 4 | Users and permissions (before any interface listens beyond localhost, through `--listen` addresses); extends step 3a's `scratchdb` user and password instead of replacing them | `CREATE USER`, `GRANT`, `REVOKE`, file-access policy as settings | planned |
| 5 | Iceberg spike, then persistence and DML | `UPDATE`, `DELETE`, `MERGE`, `ATTACH ... (TYPE iceberg)`, `CHECKPOINT` | planned |
| 6 | S3 / object storage | `CREATE SECRET` for credentials, `s3://` paths wherever paths are accepted | planned |
| 7 | MCP | system tables for sessions and running queries, `KILL QUERY` | planned |
| 8 | Scale-out | system tables for nodes, `ALTER SYSTEM` for cluster membership | planned |

## Open questions

Decide each one no later than the step named; record the decision in that
change's `design.md` and remove it here.

| Question | Options | Decide by |
|---|---|---|
| Introspection surface: `scratchdb_*()` table functions (as `scratchdb_memory()` in 2d) or views in a system schema | keep table functions; system schema with views; both | step 7 |
| Iceberg write-path maturity in `iceberg-rust` | Iceberg; fall back to Delta Lake (`delta-rs`) | step 5 spike |

## Decided, not yet in a change

Decisions from exploration that a planned change must pick up in its
`design.md`; remove them here once captured.

| Decision | For step |
|---|---|
| CLI output format stays `table` whether or not stdout is a terminal (same output on screen and in a pipe; agents read tables well; CSV blurs NULL and empty string, JSON is token-heavy and drops NULLs). Agents that parse output pass `--format csv\|json` (listed in `scratchdb --help`); no `--json`/`--csv` shortcuts | 7 |
| No HTTP+JSON interface: agents that run code use Flight SQL through ADBC or the CLI, tool-calling agents use MCP; the remaining niche (HTTP without shell or MCP) does not justify another transport to maintain and secure | 7 |
| Flight SQL bulk ingest (`CommandStatementIngest`, ADBC `adbc_ingest`) in 3d; ingest modes and constraint enforcement to specify in that change. Flight SQL transactions and Substrait stay out (3c answers `UNIMPLEMENTED`) | 3d |
| Metadata: `GetCatalogs`, `GetDbSchemas`, `GetTables` (with column schemas), `GetTableTypes`, `GetXdbcTypeInfo` (scratchdb's types, for JDBC `getTypeInfo`), `GetPrimaryKeys` from declared primary keys; exported/imported keys and cross reference return empty results. `GetSqlInfo` moved into 3c (drivers read it on connect) | 3d |
| `just compat` for 3d extends the 3c ADBC and Flight SQL JDBC programs: ADBC metadata (`adbc_get_objects`) and `adbc_ingest`, JDBC `DatabaseMetaData` | 3d |
