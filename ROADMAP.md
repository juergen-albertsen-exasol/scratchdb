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
| 3c | Arrow Flight SQL | `scratchdb serve` also listens for Flight SQL (ADBC, Flight SQL JDBC), `--listen` replaces `--pg-port`; read-only bootstrap setting `flight_port`; bulk ingest | next |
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
| Interface strategy: pg-wire stays for reach (psql, drivers) with capped Postgres emulation; Arrow Flight SQL becomes the main programmatic interface (agents, Python/Go/Java/R through ADBC, Arrow results without row encoding, metadata through typed calls instead of an emulated catalog) | 3c |
| Server: built on `arrow-flight` 60 (`FlightSqlService`) as a thin transport over `Session`, like `crates/pgwire`; not `datafusion-flight-sql-server` 0.4 (fits DataFusion 56 but runs SQL directly on DataFusion, bypassing the session layer) | 3c |
| Startup: `scratchdb serve` starts Postgres wire and Flight SQL by default, on one shared database. New `--listen <list>` chooses protocols and where they listen, entries `name[=[host:]port]` separated by commas, e.g. `--listen pg=9999,flight` (no `=port`: the protocol's default; port `0`: any free port; unknown names, duplicates and bad ports fail with a clear error). In 3c a host may only be `127.0.0.1`; other addresses are reserved for step 4, which uses the same syntax to listen beyond localhost. **BREAKING:** `--pg-port` is removed, no `--flight-port` is added. Flight default port 50051. Read-only bootstrap settings `pg_port` and new `flight_port`, `NULL` for a protocol not started | 3c |
| Auth: Flight handshake with HTTP Basic (user `scratchdb`, the 3a password), returning a bearer token for later calls; one token = one `Session` (so `SET` persists). No TLS, localhost only, until step 4 | 3c |
| Commands: `CommandStatementQuery`, `CommandStatementUpdate` (DDL/DML with row count), prepared statements with Arrow parameter batches, and bulk ingest (`CommandStatementIngest`, ADBC `adbc_ingest`; ingest modes and constraint enforcement to specify in the change). Out: Flight SQL transactions (SQL `BEGIN`/`COMMIT` stay no-ops), Substrait | 3c |
| Metadata: `GetCatalogs`, `GetDbSchemas`, `GetTables` (with column schemas), `GetTableTypes`, `GetSqlInfo`, `GetXdbcTypeInfo` (scratchdb's types, for JDBC `getTypeInfo`), `GetPrimaryKeys` from declared primary keys; exported/imported keys and cross reference return empty results | 3c |
| Compatibility targets in `just compat`: Python `adbc-driver-flightsql` (via uv: query to pyarrow/pandas, parameters, ingest, metadata) and the Arrow Flight SQL JDBC driver (query, prepared statement, `DatabaseMetaData`) | 3c |
| Results stream: a streaming execute in the session layer sends Arrow batches over `DoGet` as DataFusion produces them; pg-wire and the CLI keep collecting for now | 3c |
