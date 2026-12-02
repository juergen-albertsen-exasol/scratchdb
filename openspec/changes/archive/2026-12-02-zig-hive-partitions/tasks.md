## 1. Fixtures

- [x] 1.1 `scripts/fixtures.py` (design D4): `hive/sales/`, `hive/mixed/`, `hive/clash/`, `hive/fname/`, `hive/repeat/`, `hive/case/`, `hive/odd/`, `hive/types/{int,zero,big,dec,date,nulls}/`, `hive/text/`, `hive/key/`, `hive/garbage/` (both `broken.parquet` damaged with `damage_row_group`); run `zig build fixtures`; check with DuckDB 2.0.1 the results where its rules agree with ours (`sales`, `types/int`, `types/zero`, `types/big`, `types/dec`, `text` except `%FF`, `clash`; with `hive_types_autocast` where needed for `date`), and that `git status` shows every directory name exactly as specified
- [x] 1.2 `testdata/README.md`: the `hive/` fixtures

## 2. SQL logic tests (first, failing)

- [x] 2.1 `tests/slt/parquet-reader/query_by_path.slt`: no new records ("Query a Parquet file by path" only points to partition columns); existing records still pass
- [x] 2.2 `tests/slt/parquet-reader/hive_partitions.slt`: every scenario of "Hive partition columns"
- [x] 2.3 `tests/slt/parquet-reader/partition_value_types.slt`: every scenario of "Partition value types" (type letters `I`/`T` pin `BIGINT` and `VARCHAR`)
- [x] 2.4 `tests/slt/parquet-reader/partition_value_text.slt`: every scenario of "Partition value text"
- [x] 2.5 `tests/slt/parquet-reader/partition_pruning.slt`: every scenario of "Skipping files by partition value"

## 3. Path parsing (`src/plan/partition.zig`)

- [x] 3.1 `parse` (design D1): segments, last segment dropped, exactly one `=` with a non-empty key, outermost repeated key wins (case-insensitive), the NULL marker; unit tests for each rule, relative and absolute paths, `./` and `../` segments, a path without directories
- [x] 3.2 `decode`: `%XX` in either letter case, malformed `%`, `+`, multi-byte UTF-8, invalid UTF-8 kept raw; unit tests
- [x] 3.3 `inferType`: integers with sign, `0`, leading zeros, `BIGINT` range bounds (`-9223372036854775808`, `9223372036854775807`, one beyond each), empty string, only NULLs; unit tests
- [x] 3.4 Fuzz test with seed inputs: `parse` then `decode` on arbitrary bytes never panics, every pair has a non-empty key, and decoded text is valid UTF-8 whenever the input segment was

## 4. Binding and scan

- [x] 4.1 `bound.ParquetFile.columns` as `[]const Fill` (design D2); scan builds constant vectors from `Fill.constant`; `fileStats` from constants; `filename` values moved into `Fill`; existing `zig build slt` and unit tests pass unchanged (pure refactor, commit separately as `refactor:`)
- [x] 4.2 Partition keys collected before footers, file columns matching a key hidden in `Schema.add`, partition columns after file columns, `filename` hidden by a partition key (design D3); unit tests for the combination with partition keys
- [x] 4.3 Per-file partition values converted to the column types; errors returned, never asserted
- [x] 4.4 `zig build slt -- parquet-reader` passes, including the pruning records of 2.5

## 5. Docs

- [x] 5.1 `AGENTS.md` engine notes: binding step 3 mentions partition columns and per-file constants
- [x] 5.2 `README.md`: partitioned directories in the Parquet section
- [x] 5.3 `ROADMAP.md` (when archiving): Z2e done, Z2d next; remove the "Z2e behavior" row and the Z2e row of the "Decided" table
- [x] 5.4 Record in `design.md` anything implementation changed; resolve or move the open question (non-UTF-8 directory names) to `ROADMAP.md`

## 6. Verification

- [x] 6.1 `zig build check` passes
- [x] 6.2 `openspec validate zig-hive-partitions --strict` passes
