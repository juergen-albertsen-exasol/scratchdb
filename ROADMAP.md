# Roadmap

Each step is one OpenSpec change. Update this file when a change is proposed
(status → `in progress`, link the change) and when it is archived
(status → `done`, link the archive). Steps marked *tooling* or *spike* change
nothing a user can observe and are done without an OpenSpec change; what they reveal
(missing SQL, performance contracts) becomes regular steps. The architecture behind the order is in
[`AGENTS.md`](AGENTS.md#architecture-in-one-page).

Steps Z1–Z9 implement the target behavior in `openspec/reference/` and the
`.slt` files in `tests/slt/`, without Postgres compatibility (see "Dropped from
the reference" below).
"Reference" names the capabilities a step takes from `openspec/reference/`.

| # | Step | Description | Reference | Status |
|---|---|---|---|---|
| Z1 | Walking skeleton | SQL core without tables: SLT runner with `onlyif` labels, non-interactive CLI (`-c`, stdin, `--format`), tokenizer and parser, Arrow-layout column vectors, vectorized evaluation of `SELECT`/`VALUES` with one derived table in `FROM` and `WHERE` (expressions, NULL semantics, `CASE`, casts, categorized errors, result column names) | query-execution, cli-shell | done ([archive](openspec/changes/archive/2026-12-01-zig-walking-skeleton/)) |
| Z1b | Interactive shell | `scratchdb` without `-c` on a terminal: prompt, multi-line statements, line editing, history, `.help`, `.quit` | cli-shell | done ([archive](openspec/changes/archive/2026-12-01-zig-interactive-shell/)) |
| Z2a | Parquet reader: one file | `SELECT ... FROM '<file>.parquet'`: Thrift footer metadata, the types of the fixtures, PLAIN encoding, definition levels (NULLs), uncompressed and Snappy pages (own decoder); categorized errors for missing, non-Parquet and unsupported files | parquet-reader | done ([archive](openspec/changes/archive/2026-12-01-zig-parquet-one-file/)) |
| Z2b | Parquet encodings and codecs | Every current value encoding: dictionary (`PLAIN_DICTIONARY`, `RLE_DICTIONARY`), `RLE` for booleans, `DELTA_BINARY_PACKED`, `DELTA_LENGTH_BYTE_ARRAY`, `DELTA_BYTE_ARRAY`, `BYTE_STREAM_SPLIT`; data page v2; zstd and gzip through Zig's std | parquet-reader | in progress ([change](openspec/changes/zig-parquet-encodings/)) |
| Z2c | Parquet file sets and pruning | Globs and `read_parquet` over several files, projection (read only the columns a query uses) and row-group pruning from statistics | parquet-reader | planned |
| Z3 | Relational operators | `WHERE`, `GROUP BY` with aggregates, `ORDER BY`, `LIMIT`, joins (hash join), subqueries, CTEs, window functions | query-execution | planned |
| Z4 | Types and naming | SQL type names in results, `typeof()`, casts between all supported types, dates, timestamps and decimals; Parquet columns of the new types (small and unsigned integers, `REAL`, binary, dates, timestamps incl. `INT96`, lists) become readable | sql-types, query-execution | planned |
| Z4b | SQL breadth | The analytical SQL beyond Z3 that PostgreSQL and DuckDB users expect: set operations (`UNION [ALL]`, `INTERSECT`, `EXCEPT`), grouping extensions (`GROUPING SETS`, `ROLLUP`, `CUBE`, `grouping()`), aggregate `FILTER (WHERE ...)`, `DISTINCT ON`, recursive CTEs, and a core function library (string, date/time, math; `string_agg`, percentiles). Checklist: the SQL used by the TPC-DS queries. May be split into sub-steps when proposed | — (no reference spec; specified against PostgreSQL and DuckDB) | planned |
| Z5 | Settings and introspection | `SET`/`SHOW`, `SET GLOBAL`, `SHOW ALL`, `DESCRIBE`, `version()`, `information_schema` | sql-admin | planned |
| Z6 | In-memory tables | `CREATE TABLE` with NOT NULL, DEFAULT, PRIMARY KEY and UNIQUE, `INSERT`, `CREATE TABLE AS`, `DROP TABLE`; views and schemas; transaction statements as no-ops | catalog, table-storage | planned |
| Z7 | Export | `COPY (query \| table) TO '<path>'`: Parquet, CSV and JSON writers with format, overwrite, header and delimiter options | data-export | planned |
| Z8 | Memory limit | One accounting allocator for the process enforcing `memory_limit` (`SET GLOBAL`); sorts, aggregations and joins spill; `scratchdb_memory()` | memory-management | planned |
| Z9 | Arrow Flight SQL | `scratchdb serve` with password auth and `--listen`; HTTP/2, gRPC and protobuf, Arrow IPC; statements, prepared statements, streamed results, metadata calls, bulk ingest, `flight_port` | server, flight-sql | planned |
| Z10 | Shell comforts | The interactive shell beyond Z1b: multi-line editing (a statement edited as one unit across lines, history entries per statement), history saved across sessions, reverse search (Ctrl-R), tab completion of keywords and names, display width of wide characters and combining marks; syntax highlighting if it stays small | cli-shell | planned |
| 4a | Table format spike (*spike*) | Implement the minimum of the chosen table format: create, append, delete rows, replace, atomic commit with conflict detection, reopen after restart | — | planned |
| 4b | Persistent tables | Tables survive restarts: they are written to the data directory in the chosen format and loaded back into memory at startup; `ATTACH`, `CHECKPOINT` | — | planned |
| 4c | Larger-than-memory tables | Table data lives in files and memory caches it: queries read through the cache, loads stream to disk and commit atomically, and `memory_limit` sizes the cache instead of capping table data | — | planned |
| 4d | DML | `UPDATE`, `DELETE`, `MERGE` on persistent tables | — | planned |
| 5 | Benchmark baseline (*tooling*) | Compare with DuckDB, ClickHouse and Exasol once persistence is in place: ClickBench and TPC-H-derived SF10 over Parquet, in-memory and persisted tables, queries through Flight SQL; data generated, not committed | — | planned |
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
| Release build mode: `small` drops Zig's runtime safety checks (bounds, overflow, null unwraps become undefined behavior; overflow on user data is checked in every mode), `safe` keeps them at some size and speed cost. Speed measured in Z1 (`zig build bench`, zig-walking-skeleton design D12: `safe` up to about 2× slower on integer arithmetic); the project owner checks the sizes and decides. `small` until then | `small`; `safe`; `safe` with hot kernels marked `@setRuntimeSafety(false)` | owner's size check |
| Compression encoders for writing Parquet (Z7): Zig's std decompresses zstd but has no zstd encoder and nothing for Snappy | own Snappy encoder (simple); C `zstd` for encoding; own zstd encoder | Z7 |
| HTTP/2 and gRPC for Flight SQL | own HTTP/2 + HPACK + protobuf; C `nghttp2` | Z9 |
| Transaction statements (`BEGIN`, `COMMIT`, `ROLLBACK` as no-ops) existed so Postgres drivers work; ADBC and JDBC may still send them | keep as no-ops; drop until real transactions | Z6 |
| `--listen` syntax with a single protocol: `name=port` entries were for choosing among Postgres wire and Flight SQL | keep `--listen flight=<port>` (room for MCP over HTTP later); a plain `--port` | Z9 |
| Table format, now that we implement it ourselves: Iceberg needs Avro manifests and JSON metadata; Delta Lake needs a JSON log and Parquet checkpoints | Iceberg; Delta Lake | 4a |
| Regex engine for SQL functions (`regexp_matches`, `SIMILAR TO`, ...), which would ship in the binary. The SLT runner already has its own small matcher (`src/slt/regex.zig`), which supports only what test expectations need and is not meant for the engine. DuckDB uses RE2 (linear time); PostgreSQL its own Spencer-based engine | own; RE2; PCRE2 (each library needs the owner's confirmation) | the step that adds regex functions |
| Smaller choices made while specifying Z1 (`2026-12-01-zig-walking-skeleton/design.md` D13: `DECIMAL` alone means `DECIMAL(18,3)`, strings compare by code point, `upper`/`lower` change ASCII only, `1e20` is `DOUBLE`, CSV writes an empty string as `""`, ...) were implemented without explicit review; the owner archived the change without objections. Revisit any of them with a change of its own | keep; change individually | whenever one is questioned |
| Scope of Z4b beyond the TPC-DS checklist: which DuckDB conveniences to add (`QUALIFY`, `PIVOT`/`UNPIVOT`, `GROUP BY ALL`, `SELECT * EXCLUDE`/`REPLACE`), and whether `LATERAL`, `UNNEST` and list functions belong there or with list types; regex functions are a separate open question above | include each, defer each (decided one at a time) | Z4b |
| Introspection surface: `scratchdb_*()` table functions (as `scratchdb_memory()`) or views in a system schema | keep table functions; system schema with views; both | 9 |

## Dropped from the reference

These parts of `openspec/reference/` are not
built; changes skip them when copying requirements, and `.slt` records for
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
| Decimal literals (`1.5`, `0.1`) are exact `DECIMAL(p,s)`, as in PostgreSQL and DuckDB: `0.1 + 0.2 = 0.3` is true. Deviates from the reference, where they were `DOUBLE` (`sql-types`: `typeof(1.5)` is `DOUBLE`; `query-execution`: `7.0 / 2`), for ease of use | Z1, Z4 |
| No Postgres compatibility: no Postgres wire protocol, no `pg_catalog`; Flight SQL is the only network protocol. SQL semantics still follow PostgreSQL where engines differ, unless a friendlier dialect serves ease of use | all |
| Binary sizes are checked by the project owner in occasional spot checks; development work (and agents) only compiles, benchmarks and tests, and never measures sizes or builds the dist targets on its own | all |
| Dependencies: the database itself is our own code; well-established Zig or C libraries and tools that help (general-purpose work, or helpers such as a parser generator) may be used, each confirmed by the project owner first and recorded in AGENTS.md "Dependencies" with its binary-size cost | all |
| Specs: `openspec/reference/` holds the target specs (read-only); Zig changes copy requirements from there into delta specs as `ADDED` | all |
| Execution model: vectorized push pipelines, as in DuckDB (push since 2021), HyPer/Umbra and Snowflake. A plan is cut into pipelines at pipeline breakers (hash-table build, sort, aggregation); a source pushes batches through a pipeline's operators into a sink. Parallelism comes later as morsel-driven execution (threads take chunks of a source and run the whole pipeline), without exchange operators. Rejected: pull/Volcano (PostgreSQL, SQLite, MySQL by row; MonetDB/X100 by batch), which needs exchange operators for parallelism; compiled pipelines (HyPer/Umbra, Spark), which need a code generator too large for a small binary. Z1 is single-threaded, but its operators already follow this shape | Z1, Z3 |
| Batch size: 2,048 values, a compile-time constant (build option, not a SQL setting), as in DuckDB (`STANDARD_VECTOR_SIZE`) and within MonetDB/X100's measured optimum of roughly 1K–4K; one 8-byte column is 16 KB, so a few columns stay in L1/L2. Rejected: a runtime setting (DataFusion 8,192, ClickHouse ~65,000 `max_block_size`), which gives up fixed-size arrays and loop unrolling. Re-check in the step 5 benchmark | Z1, 5 |
| Strings in batches are string views ("German strings", Arrow `Utf8View` layout): 16 bytes per value, up to 12 bytes inline, otherwise length, 4-byte prefix and a reference into a data buffer that must outlive every batch using it. As in DuckDB (`string_t`), Umbra (which introduced it), Velox and Polars (since 2024). Flight SQL converts to classic `Utf8` for clients that cannot read views. Rejected: classic offsets + bytes (ClickHouse, Arrow `Utf8`), which copies characters on every filter and sort | Z1, Z9 |
| `.slt` expectations that contradict the Z1 dialect decisions are corrected in the change that implements the feature (Z4: `sql-types` expects `typeof(1.5)` = `DOUBLE`; it is `DECIMAL(2,1)`) | Z4 |
| Deletes are copy-on-write: `DELETE`/`UPDATE` rewrite the data files that hold affected rows and commit them in place of the old ones; no delete files, so readers and the 4c cache only ever see plain Parquet | 4a, 4d |
| Catalog: scratchdb's own file-based catalog; a table's current metadata file is swapped atomically (rename on local disk, conditional put on S3 in step 8). No catalog service or database; it can later also hold schemas, views and users | 4a, 4b |
| The table data cache holds Parquet bytes (compressed, as on disk), not decoded columns, counted against `memory_limit` and scanned by our Parquet reader, so cached data keeps row-group and page pruning; the same layer later fronts S3 (step 8). A decoded tier only if the step 5 benchmark shows decoding is the bottleneck | 4c |
| Parquet write settings serve the 4c cache: fixed defaults for all columns (dictionary encoding, page index, row groups sized for pruning, LZ4 or low-level ZSTD); per-column choice and SQL overrides come with step 6; consider sorting (clustering) on load | 4b |
| CLI output format stays `table` whether or not stdout is a terminal (same output on screen and in a pipe; agents read tables well; CSV blurs NULL and empty string, JSON is token-heavy and drops NULLs). Agents that parse output pass `--format csv\|json` (listed in `scratchdb --help`); no `--json`/`--csv` shortcuts | Z1, 9 |
| No HTTP+JSON interface: agents that run code use Flight SQL through ADBC or the CLI, tool-calling agents use MCP; the remaining niche (HTTP without shell or MCP) does not justify another transport to maintain and secure | 9 |
| Parquet decompression in Z2: our own Snappy decoder in Zig (decode only; about 150 lines, fuzz-tested), zstd through `std.compress.zstd`, gzip through `std.compress.flate`. Snappy is the default codec of the writers people use (tested: DuckDB 2.0.1 `COPY ... TO` and pyarrow 26 `write_table` both write SNAPPY; Spark too, from documentation). DuckDB bundles Google's C++ snappy (plus zstd, lz4, brotli); ClickHouse reads Parquet through Arrow C++ with Google's snappy; PostgreSQL has no native Parquet reader. Rejected: Google snappy (C++ into the Zig build, size cost) and the snappy-c port (little maintained). Snappy is done (Z2a); zstd and gzip remain | Z2b |
| External conformance suites (all confirmed by the owner as test-only tools; nothing enters the binary). Each suite comes in at the step whose features it exercises, and each step's `design.md` names the external suites it must pass. Cadence: small, checked-in material (chosen `parquet-testing` files, ported cases) runs in `zig build check`; suites that fetch or generate data (SQLite sqllogictest, sqltest, TPC-H/TPC-DS correctness) run in an on-demand `zig build conformance` step (like `zig build compat`, not in `check`), each with a known-failures list that only shrinks, and the runner flags failures that start passing; SQLancer sessions and benchmarks run by hand, not as gates. Data is fetched or generated, never committed | Z2b onward |
| `apache/parquet-testing` (Apache-2.0), the files DuckDB, Arrow C++ and arrow-rs test their readers with: a curated set of about 35 files (~650 KB) checked into `testdata/parquet-testing/` with origin and commit in `testdata/README.md`: the new encodings with their `*_expect.csv` files (`delta_binary_packed`, `delta_byte_array`, `delta_length_byte_array`, `delta_encoding_optional_column`, `delta_encoding_required_column`, `byte_stream_split.zstd`, `byte_stream_split_extended.gzip`, `rle_boolean_encoding`, `alltypes_dictionary`); page v2 and empty pages (`datapage_v2.snappy`, `datapage_v2_empty_datapage.snappy`, `page_v2_empty_compressed`, `empty_data_pages_v1`, `empty_data_pages_v2`, `int32_with_null_pages`); codecs and writer quirks (`concatenated_gzip_members`, `dict-page-offset-zero`, `nulls.snappy`); Z2a types from other writers (`alltypes_plain`, `alltypes_plain.snappy`, `int32_decimal`, `int64_decimal`, `fixed_length_decimal`, `fixed_length_decimal_legacy`); error cases and fuzz seeds (`nation.dict-malformed`, all of `bad_data/`). Left out: encrypted, nested, timestamp/`INT96` (Z4), LZ4/Brotli, and the 450–800 KB tiny-pages files. Rejected: one file per feature (fewer writers and edge cases), DuckDB-checked values instead of the CSVs | Z2b |
| Z2b reads every current (non-deprecated) Parquet value encoding: dictionary, `RLE` (booleans), `DELTA_BINARY_PACKED`, `DELTA_LENGTH_BYTE_ARRAY`, `DELTA_BYTE_ARRAY`, `BYTE_STREAM_SPLIT`. Tested: DuckDB 2.0.1 with `PARQUET_VERSION V2` writes `BYTE_STREAM_SPLIT` for `DOUBLE`/`FLOAT`, `DELTA_BINARY_PACKED` for integers, `DELTA_LENGTH_BYTE_ARRAY` for unique strings, `RLE_DICTIONARY` for repeating ones (default V1: `PLAIN` and `PLAIN_DICTIONARY`); pyarrow 26 writes `RLE_DICTIONARY` by default with page v1 or v2. Spark's v2 writer uses `DELTA_BINARY_PACKED` and `DELTA_BYTE_ARRAY` (from documentation). DuckDB reads all of them; ClickHouse through Arrow C++ (from documentation); PostgreSQL has no Parquet reader. Rejected: only the roadmap's original list, which leaves DuckDB V2 files with `DOUBLE` or unique-string columns unreadable | Z2b |
| Parquet page CRC32 checksums are ignored, like DuckDB 2.0.1 (tested: `datapage_v1-corrupt-checksum.parquet` from `parquet-testing` reads without error) and the defaults of Arrow C++ (`page_checksum_verification`), Spark/parquet-mr (`parquet.page.verify-checksum.enabled`) and arrow-rs (`crc` build feature), all from documentation; corrupt pages still fail through structural checks. An opt-in SQL setting to verify them can come with Z5. Rejected: always verifying (a CRC32 pass over every page, which no engine listed does by default) | Z2b, Z5 |
| From Z3 on, each change ports cases for its area from the PostgreSQL regression tests (`src/test/regress`, the semantic reference) and DuckDB's `test/sql` into its own `.slt` files (Z3: aggregates, joins, window functions, subqueries; Z4: numeric, date, timestamp, casts) | Z3, Z4, Z6 |
| Z4: Parquet files from several writers (Spark incl. `INT96`, DuckDB, parquet-rs, Polars); TPC-H correctness at SF1 over Parquet (data generated with DuckDB, table names replaced by file paths, results compared with DuckDB). "TPC-H-derived" wording only; no official TPC claims | Z4 |
| Z6: SQLite sqllogictest corpus (public domain; needs `CREATE TABLE`/`INSERT`, and set operations from Z4b), sqltest (SQL:2016 Core feature score, elliotchance/sqltest), TPC-DS correctness (needs Z4b: `ROLLUP`, `UNION`, window functions, CTEs; compared with DuckDB) | Z6 |
| Z7: RFC 4180 cases for CSV; files we write are read back by DuckDB and pyarrow | Z7 |
| Z9: Arrow integration gold files and Flight SQL scenarios (`archery`), the ADBC validation suite; `zig build compat` extended. Once Z6 and Z9 are done: SQLancer (TLP, NoREC, PQS) over Flight SQL JDBC, run in sessions to find logic bugs | Z9 |
| Table format: Delta Acceptance Testing (`delta-incubator/dat`) if Delta Lake is chosen; with Iceberg, read/write interop with Spark or pyiceberg | 4a |
| Step 5 adds TPC-DS and the Join Order Benchmark (IMDB) to ClickBench and TPC-H SF10, for speed (correctness is checked earlier); step 9 tests the MCP server with MCP Inspector | 5, 9 |
