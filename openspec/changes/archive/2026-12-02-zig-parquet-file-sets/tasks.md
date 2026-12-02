## 1. Fixtures

- [x] 1.1 `scripts/fixtures.py` (design D9): `glob/` tree, `evolve/`, `clash/`, `ambiguous/`, `wide_decimal/`, `filename_column.parquet`, `pruning.parquet` (statistics on, second row group's chunks overwritten with `0xAB`), `garbage/good.parquet` and `garbage/broken.parquet`; run `zig build fixtures`; check with DuckDB the glob results (where DuckDB's rules agree: no `.`/`_` names involved), the union-by-name rows of `evolve/` (`union_by_name=true`), and with pyarrow that `pruning.parquet` and `garbage/broken.parquet` have intact statistics and fail on reading the damaged chunks
- [x] 1.2 `testdata/README.md`: the new fixtures

## 2. SQL logic tests (first, failing)

- [x] 2.1 `tests/slt/parquet-reader/query_by_path.slt`: "Glob in a quoted path", "Glob table named by its pattern"
- [x] 2.2 `tests/slt/parquet-reader/read_failures.slt`: the `read_parquet` and glob failure scenarios (remove `onlyif parquet_files` from the existing records)
- [x] 2.3 `tests/slt/parquet-reader/read_parquet.slt`: every scenario of "read_parquet table function" (the `COUNT`/`SUM` records keep `onlyif aggregates`/`onlyif order_by`)
- [x] 2.4 `tests/slt/parquet-reader/file_sets.slt`: every scenario of "Parquet file sets"
- [x] 2.5 `tests/slt/parquet-reader/combining_schemas.slt`: every scenario of "Combining file schemas"
- [x] 2.6 `tests/slt/parquet-reader/source_file_column.slt`: every scenario of "Source file column"
- [x] 2.7 `tests/slt/parquet-reader/pruning.slt`: every scenario of "Row-group pruning"

## 3. File access (`src/fs/`)

- [x] 3.1 `src/fs.zig` and `src/fs/file.zig` (design D1, D3): open, size, `readAt` into a caller's buffer; errors with `io` category and the path (missing, permission, directory, short read); unit tests on temporary files
- [x] 3.2 `src/fs/glob.zig` (design D7): pattern parsing (literal prefix, `**`, escapes), segment matcher with the `.`/`_` rule; unit tests for every rule of "Parquet file sets"; fuzz test of the matcher against a slow recursive reference matcher
- [x] 3.3 Expansion over `std.Io.Dir`: depth-first walk, `**` without following directory links, regular files only, byte-order sort, "no files" error; unit tests over `testdata/glob/`

## 4. Parquet: footers, chunk ranges, statistics, widening

- [x] 4.1 `parquet.File.open` from a tail and the file size (design D3), `File.chunkRange`, `ColumnReader` over one chunk's bytes; test helper that slices embedded files; all existing parquet unit and conformance tests pass unchanged in substance
- [x] 4.2 `metadata.zig`: decode `Statistics` (design D8); unit tests on the fixtures' statistics (`pruning.parquet`, `encodings.parquet`, an Impala file with deprecated statistics)
- [x] 4.3 Output conversion to a wider table type (design D5): `INT32` → `BIGINT`, decimal rescaling into `i64`/`i128`, also for dictionaries; unit tests over `evolve/` and hand-made files

## 5. Binding

- [x] 5.1 `read_parquet` in `FROM` (design D2): argument checks, name `read_parquet`, aliases; quoted paths with globs, pattern names; `bound.Source.parquet` with `files`
- [x] 5.2 Combined schema (design D5): name matching, appended columns, type combination, errors naming both files; unit tests for the combination rules
- [x] 5.3 Virtual `filename` column (design D6): not in `*`, qualified names, real column wins

## 6. Execution

- [x] 6.1 `exec.pipeline.run` gets `Env { io }`; `session` passes `Database.io` (design D4)
- [x] 6.2 Scan over files (design D3, D5, D6): open per file, read chunk ranges per row group, map table columns (missing → NULL), `filename` constant vectors, free chunk buffers after a row group; existing `zig build slt` passes
- [x] 6.3 `exec/prune.zig` (design D8): `canSkip` for comparisons (with widening casts), `IS [NOT] NULL`, `AND`/`OR`, NULL constants; bounds from `min_value`/`max_value`, deprecated `min`/`max` only for `BOOLEAN`/`INT32`/`INT64`, NaN and ±0; file skipping on `filename`; unit tests for every rule and for missing, deprecated and malformed statistics
- [x] 6.4 Scan calls pruning per file and row group before reading any chunk
- [x] 6.5 NaN in comparisons (found while applying): `orderDouble` in `exec/eval.zig` with a kernel unit test; fixture `nan.parquet`; `tests/slt/query-execution/nan_comparison.slt` (delta spec `query-execution`, scenario "NaN equals itself and sorts above every number")

## 7. Runner and docs

- [x] 7.1 Add `parquet_files` to `SessionEngine.supported` (`src/slt.zig`); remove the `onlyif parquet_files` lines; check that the records in `tests/slt/data-export/` and `tests/slt/sql-admin/` that also need other labels keep those
- [x] 7.2 `AGENTS.md`: repository layout (`src/fs/`, import order), engine notes (how a file set is bound and scanned, byte ranges, pruning), the `parquet_files` label leaves the label list
- [x] 7.3 `README.md`: `read_parquet`, globs, `filename`
- [x] 7.4 `ROADMAP.md` (when archiving): Z2c done, Z2e next; remove the captured Z2c decisions from the "Decided" table
- [x] 7.5 When archiving: delete `openspec/reference/parquet-reader/` (every requirement is then in `openspec/specs/`)
- [x] 7.6 Record in `design.md` anything implementation changed

## 8. Verification

- [x] 8.1 `zig build check` passes
- [x] 8.2 `openspec validate zig-parquet-file-sets --strict` passes
