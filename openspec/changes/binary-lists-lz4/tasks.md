## 1. Fixtures and tests from the spec scenarios

- [ ] 1.1 `scripts/fixtures.py`: `binary.parquet` (with `raw`), `lists.parquet`, `lists_long.parquet`, `lists_long_v2.parquet`, `lists_long_lz4.parquet`, `lists_unsupported.parquet`, `list_widen/{1,2}.parquet`, `list_clash/{1,2}.parquet`, `people_lz4.parquet`, the `bin` column of `pruning.parquet`; `lists_legacy.parquet` by footer rewrite (design D14); run `zig build fixtures`, cross-check every new file with DuckDB 2.0.1, describe them in `testdata/README.md`
- [ ] 1.2 Fetch from `apache/parquet-testing` (`data/`): `lz4_raw_compressed.parquet`, `lz4_raw_compressed_larger.parquet`, `hadoop_lz4_compressed.parquet` and the list files without struct elements (check names in the repository); record origin and commit in `testdata/README.md`; add them to `unit_fixtures` in `build.zig` (design D14)
- [ ] 1.3 `tests/slt/sql-types/type_names.slt`: "Binary strings and lists" (sql-types "SQL type names")
- [ ] 1.4 `tests/slt/sql-types/binary_strings.slt`: "Binary type names", "Unsigned byte order", "Grouping, joining and aggregating binary values", "Concatenation and length", "Binary values and text do not mix" (sql-types "Binary strings")
- [ ] 1.5 `tests/slt/sql-types/binary_string_text.slt`: "BYTEA as text", "Text to BYTEA", "Invalid hexadecimal text" (sql-types "Binary string text")
- [ ] 1.6 `tests/slt/sql-types/list_values.slt`: "Lists through filters and sorts", "Lists through joins and CTEs", "Lists through windows and subqueries", "NULL lists, counting and conditionals", "Refused list operations", "List types combine only with the same type" (sql-types "List values")
- [ ] 1.7 `tests/slt/sql-types/list_text.slt`: "Lists as text", "Empty and NULL lists as text" (sql-types "List text")
- [ ] 1.8 `tests/slt/query-execution/literals_and_types.slt`: "Binary literals", "X is still a name before a space"
- [ ] 1.9 `tests/slt/query-execution/` files of the modified requirements: "Literals adapt to binary strings", "Binary casts", "Length of binary strings", "Binary strings and lists as text"
- [ ] 1.10 `tests/slt/parquet-reader/type_mapping.slt`: "Binary columns", "Binary columns in conditions"
- [ ] 1.11 `tests/slt/parquet-reader/encodings.slt` (codec scenarios): "LZ4_RAW pages", "Lists over many pages and row groups" (all three files, the expected text built with `CASE n % 7`), "The Hadoop-framed LZ4 codec"
- [ ] 1.12 `tests/slt/parquet-reader/file_schemas.slt`: "List columns widen their elements", "A list and a scalar do not combine"
- [ ] 1.13 `tests/slt/parquet-reader/row_group_pruning.slt`: "Binary columns skip a row group"
- [ ] 1.14 `tests/slt/parquet-reader/list_columns.slt`: "Every element type", "Legacy list forms", "Lists of structs and maps stay unsupported", "Counting NULL lists" (parquet-reader "Parquet list columns")
- [ ] 1.15 Zig test in `src/session/session.zig`: "A partition directory that is not UTF-8" (creates the directories at run time, skipped where the file system refuses the name; design D13)
- [ ] 1.16 `src/cli/run.zig` tests: "Binary strings and lists in table output", "... in CSV output", "... in JSON output" (cli-shell "Binary strings and lists in output")
- [ ] 1.17 Port cases from PostgreSQL's `strings` regression test (the `bytea` parts) and DuckDB's `test/sql/types/blob/` into `tests/slt/sql-types/binary_ported.slt`, adapted to the decided deviations (non-hex text taken literally, `X'..'` as binary), each with its source in a comment
- [ ] 1.18 Run `zig build slt` and confirm the new records fail for the expected reasons before implementing

## 2. BYTEA

- [ ] 2.1 `SqlType.bytea` (name, `Family.binary`, `Physical.string`, `commonType`), registry names `BYTEA`, `BLOB`, `VARBINARY`, `BINARY` without parameters; unit tests (design D1, D4)
- [ ] 2.2 `Value.bytes`; `Vector.get`/`set`; every site that copies `.varchar` values beyond a push also copies `.bytes` (subquery runner, session sink, SLT collector, aggregate states) (design D1)
- [ ] 2.3 `text.writeBytea`, `text.parseBytea`; `value.writeText`/`toText`/`castable`/`convert` for `VARCHAR` ↔ `BYTEA`; unit tests including odd digit counts, upper-case digits, non-hex text, empty values (design D2)
- [ ] 2.4 Tokenizer `binary_string` token with digit checks, parser literal of kind `bytes`, binder constant; tokenizer, splitter and parser unit tests; extend the tokenizer fuzz seeds with `X'..'` inputs (design D3)
- [ ] 2.5 Binder: literal adaptation to `BYTEA`, `||` over `BYTEA` (`concat_bytes` kernel) and with typed `VARCHAR`, `length(BYTEA)`; family mixing errors name `BYTEA` (design D4)

