## 1. Fixtures

- [ ] 1.1 Write `scripts/fixtures.py` (PEP 723 header pinning `pyarrow==26.0.0`) generating every fixture in the `parquet-reader` delta spec: `people`, `empty`, `upper_ext.PARQUET`, `types`, `events`, `bad_utf8`, `people_uncompressed`, `many_rows`, `people_dictionary`, `people_brotli`, `corrupt`, `not_parquet`, and `sales/part-0`, `sales/part-1` (design D11)
- [ ] 1.2 Add the `zig build fixtures` step (runs `uv run --script scripts/fixtures.py testdata`), regenerate `testdata/`, check every file with DuckDB (`parquet_metadata`: encodings, codecs, types) and commit them
- [ ] 1.3 Rewrite `testdata/README.md`: generator, how to run it, and per fixture schema, rows, encoding and codec

## 2. SQL logic tests (first, failing)

- [ ] 2.1 `tests/slt/parquet-reader/query_by_path.slt`: scenarios of "Query a Parquet file by path" (file order, star, nullable filter, expressions, empty file, table named after the file, alias and column list, case-insensitive names, `upper_ext.PARQUET`); keep the reference `ORDER BY` record under `onlyif order_by`
- [ ] 2.2 `tests/slt/parquet-reader/type_mapping.slt`: scenarios of "Parquet type mapping" (every supported type, integer width, decimal precision and scale, unsupported column unused / used / through `*`, invalid UTF-8)
- [ ] 2.3 `tests/slt/parquet-reader/encodings_and_codecs.slt`: scenarios of "Parquet encodings and codecs" (uncompressed, several row groups and pages, NULL placement across pages, unsupported encoding, unsupported codec)
- [ ] 2.4 `tests/slt/parquet-reader/read_failures.slt`: missing file, not Parquet and corrupt file by path, other extension; the `read_parquet` records move to label `parquet_files`
- [ ] 2.5 `tests/slt/query-execution/`: the "Parquet file as table reference" scenario of the modified requirement
- [ ] 2.6 Relabel every inherited `read_parquet` record (`parquet-reader/read_parquet.slt`, `data-export/file_format.slt`, `sql-admin/introspection.slt`) from `parquet` to `parquet_files`; add `parquet_files` to `known_labels` in `src/slt/runner.zig`

## 3. Parquet module: decoders

- [ ] 3.1 Create `src/parquet.zig` (`//!` doc, exports) and `src/parquet/`; wire the module into `build.zig` (tests included) with the import order of design D1
- [ ] 3.2 `thrift.zig`: compact protocol reader (varints, zigzag, field headers, lists, binary, skip, depth limit 32); unit tests for each wire type and the limits, fuzz test
- [ ] 3.3 `snappy.zig`: raw-block decoder (design D9); unit tests per element kind (literal lengths, copy 1/2/4, overlapping copy), errors (truncated input, bad offset, length mismatch), fuzz test
- [ ] 3.4 `levels.zig`: `RLE`/bit-packed hybrid decoder for bit widths 0–32; unit tests for RLE runs, bit-packed runs, mixed runs, truncated input; fuzz test

## 4. Parquet module: metadata and pages

- [ ] 4.1 `metadata.zig`: decode `FileMetaData`, `SchemaElement`, `RowGroup`, `ColumnChunk`, `ColumnMetaData`, `PageHeader` (needed fields only) and the consistency checks of design D6; unit tests on the footers of the generated fixtures
- [ ] 4.2 Schema mapping (design D5): top-level columns to SQL types or an unsupported description; leaf-to-chunk mapping skipping nested leaves; unit tests for every mapped type, legacy converted types, unsupported types (`TIMESTAMP`, `FLOAT`, `INT(16)`, unsigned, `INT96`, unannotated `BYTE_ARRAY`, lists, groups), decimals over 38 digits
- [ ] 4.3 `file.zig`: `File.open` from bytes (magic, footer length, metadata) with the D10 messages; unit tests for short files, missing magic, footer out of range
- [ ] 4.4 Column reader: page iteration, codec check and Snappy, definition levels, `PLAIN` decoding of every supported physical type into caller buffers, UTF-8 validation, count agreement, the D7 unsupported-feature errors; unit tests over the fixtures, including `many_rows` page boundaries
- [ ] 4.5 Fuzz test: open and fully read mutated bytes of `people.parquet` and `types.parquet`; every input either decodes or fails with `error.Sql`

## 5. Engine integration

- [ ] 5.1 `Database.init(backing, io)`; pass `io` through `Session.execute` to the binder as `binder.Env`; update the CLI, the SLT runner and unit tests (`std.testing.io`)
- [ ] 5.2 Binder: Parquet paths (extension check, whole-file read into the statement arena, `File.open`, default alias, scope columns with unsupported markers, "table" in the column-list message), reference tracking, `binding` errors for unsupported columns on use and through `*`; bound source `.parquet` (design D4)
- [ ] 5.3 `exec/scan.zig`: the Parquet scan source (batches per row group, referenced columns decoded into vectors, constant NULL vectors for the rest, string views into page bytes, retired pages freed after each push; design D8); hook it into `pipeline.zig`; unit test that a scan over `many_rows.parquet` produces 5,000 rows in batches of at most `batch_size` without leaks (`std.testing.allocator`)
- [ ] 5.4 Add `parquet` to `SessionEngine.supported` in `src/slt.zig`; remove `onlyif parquet` from records that need nothing else; `zig build slt` passes, and the waiting counts list `parquet_files` for the `read_parquet` records

## 6. Docs

- [ ] 6.1 `AGENTS.md`: `src/parquet/` in "Repository layout" and the import order, `zig build fixtures` in "Building and testing" (with `uv` as its prerequisite), the label list (`parquet` Z2a, `parquet_files` Z2c), and pitfalls found while implementing in "Engine notes"
- [ ] 6.2 `README.md`: querying a Parquet file by path, what Z2a reads
- [ ] 6.3 `ROADMAP.md` (Z2a `in progress` and the Z4 description were updated with the proposal): mark Z2a done and remove the captured Z2a decisions from the "Decided" table when archiving

## 7. Verification

- [ ] 7.1 `zig build unit --fuzz=200K` runs without findings
- [ ] 7.2 `zig build check` passes
- [ ] 7.3 `openspec validate zig-parquet-one-file --strict` passes
