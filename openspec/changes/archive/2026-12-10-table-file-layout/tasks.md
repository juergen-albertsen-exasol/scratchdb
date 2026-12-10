## 1. Tests first

- [x] 1.1 Session tests in `src/session/session.zig` (they read the data files' Parquet footers and the Iceberg snapshot summaries): every scenario of "Table file encoding" but the one of other tools ("A column of few distinct values is dictionary encoded", "Rows read back from dictionary-encoded files", "A dictionary that grows beyond 1 MiB", "NULLs and a column without values")
- [x] 1.2 Session tests: every scenario of "Compaction of table files" ("The eighth small file merges the run", "Large files are kept", "Fewer than seven small files stay"); the existing tests of "Tables as Iceberg tables" still pass
- [x] 1.3 Conformance: "Other tools read the encoded files" through the `iceberg` suite's checkpoint case (its table filled with repeated values, so its chunks carry dictionaries)
- [x] 1.4 Zig tests: `parquet/lz4.zig` (round trips of empty, short, repetitive and random inputs; the end rules: last 5 bytes literals, no match within the last 12; a fuzz test of round trips), `parquet/writer.zig` (the hybrid encoder at bit widths 1 to 32; a dictionary chunk reads back; fallback after the first page; fallback beyond 1 MiB; all-NULL chunk; NaN and -0.0 as distinct dictionary entries by their bits; `COPY TO` options unchanged), `iceberg/table.zig` (a manifest whose entries are all deleted is not carried on)

## 2. Implementation

- [x] 2.1 `parquet/lz4.zig`: `maxEncodedLen`, `encode` (D1)
- [x] 2.2 `parquet/writer.zig`: `Options` (codec, dictionary), the hybrid encoder for any bit width, dictionary per chunk with both fallbacks, dictionary pages, `RLE_DICTIONARY` data pages, chunk metadata (D2, D7)
- [x] 2.3 `storage/tables.zig`: table files with `lz4_raw` and dictionaries; compaction of the newest small files (D5)
- [x] 2.4 `iceberg/table.zig`: manifests without live entries left out (D6)
- [x] 2.4.1 `parquet/levels.zig`: bit-packed groups unpacked eight at a time (found while measuring 2.5)
- [x] 2.5 Measure a scan over cached chunks before and after (release build) and record it in `design.md`

## 3. Docs

- [x] 3.1 `AGENTS.md` (engine notes: checkpoints, the writer), `ARCHITECTURE.md` (Parquet writer, checkpoints), `ROADMAP.md` (14.3 done, 14.4 next, compaction question resolved, write settings row) — `ROADMAP.md` when archiving

## 4. Verification

- [x] 4.1 `zig build check` passes; `zig build conformance -- iceberg` passes
- [x] 4.2 `openspec validate table-file-layout --strict` passes
