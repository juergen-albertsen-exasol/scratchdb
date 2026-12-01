# Roadmap

Each step is one OpenSpec change. Update this file when a change is proposed
(status → `in progress`, link the change) and when it is archived
(status → `done`, link the archive). Steps marked *tooling* or *spike* change
nothing a user can observe and are done without an OpenSpec change; what they reveal
(missing SQL, performance contracts) becomes regular steps. The architecture behind the order is in
[`AGENTS.md`](AGENTS.md#architecture-in-one-page).

| # | Step | Description | Status |
|---|---|---|---|
| 1 | Walking skeleton | Query Parquet files by path or with `read_parquet`; settings with `SET`/`SHOW`; introspection through `information_schema`, `DESCRIBE` and `version()` | done ([archive](openspec/changes/archive/2026-11-30-walking-skeleton/)) |
| 2a | Naming and types | Results read like SQL, not Arrow: unaliased columns are named after their SQL text, and `DESCRIBE`, `DESCRIBE <table>` and `typeof()` show SQL type names | done ([archive](openspec/changes/archive/2026-11-30-naming-and-types/)) |
| 2b | In-memory tables | Tables held in memory: `CREATE TABLE` with NOT NULL, DEFAULT, PRIMARY KEY and UNIQUE, `INSERT`, `CREATE TABLE AS`, `DROP TABLE`; views and schemas; `information_schema.columns` with SQL types | done ([archive](openspec/changes/archive/2026-11-30-in-memory-tables/)) |
| 2c | Export | Write a query or table to a file: `COPY (query \| table) TO '<path>'` with format, overwrite, header and delimiter options | done ([archive](openspec/changes/archive/2026-11-30-export-copy/)) |
| 2d | Memory limit | One memory limit for the process, changeable at runtime (`SET GLOBAL memory_limit`); tables and queries share it, queries spill or fail with category `resources`; usage in `scratchdb_memory()` | done ([archive](openspec/changes/archive/2026-11-30-memory-limit/)) |
| 3a | Postgres wire protocol | `scratchdb serve` accepts Postgres clients (psql, psycopg, pgjdbc) with password auth; errors carry SQLSTATEs; transaction statements are no-ops; read-only setting `pg_port` | done ([archive](openspec/changes/archive/2026-11-30-pg-wire/)) |
| 3b | Postgres catalog for psql | A `pg_catalog` subset so psql `\dt` and `\d <table>` work; `current_database()`, `current_schema()`, `current_user` | done ([archive](openspec/changes/archive/2026-11-30-pg-catalog/)) |
| 3c | Arrow Flight SQL server | The main programmatic interface: ADBC and Flight SQL JDBC clients run statements and prepared statements with streamed results; `--listen` replaces `--pg-port`; read-only setting `flight_port` | done ([archive](openspec/changes/archive/2026-11-30-flight-sql/)) |
| 3d | Flight SQL metadata and bulk ingest | Drivers can list catalogs, schemas, tables, types and primary keys, and load Arrow data into tables (ADBC `adbc_ingest`) | done ([archive](openspec/changes/archive/2026-11-30-flight-sql-metadata-ingest/)) |
| 4a | Table format spike (*spike*) | Prove that `iceberg-rust` can create, append to, delete from and atomically commit a table on local disk under DataFusion; decide Iceberg or Delta Lake (`delta-rs`) | next |
| 4b | Persistent tables | Tables survive restarts: they are written to the data directory in the chosen format and loaded back into memory at startup; `ATTACH ... (TYPE iceberg)`, `CHECKPOINT` | planned |
| 4c | Larger-than-memory tables | Table data lives in files and memory caches it: queries read through the cache, loads stream to disk and commit atomically, and `memory_limit` sizes the cache instead of capping table data | planned |
| 4d | DML | `UPDATE`, `DELETE`, `MERGE` on persistent tables | planned |
| 5 | Benchmark baseline (*tooling*) | Compare with DuckDB, ClickHouse and Exasol once persistence is in place, before S3 and scale-out change storage: ClickBench and TPC-H-derived SF10 over Parquet, in-memory and persisted tables, `datafusion-cli` as the engine baseline, queries through Flight SQL; data generated, not committed | planned |
| 6 | Column compression | scratchdb picks each column's Parquet encoding and codec from its data (dictionary for low-cardinality columns, codec by type); settings override them per table and per column through SQL; defaults set from the step 5 measurements | planned |
| 7 | Users and permissions | Required before any interface listens beyond localhost (`--listen` addresses); extends step 3a's `scratchdb` user instead of replacing it: `CREATE USER`, `GRANT`, `REVOKE`, file-access policy as settings | planned |
| 8 | S3 / object storage | Data on object storage: `s3://` paths wherever paths are accepted, credentials with `CREATE SECRET` | planned |
| 9 | MCP | An MCP server for tool-calling agents; system tables for sessions and running queries; `KILL QUERY` | planned |
| 10 | Scale-out | Several nodes over shared storage running distributed plans; system tables for nodes, `ALTER SYSTEM` for cluster membership | planned |

## Open questions

Decide each one no later than the step named; record the decision in that
change's `design.md` and remove it here.

| Question | Options | Decide by |
|---|---|---|
| Introspection surface: `scratchdb_*()` table functions (as `scratchdb_memory()` in 2d) or views in a system schema | keep table functions; system schema with views; both | step 9 |
| Iceberg write-path maturity in `iceberg-rust` | Iceberg; fall back to Delta Lake (`delta-rs`) | step 4a |

## Decided, not yet in a change

Decisions from exploration that a planned change must pick up in its
`design.md`; remove them here once captured.

| Decision | For step |
|---|---|
| Spike pass criteria: on local disk with our pinned DataFusion, create a table, append, delete rows, replace a table, commit atomically with a concurrent commit detected and rejected, read back through DataFusion with file and row-group pruning, and reopen after a restart. Any failure means Delta Lake (`delta-rs`) gets the same test | 4a |
| Deletes are copy-on-write: `DELETE`/`UPDATE` rewrite the data files that hold affected rows and commit them in place of the old ones; no delete files, so readers and the 4c cache only ever see plain Parquet. The spike tests this mechanism | 4a, 4d |
| Catalog: scratchdb's own file-based catalog implementing iceberg-rust's `Catalog` trait; a table's current metadata file is swapped atomically (rename on local disk, conditional put on S3 in step 8). No catalog service or database; it can later also hold schemas, views and users | 4a, 4b |
| Library versions: the table-format library is pinned from git at a revision built on our DataFusion and arrow (as `datafusion-pg-catalog` is), switching to crates.io once a release matches; DataFusion is never downgraded for it. If no such revision exists, that counts against the library. A git pin on main must be a commit merged upstream; pull-request commits only on the spike branch. Found 2026-12-01: iceberg-rust's DataFusion integration moved to `apache/datafusion-iceberg`, whose main is on DataFusion 56 and pins iceberg-rust rev `90e454aa` (arrow 60); delta-rs main (unreleased 2.0.0) is on DataFusion 56 / arrow 60; crates.io `deltalake` 1.1.2 is on arrow 59 | 4a |
| iceberg-rust commits only appends (`fast_append`); overwrite and rewrite-files, needed for copy-on-write deletes and table replace, are open pull requests (#3564 MergingSnapshotProducer, #3585 RewriteFiles, #3300 overwrite), all on arrow 59, conflicting with `90e454aa`, and #3564 has changes requested. So scratchdb commits copy-on-write itself, from iceberg-rust's public API only: `ManifestWriterBuilder` (replaced files as deleted entries, new files as added), `ManifestListWriter`, then `TableUpdate::AddSnapshot` (operation `overwrite`) plus `SetSnapshotRef`, guarded by `TableRequirement::RefSnapshotIdMatch`, through our catalog's `update_table`. Keep this in one module behind one function (replace these files with those) so it can be swapped for upstream `RewriteFiles`/overwrite once merged; 4b's `design.md` names the module and the pull requests to watch | 4a, 4b, 4d |
| Spike code lives in a standalone crate on the branch `spike/table-format`, pushed for reference and never merged; main receives only the findings, as rows in this table for 4b–4d | 4a |
| The table data cache holds Parquet bytes (compressed, as on disk), not decoded Arrow: a caching layer under DataFusion's file access (`ObjectStore`), counted against `memory_limit` and scanned by DataFusion's Parquet reader, so cached data keeps row-group and page pruning; the same layer later fronts S3 (step 8). A decoded Arrow tier only if the step 5 benchmark shows decoding is the bottleneck. In-memory tables stay uncompressed until 4c replaces them | 4c |
| Parquet write settings serve the 4c cache: fixed defaults for all columns (dictionary encoding, page index, row groups sized for pruning, LZ4 or low-level ZSTD); per-column choice and SQL overrides come with step 6; consider sorting (clustering) on load | 4b |
| CLI output format stays `table` whether or not stdout is a terminal (same output on screen and in a pipe; agents read tables well; CSV blurs NULL and empty string, JSON is token-heavy and drops NULLs). Agents that parse output pass `--format csv\|json` (listed in `scratchdb --help`); no `--json`/`--csv` shortcuts | 9 |
| No HTTP+JSON interface: agents that run code use Flight SQL through ADBC or the CLI, tool-calling agents use MCP; the remaining niche (HTTP without shell or MCP) does not justify another transport to maintain and secure | 9 |