## 3. List types and vectors

- [ ] 3.1 `types.ListTypes` interner owned by the `Database` (mutex, backing allocator, freed with the database); `SqlType.list` (name, `eql`, `family`, `physical`, `commonType`); unit tests (design D5)
- [ ] 3.2 `Data.list` (`ListView`: offsets, sizes, growing child), `Value.list` (`ListRef`), `Vector.init`/`get`/`set` for lists (nested and with long strings), the `u32` element limit as a `resources` error; unit tests over nested lists, NULL lists, empty lists, constants (design D6)
- [ ] 3.3 `eval.gather` shares the child; `caseExpr`/`coalesce` merge lists through `set(get)`; `window.copySlot` list arm; scalar subquery results and result sinks deep-copy lists (design D6)
- [ ] 3.4 `.list` arms returning `internal` errors in hash, compare, sort-key and pruning kernels (design D7)
- [ ] 3.5 Binder refusals with `type` errors naming the list type: comparisons, `IN`, `BETWEEN`, `nullif`, `ORDER BY`, `GROUP BY`, `DISTINCT`, `PARTITION BY`/window `ORDER BY`, `USING`/`NATURAL` columns, aggregates other than `count`, `||`; binder unit tests (design D7)
- [ ] 3.6 `value.writeText` list text (quoting rules); `cli/output.zig` recursive JSON values (design D8)

## 4. Parquet

- [ ] 4.1 `mapType`: unannotated `BYTE_ARRAY`/`FIXED_LEN_BYTE_ARRAY` → `BYTEA`, no UTF-8 check; `boundValue` for `BYTEA` from `min_value`/`max_value` only; unit tests (design D11)
- [ ] 4.2 `codec.zig` + `lz4.zig`: LZ4 block decoder with every bound checked, `lz4_raw` dispatch, Hadoop `LZ4` still unsupported; unit tests (literal-only blocks, overlapping matches, truncated and out-of-range inputs); fuzz test seeded with fixture pages (design D12)
- [ ] 4.3 `mapSchema`: list detection (standard and primitive legacy forms, nesting, `LIST<STRUCT>`/`LIST<MAP>` names), `ListShape` with levels, list types through the interner passed into `File.open`; metadata unit tests over hand-built schemas for every rule (design D9)
- [ ] 4.4 `ColumnReader`: repetition levels on v1 and v2 pages, `max_def` widths, `num_rows != num_values` for list columns, `readLists` (levels with lookahead across pages, Dremel assembly, bulk value decoding per page segment); unit tests over the fixtures with several batch sizes, rows spanning pages, and inconsistent levels as `io` errors; extend the page fuzz test with list columns (design D10)
- [ ] 4.5 Scan and binder: list columns in the scan (element widening through the reader's output type), file-schema combination of lists, `prune.zig` ignores list columns (design D5, D10)
- [ ] 4.6 `src/parquet/conformance.zig`: the parquet-testing LZ4_RAW and list files compared with values checked in DuckDB; `hadoop_lz4_compressed.parquet` fails with `error.Sql` (design D14)

## 5. Paths

- [ ] 5.1 `types.text.sanitizeUtf8` (maximal subparts) with unit tests; applied to partition keys and values after decoding and to `filename` (design D13)

## 6. Docs

- [ ] 6.1 `AGENTS.md`: "Engine notes" (list vectors as `ListView` and `ListRef` lifetimes, interned list types, `BYTEA` as a string layout, list reading in the Parquet reader), pitfalls found while implementing; `src/types/`, `src/parquet/` lines under "Repository layout" if their scope text changes
- [ ] 6.2 `ARCHITECTURE.md`: vector layouts (lists), the Parquet scan (repetition levels, `LZ4_RAW`), types (interned list types)
- [ ] 6.3 `README.md`: `BYTEA`, `X'..'`, list columns from Parquet, `LZ4_RAW`
- [ ] 6.4 `src/slt.zig` and `src/slt/runner.zig`: no label changes expected (the `types` label waits for `make_array`, `array_agg` and `generate_series`); confirm with `zig build slt` that no `onlyif types` record became runnable
- [ ] 6.5 Record in this change's `design.md` whatever implementation changed or revealed (spec corrections, pitfalls)

## 7. Verification

- [ ] 7.1 `zig build check` passes
- [ ] 7.2 `openspec validate binary-lists-lz4 --strict` passes
