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
| 4a | Table format spike (*spike*) | Prove that `iceberg-rust` can create, append to, delete from and atomically commit a table on local disk under DataFusion; decide Iceberg or Delta Lake (`delta-rs`) | done: Iceberg ([spike](https://github.com/juergen-albertsen-exasol/scratchdb/tree/spike/table-format/spike/table-format)) |
| 4b | Persistent tables | Tables survive restarts: they are written to the data directory as Iceberg tables and loaded back into memory at startup; `ATTACH ... (TYPE iceberg)`, `CHECKPOINT` | next |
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
| Read path for Iceberg tables: (a) `datafusion-iceberg`'s provider, which reads through iceberg's `ArrowReader` and `FileIO` (a cache would be an iceberg `Storage` layer; every file open prefetches 512 KiB for the footer); (b) iceberg plans the files and DataFusion's Parquet reader scans them through `ObjectStore` (the 4c cache decision as made; DataFusion's page pruning and scan metrics; requires no delete files and no column renames). Both prune files and row groups in the spike | (a); (b); (b) now, (a) if renames or delete files ever matter | step 4b |

## Decided, not yet in a change

Decisions from exploration that a planned change must pick up in its
`design.md`; remove them here once captured.

| Decision | For step |
|---|---|
| Deletes are copy-on-write: `DELETE`/`UPDATE` rewrite the data files that hold affected rows and commit them in place of the old ones; no delete files, so readers and the 4c cache only ever see plain Parquet. Proven in 4a: upstream `iceberg::cow_rewrite` (merged) plans candidate files from the predicate, reads them, applies a batch rewriter and writes the replacements; rows where the predicate is NULL are kept. The predicate must go through DataFusion's `ExprSimplifier` before `convert_filters_to_predicate`, which does not convert `BETWEEN`; otherwise every file becomes a candidate | 4d |
| Catalog: scratchdb's own file-based catalog implementing iceberg-rust's `Catalog` trait, no catalog service or database; it can later also hold schemas, views and users. Proven in 4a: a table's current metadata is the highest `v<N>.metadata.json`; a commit checks its requirements against the latest metadata, writes and syncs the new metadata under a temporary name and hard-links it to `v<N+1>` (fails if it exists; conditional put on S3 in step 8). 16 concurrent commits from one version produce exactly one winner; with retry none is lost. Tables need an iceberg `Runtime` handle (scratchdb passes its own) | 4b |
| Versions: `iceberg` at git rev `90e454aa` (iceberg-rust main) and `iceberg-datafusion` at git rev `ef8b51f` (`apache/datafusion-iceberg` main), both on DataFusion 56 / arrow 60 and merged upstream; switch to crates.io once releases match. Both go into "Pinned dependencies" in `AGENTS.md`. Delta Lake was not tested, since Iceberg passed every criterion | 4b |
| Copy-on-write commit: iceberg-rust commits only appends (`fast_append`, used by `datafusion-iceberg`'s `INSERT` through our catalog's `update_table`). Overwrite and rewrite-files are open pull requests (#3564 MergingSnapshotProducer, #3585 RewriteFiles, #3300 overwrite). Until they merge, scratchdb commits copy-on-write itself in one module behind one function (`replace_files(table, removed, added)`, about 200 lines in the spike) from public API: it rewrites the manifests that hold removed files, adds a manifest for new files, writes a manifest list and commits `AddSnapshot` + `SetSnapshotRef` under `UuidMatch` + `RefSnapshotIdMatch`. Snapshot totals are computed by hand and `main`'s retention is reset to the default, because iceberg keeps both crate-private. pyiceberg 0.12.0 and DuckDB 2.0.1 read the result correctly. 4b's `design.md` names the module and the pull requests to watch, and swaps in upstream once merged | 4b, 4d |
| The table data cache holds Parquet bytes (compressed, as on disk), not decoded Arrow: a caching layer under DataFusion's file access (`ObjectStore`), counted against `memory_limit` and scanned by DataFusion's Parquet reader, so cached data keeps row-group and page pruning; the same layer later fronts S3 (step 8). A decoded Arrow tier only if the step 5 benchmark shows decoding is the bottleneck. In-memory tables stay uncompressed until 4c replaces them | 4c |
| Parquet write settings serve the 4c cache: fixed defaults for all columns (dictionary encoding, page index, row groups sized for pruning, LZ4 or low-level ZSTD); per-column choice and SQL overrides come with step 6; consider sorting (clustering) on load | 4b |
| CLI output format stays `table` whether or not stdout is a terminal (same output on screen and in a pipe; agents read tables well; CSV blurs NULL and empty string, JSON is token-heavy and drops NULLs). Agents that parse output pass `--format csv\|json` (listed in `scratchdb --help`); no `--json`/`--csv` shortcuts | 9 |
| No HTTP+JSON interface: agents that run code use Flight SQL through ADBC or the CLI, tool-calling agents use MCP; the remaining niche (HTTP without shell or MCP) does not justify another transport to maintain and secure | 9 |
