# Roadmap

Each step is one OpenSpec change. Update this file when a change is proposed
(status → `in progress`, link the change) and when it is archived
(status → `done`, link the archive). Steps marked *tooling* or *spike* change
nothing a user can observe and are done without an OpenSpec change; what they reveal
(missing SQL, performance contracts) becomes regular steps. The architecture behind the order is in
[`AGENTS.md`](AGENTS.md#architecture-in-one-page).

This is the Zig rewrite. Steps Z1–Z9 rebuild what the Rust version (branch
`main`) does, without its Postgres compatibility (see "Dropped from the
reference" below); their target behavior is in `openspec/reference/` and the
`.slt` files in `tests/slt/`. Steps after Z9 carry over from the Rust roadmap.
"Reference" names the capabilities a step takes from `openspec/reference/`.

| # | Step | Description | Reference | Status |
|---|---|---|---|---|
| Z1 | Walking skeleton | SQL core without tables: SLT runner with `onlyif` labels, non-interactive CLI (`-c`, stdin, `--format`), tokenizer and parser, Arrow-layout column vectors, vectorized evaluation of `SELECT`/`VALUES` with one derived table in `FROM` and `WHERE` (expressions, NULL semantics, `CASE`, casts, categorized errors, result column names) | query-execution, cli-shell | in progress ([change](openspec/changes/zig-walking-skeleton/)) |
| Z1b | Interactive shell | `scratchdb` without `-c` on a terminal: prompt, multi-line statements, line editing, history, `.help`, `.quit` | cli-shell | planned |
| Z2 | Parquet reader | `SELECT ... FROM '<file>.parquet'`, globs and `read_parquet`; Thrift metadata, PLAIN/dictionary/RLE/delta encodings, Snappy and zstd decompression; projection and row-group pruning | parquet-reader | planned |
| Z3 | Relational operators | `WHERE`, `GROUP BY` with aggregates, `ORDER BY`, `LIMIT`, joins (hash join), subqueries, CTEs, window functions | query-execution | planned |
| Z4 | Types and naming | SQL type names in results, `typeof()`, casts between all supported types, dates, timestamps and decimals | sql-types, query-execution | planned |
| Z5 | Settings and introspection | `SET`/`SHOW`, `SET GLOBAL`, `SHOW ALL`, `DESCRIBE`, `version()`, `information_schema` | sql-admin | planned |
| Z6 | In-memory tables | `CREATE TABLE` with NOT NULL, DEFAULT, PRIMARY KEY and UNIQUE, `INSERT`, `CREATE TABLE AS`, `DROP TABLE`; views and schemas; transaction statements as no-ops | catalog, table-storage | planned |
| Z7 | Export | `COPY (query \| table) TO '<path>'`: Parquet, CSV and JSON writers with format, overwrite, header and delimiter options | data-export | planned |
| Z8 | Memory limit | One accounting allocator for the process enforcing `memory_limit` (`SET GLOBAL`); sorts, aggregations and joins spill; `scratchdb_memory()` | memory-management | planned |
| Z9 | Arrow Flight SQL | `scratchdb serve` with password auth and `--listen`; HTTP/2, gRPC and protobuf, Arrow IPC; statements, prepared statements, streamed results, metadata calls, bulk ingest, `flight_port` | server, flight-sql | planned |
| 4a | Table format spike (*spike*) | Implement the minimum of the chosen table format: create, append, delete rows, replace, atomic commit with conflict detection, reopen after restart | — | planned |
| 4b | Persistent tables | Tables survive restarts: they are written to the data directory in the chosen format and loaded back into memory at startup; `ATTACH`, `CHECKPOINT` | — | planned |
| 4c | Larger-than-memory tables | Table data lives in files and memory caches it: queries read through the cache, loads stream to disk and commit atomically, and `memory_limit` sizes the cache instead of capping table data | — | planned |
| 4d | DML | `UPDATE`, `DELETE`, `MERGE` on persistent tables | — | planned |
| 5 | Benchmark baseline (*tooling*) | Compare with DuckDB, ClickHouse, Exasol and the Rust version once persistence is in place: ClickBench and TPC-H-derived SF10 over Parquet, in-memory and persisted tables, queries through Flight SQL; data generated, not committed | — | planned |
| 6 | Column compression | scratchdb picks each column's Parquet encoding and codec from its data; settings override them per table and per column through SQL; defaults set from the step 5 measurements | — | planned |
| 7 | Users and permissions | Required before any interface listens beyond localhost: `CREATE USER`, `GRANT`, `REVOKE`, file-access policy as settings | — | planned |
| 8 | S3 / object storage | `s3://` paths wherever paths are accepted, credentials with `CREATE SECRET`; HTTP client, SigV4 and TLS | — | planned |
| 9 | MCP | An MCP server for tool-calling agents; system tables for sessions and running queries; `KILL QUERY` | — | planned |
| 10 | Scale-out | Several nodes over shared storage running distributed plans; system tables for nodes, `ALTER SYSTEM` for cluster membership | — | planned |

## Open questions

Decide each one no later than the step named; record the decision in that
change's `design.md` and remove it here.

| Question | Options | Decide by |
|---|---|---|
| Release build mode: `small` drops Zig's runtime safety checks (bounds, overflow, null unwraps become undefined behavior), `safe` keeps them at some size and speed cost. Measure both on the Z1 binary | `small`; `safe`; `safe` with hot kernels marked `@setRuntimeSafety(false)` | Z1 |
| Regenerating Parquet fixtures: the generator was the Rust `xtask` on `main`; the checked-in files stay valid | our own Parquet writer once Z7 has one; a pyarrow script run with `uv`; keep generating on `main` | Z2 |
| Snappy and zstd: Zig's std decompresses zstd but has no Snappy and no zstd encoder | own Snappy (small, simple); C `zstd` for encoding at Z7; own zstd encoder | Z2 (decode), Z7 (encode) |
| HTTP/2 and gRPC for Flight SQL | own HTTP/2 + HPACK + protobuf; C `nghttp2` | Z9 |
| Transaction statements (`BEGIN`, `COMMIT`, `ROLLBACK` as no-ops) existed so Postgres drivers work; ADBC and JDBC may still send them | keep as no-ops; drop until real transactions | Z6 |
| `--listen` syntax with a single protocol: `name=port` entries were for choosing among Postgres wire and Flight SQL | keep `--listen flight=<port>` (room for MCP over HTTP later); a plain `--port` | Z9 |
| Table format, now that we implement it ourselves: Iceberg needs Avro manifests and JSON metadata; Delta Lake needs a JSON log and Parquet checkpoints | Iceberg; Delta Lake | 4a |
| Introspection surface: `scratchdb_*()` table functions (as `scratchdb_memory()`) or views in a system schema | keep table functions; system schema with views; both | 9 |

## Dropped from the reference

`openspec/reference/` describes the Rust version. These parts of it are not
rebuilt; changes skip them when copying requirements, and `.slt` records for
them were removed. The `pg-wire` and `pg-catalog` reference capabilities and
their tests are deleted.

| Dropped | Where it still appears in the reference |
|---|---|
| Postgres wire protocol (`pg` listener, `pg_port`, SQLSTATEs, Postgres client settings `application_name` and `extra_float_digits`) | `server` (Serve command, Listener selection, Server password: the `pg` parts and `psql` hints), `sql-admin` (Bootstrap settings: `pg_port`; Postgres client settings) |
| Postgres catalog (`pg_catalog` schema, `current_user`, `::regclass`, Postgres-syntax statements) | `flight-sql` (metadata scenarios list `pg_catalog` among schemas; ingest into `pg_catalog`) |

## Decided, not yet in a change

Decisions from exploration that a planned change must pick up in its
`design.md`; remove them here once captured.

| Decision | For step |
|---|---|
| Rewrite in Zig, from scratch, on branch `zig-rewrite`; the Rust code is removed here and stays on `main` as reference and differential-test oracle | Z1 |
| Z1 SQL scope: `SELECT` and `VALUES`; one derived table in `FROM` (`(VALUES ...) [AS] t[(cols)]` or a subquery); `WHERE`; expressions (arithmetic, comparison, `AND`/`OR`/`NOT`, `IS [NOT] NULL`, `CASE`, `CAST`/`::`, `\|\|`); types `BOOLEAN`, `INTEGER`, `BIGINT`, `DOUBLE`, `DECIMAL(p,s)`, `VARCHAR`; a few functions (`upper`, `lower`, `length`, `nullif`, `coalesce`). Records needing later features (aggregates, `ORDER BY`, `LIMIT`, CTEs, windows, tables, ...) wait behind `onlyif` labels. The interactive shell is step Z1b; in Z1, `scratchdb` without `-c` reads SQL from stdin until end of input | Z1 |
| Decimal literals (`1.5`, `0.1`) are exact `DECIMAL(p,s)`, as in PostgreSQL and DuckDB: `0.1 + 0.2 = 0.3` is true. Deviates from the reference, where they were `DOUBLE` (`sql-types`: `typeof(1.5)` is `DOUBLE`; `query-execution`: `7.0 / 2`), for ease of use | Z1, Z4 |
| Strings and numbers mix by the PostgreSQL rule: a quoted literal takes the type its context needs, in comparisons and arithmetic alike (`1 = '1'` is true, `1 + '5'` is 6, `1 = 'abc'` is a `type` error naming `'abc'`); typed values never convert implicitly, so `int_col = text_col` is a `type` error that suggests a `CAST`. Deviates from the Rust version, which converted columns in comparisons but not literals in arithmetic (as DuckDB 2.0 does) | Z1 |
| No Postgres compatibility: no Postgres wire protocol, no `pg_catalog`; Flight SQL is the only network protocol. SQL semantics still follow PostgreSQL where engines differ, unless a friendlier dialect serves ease of use | all |
| Zig 0.17.1, pinned exactly (`minimum_zig_version`); upgrades are changes of their own | Z1 |
| Dependencies: the database itself is our own code; well-established Zig or C libraries and tools that help (general-purpose work, or helpers such as a parser generator) may be used, each confirmed by the project owner first and recorded in AGENTS.md "Dependencies" with its binary-size cost | all |
| The SLT runner is written in Zig and calls the engine in-process (fresh database per file); the `.slt` files stay in sqllogictest format, and records needing a later feature carry `onlyif <label>`; the runner reports records waiting per label | Z1 |
| Specs restart: the Rust version's specs are `openspec/reference/` (read-only target); Zig changes copy requirements from there into delta specs as `ADDED` | all |
| Execution model: vectorized push pipelines, as in DuckDB (push since 2021), HyPer/Umbra and Snowflake. A plan is cut into pipelines at pipeline breakers (hash-table build, sort, aggregation); a source pushes batches through a pipeline's operators into a sink. Parallelism comes later as morsel-driven execution (threads take chunks of a source and run the whole pipeline), without exchange operators. Rejected: pull/Volcano (PostgreSQL, SQLite, MySQL by row; MonetDB/X100 by batch), which needs exchange operators for parallelism; compiled pipelines (HyPer/Umbra, Spark), which need a code generator too large for a small binary. Z1 is single-threaded, but its operators already follow this shape | Z1, Z3 |
| Batch size: 2,048 values, a compile-time constant (build option, not a SQL setting), as in DuckDB (`STANDARD_VECTOR_SIZE`) and within MonetDB/X100's measured optimum of roughly 1K–4K; one 8-byte column is 16 KB, so a few columns stay in L1/L2. Rejected: a runtime setting (DataFusion 8,192, ClickHouse ~65,000 `max_block_size`), which gives up fixed-size arrays and loop unrolling. Re-check in the step 5 benchmark | Z1, 5 |
| Strings in batches are string views ("German strings", Arrow `Utf8View` layout): 16 bytes per value, up to 12 bytes inline, otherwise length, 4-byte prefix and a reference into a data buffer that must outlive every batch using it. As in DuckDB (`string_t`), Umbra (which introduced it), Velox and Polars (since 2024). Flight SQL converts to classic `Utf8` for clients that cannot read views. Rejected: classic offsets + bytes (ClickHouse, Arrow `Utf8`), which copies characters on every filter and sort | Z1, Z9 |
| `DECIMAL(p,s)` is a scaled integer: 64-bit for p ≤ 18, 128-bit for p ≤ 38; p > 38 is a `type` error; overflow is an `execution` error. As in Spark; the 38-digit ceiling matches DuckDB (16/32/64/128-bit widths, tested 2.0.1), Snowflake and BigQuery `NUMERIC`. Two widths halve the decimal kernels compared with DuckDB. Rejected: 256-bit (ClickHouse, BigQuery `BIGNUMERIC`) and arbitrary precision (PostgreSQL `numeric`, variable-length, slow in vectorized kernels) | Z1 |
| Division: `/` never truncates. Integer and decimal operands divide as `DECIMAL` with result scale `max(s1, min(s1 + 6, 12))` (Snowflake's rule; SQL Server is similar), so `7 / 2` = `3.500000`, `1.0 / 3` = `0.3333333`, and `0.3 / 3 = 0.1` is true; precision follows from the operands, capped at 38. `//` is truncating integer division (`7 // 2` = 3), as in DuckDB. Deviates from PostgreSQL, SQL Server and SQLite (`7 / 2` = 3) for ease of use (the `sum(x) / count(*)` trap), as DuckDB, MySQL, Oracle, Snowflake, Spark and ClickHouse do; unlike DuckDB (tested 2.0.1: `/` returns `DOUBLE`, `0.3 / 3 = 0.1` is false) it keeps decimals exact. With a `DOUBLE` operand the result is `DOUBLE` | Z1 |
| Division by zero (`/`, `//`, `%`, every numeric type, `DOUBLE` included) is an `execution` error that names the expression and says how to get `NULL` instead (`x / NULLIF(y, 0)`), as DuckDB's message does for `//` and `%` (tested 2.0.1, which also suggests `TRY(...)`). As in PostgreSQL, SQL Server, Oracle, Snowflake and Spark 4. Rejected: `NULL` (SQLite tested, MySQL, Spark before 4.0), which hides bad data; `inf`/`nan` (DuckDB and ClickHouse for `/`), which only exists for `DOUBLE`. A `TRY(...)` function may come later | Z1 |
| Names (columns, tables, schemas, aliases) match case-insensitively, quoted or not, and keep their spelling as written (`SELECT 1 AS MyCol` returns column `MyCol`), as in DuckDB and SQLite (both tested), SQL Server, BigQuery and MySQL columns. If several names differ only in case, an exact-case match wins; otherwise the reference is a `binding` error listing the candidates (DuckDB 2.0.1 silently picks one, tested). Deviates from PostgreSQL (folds unquoted names to lower case) and the SQL standard, Oracle and Snowflake (fold to upper case), which force quotes on mixed-case Parquet and CSV columns; ClickHouse is case-sensitive | Z1 |
| Integers: integer literals are `BIGINT` (too large for 64 bits: `DECIMAL(p,0)`); `+ - *` on smaller integer types (`INTEGER`, later `SMALLINT`, `TINYINT`) widen to `BIGINT`, so `int_col + int_col` cannot overflow at 2^31; comparisons do not widen the result type. 64-bit overflow is an `execution` error naming the expression and suggesting `CAST(... AS DECIMAL(38,0))`. As in MySQL and BigQuery (64-bit integer arithmetic); ClickHouse widens too but wraps silently. Deviates from PostgreSQL and DuckDB (tested 2.0.1: `1` is `INTEGER`, `2147483647 + 1` is an overflow error); rejected Snowflake's `NUMBER(38,0)` for every integer (128-bit arithmetic everywhere) and SQLite's silent switch to floating point (tested) | Z1 |
| Value text (CLI, SLT runner, `CAST(... AS VARCHAR)`): `DECIMAL` keeps its scale (`1.50`, `7 / 2` → `3.500000`), as in PostgreSQL, DuckDB (tested), Snowflake and SQL Server, not trimmed as in ClickHouse; `DOUBLE` uses the shortest text that reads back exactly, with `.0` on whole numbers and exponent form for very large or small values (`3.0`, `0.30000000000000004`, `1e+20`, `1e-07`), as in DuckDB and SQLite (both tested), where PostgreSQL and ClickHouse print `3`; `BOOLEAN` is `true`/`false`, as in DuckDB (tested) and ClickHouse, not PostgreSQL's `t`/`f` or SQLite's and MySQL's `1`/`0`. In `--format json`, decimals are JSON numbers with their exact digits (DuckDB writes strings, tested) | Z1 |
| `.slt` expectations inherited from the Rust version that contradict these decisions are corrected in the change that implements the feature (Z1: `queries_without_tables.slt` expects `7 / 2` = `3` and `7.0 / 2` = `3.5`; with the division and value-text rules they are `3.500000` and `3.5000000`; Z4: `sql-types` expects `typeof(1.5)` = `DOUBLE`) | Z1, Z4 |
| Arrow's memory layout for column vectors, so Flight SQL sends batches without conversion | Z1 |
| Memory accounting from the start: allocations that count against `memory_limit` go through one accounting allocator, even before Z8 enforces a limit | Z1 |
| Deletes are copy-on-write: `DELETE`/`UPDATE` rewrite the data files that hold affected rows and commit them in place of the old ones; no delete files, so readers and the 4c cache only ever see plain Parquet | 4a, 4d |
| Catalog: scratchdb's own file-based catalog; a table's current metadata file is swapped atomically (rename on local disk, conditional put on S3 in step 8). No catalog service or database; it can later also hold schemas, views and users | 4a, 4b |
| The table data cache holds Parquet bytes (compressed, as on disk), not decoded columns, counted against `memory_limit` and scanned by our Parquet reader, so cached data keeps row-group and page pruning; the same layer later fronts S3 (step 8). A decoded tier only if the step 5 benchmark shows decoding is the bottleneck | 4c |
| Parquet write settings serve the 4c cache: fixed defaults for all columns (dictionary encoding, page index, row groups sized for pruning, LZ4 or low-level ZSTD); per-column choice and SQL overrides come with step 6; consider sorting (clustering) on load | 4b |
| CLI output format stays `table` whether or not stdout is a terminal (same output on screen and in a pipe; agents read tables well; CSV blurs NULL and empty string, JSON is token-heavy and drops NULLs). Agents that parse output pass `--format csv\|json` (listed in `scratchdb --help`); no `--json`/`--csv` shortcuts | Z1, 9 |
| No HTTP+JSON interface: agents that run code use Flight SQL through ADBC or the CLI, tool-calling agents use MCP; the remaining niche (HTTP without shell or MCP) does not justify another transport to maintain and secure | 9 |
