## 1. Tests from the spec scenarios

Every SLT file starts with `# spec: openspec/specs/data-export/spec.md — <Requirement>` and uses `$__TEST_DIR__` for `D`.

- [ ] 1.1 `tests/slt/data-export/copy_to_file.slt` ("Copy a query or table to a file"): adapt the column-name and type scenarios to `SELECT *`/`typeof` (D9; keep the `DESCRIBE` records behind `onlyif introspection` without the nullability column), add "COPY in a transaction" (`ROLLBACK` keeps the file, the table loses the row).
- [ ] 1.2 `tests/slt/data-export/file_format.slt` ("File format"): `.jsonl`/`.ndjson` targets succeed; `FORMAT` contradicting `.json`.
- [ ] 1.3 `tests/slt/data-export/parquet_files.slt` ("Parquet files written"): "Every type round-trips" (values and `typeof` of each column), "Several row groups and pruning" (count, sum, the filtered count), "NULLs and NaN in Parquet", "Interval that Parquet cannot hold" (both intervals, then the file does not exist: reading it is an `io` error), "List column in Parquet" (the `type` error, and the JSON target succeeds). Also: a table with more than 2,048 rows and long strings (> 12 bytes, > 64 bytes) round-trips; a `WHERE` on a column of the written file prunes nothing wrongly (results equal with and without the file's statistics: compare against the source).
- [ ] 1.4 Remove the comments that defer checks to "a Zig test (added with the step that implements it)" once group 1.5 has them.
- [ ] 1.5 Zig tests in `src/session/session.zig` with a temporary directory: exact file contents of "CSV by extension", "CSV quoting and NULL", "CSV empty string and white space", "JSON by extension, NULL leaves the key out", "JSON lines extensions and case", "FORMAT with an unrecognized extension", "FORMAT as a quoted string, with WITH", "JSON value kinds", "NaN in JSON", "No header, semicolon delimiter", "HEADER without a value", the JSON lists of "List column in Parquet"; "Target is a directory" (still a directory); "Directory target" and "Missing parent directory" (nothing created); "Failing query creates no file", "Failing overwrite keeps the old file" and "Unknown source table" (the directory's listing is exactly as expected: no temporary files); the row groups and statistics of "Several row groups and pruning" and the maximum of "NULLs and NaN in Parquet" (read with `parquet.File.open`).

## 2. Parquet building blocks

- [ ] 2.1 `parquet/thrift.zig`: `Writer` (D6). Unit tests: structs with every field kind, nested structs and lists, large field-id gaps, read back with `Reader`.
- [ ] 2.2 `parquet/snappy.zig`: `encode`, `maxEncodedLen` (D7). Unit tests: empty input, short literals, long runs, data across the 64 KiB block boundary, incompressible bytes, all round-tripped through `decode`; a fuzz test (round trip) with seed inputs.
- [ ] 2.3 `parquet/writer.zig`: `Writer` (D5): schema elements, pages with definition levels, statistics, row groups, footer. Unit tests write files and read them back with `parquet.File` and `ColumnReader`: every `WriteType`, NULLs, empty file, several pages per chunk, several row groups, statistics bounds (NaN left out, long strings without bounds).

## 3. Statement

- [ ] 3.1 `sql/ast.zig` and `sql/parser.zig`: `ast.Copy` and `COPY` parsing (D1); `copy` leaves `later_statements`. Parser unit tests (table, qualified name, query, `WITH`, options with words, strings, numbers and no value, `COPY ... FROM`, trailing tokens) and fuzz seed inputs.
- [ ] 3.2 `plan/binder.zig`: `bindCopy` (D2) with every option, format and path error.
- [ ] 3.3 `types/text_formats.zig`: CSV field and JSON string writers (D8), used by `cli/output.zig`; CLI tests unchanged.
- [ ] 3.4 `fs/output.zig`: `Output` (D3). Unit tests: create and commit, existing file without and with overwrite, directory target, missing parent, abort leaves the directory empty.
- [ ] 3.5 `exec/copy.zig`: the sink and the CSV, JSON and Parquet row writers (D4, D5, D8), interval checks.
- [ ] 3.6 `session/session.zig`: run `COPY` in the transaction (D4), return `count`.
- [ ] 3.7 Add `copy` to `SessionEngine.supported` in `src/slt.zig`, remove the `onlyif copy` lines, and run `zig build test` until every test of group 1 passes.

## 4. Conformance and docs

- [ ] 4.1 `scripts/conformance.py`: suite `export` (D10) with its `tests/conformance/export/known-failures.txt`; `zig build conformance -- export` passes; `zig build conformance -- tpch --sf 0.01` and `-- sqlite --file select1` still pass.
- [ ] 4.2 `AGENTS.md`: capability list already has `data-export`; repository layout (`fs/` writes, `parquet/` writer, `exec/` copy sink), "Engine notes" (how `COPY` runs), pitfalls found, the `copy` label removed from the pending labels, the `export` suite under "Conformance suites". `ARCHITECTURE.md`: modules table and the statement flow, step 9 under "Where the planned parts attach". Module `//!` comments of `parquet.zig`, `fs.zig`, `exec.zig`.
- [ ] 4.3 `README.md`: `COPY ... TO` with an example.

## 5. Verification

- [ ] 5.1 `openspec validate copy-to --strict` passes.
- [ ] 5.2 `zig build check` passes.
