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
| Ingest modes: all four ADBC modes (`create`, `append`, `replace`, `create_append`), i.e. every combination of table-missing {create, fail} × table-exists {fail, append, replace}. Flight SQL transactions and Substrait stay out (3c answers `UNIMPLEMENTED`) | 3d |
| Ingest is all-or-nothing like `INSERT`: batches are collected, then added in one step; a failure leaves the table as it was (with `replace`, the old table stays). The buffered data counts against `memory_limit`. Constraints are enforced exactly as for `INSERT` (NOT NULL, PRIMARY KEY, UNIQUE, DEFAULT), with the same `constraint` errors | 3d |
| Append matches batch columns to table columns by name (any order). Table columns missing from the batch get their DEFAULT or NULL (then NOT NULL applies); a batch column the table lacks is an error; values are cast as in `INSERT` (failed cast: `type`) | 3d |
| Tables created by ingest (`create`, `replace`, `create_append`) take their columns from the Arrow schema: Arrow types map to the SQL types a table can hold (a type it cannot hold fails before anything is created), and non-nullable Arrow fields become `NOT NULL` columns | 3d |
| Ingest target: catalog `scratchdb` or unset; schema defaults to `public` and must exist. `temporary=true` fails with `UNIMPLEMENTED` ("temporary tables are not supported"); temporary tables would be a SQL feature of their own | 3d |
| `replace` drops the table and creates it from the Arrow schema, as ADBC defines it: old constraints and defaults are gone; atomic (a failed load keeps the old table) | 3d |
| `GetDbSchemas`/`GetTables` list everything SQL can query, including `information_schema` and `pg_catalog`: user objects have `table_type` `TABLE` or `VIEW`, system objects `SYSTEM TABLE` (the JDBC convention) | 3d |
| Metadata: `GetCatalogs`, `GetDbSchemas`, `GetTables` (with column schemas), `GetTableTypes`, `GetXdbcTypeInfo` (scratchdb's types, for JDBC `getTypeInfo`), `GetPrimaryKeys` from declared primary keys; exported/imported keys and cross reference return empty results. `GetSqlInfo` moved into 3c (drivers read it on connect) | 3d |
| `just compat` for 3d extends the 3c ADBC and Flight SQL JDBC programs: ADBC metadata (`adbc_get_objects`) and `adbc_ingest`, JDBC `DatabaseMetaData` | 3d |
