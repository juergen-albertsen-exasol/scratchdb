## 1. Tests first

- [x] 1.1 SQL logic tests `tests/slt/data-export/parallel_writes.slt`: "The same Parquet file at any number of threads" (rows and order; bytes in 1.3), "The same CSV and JSON files at any number of threads" (lines; bytes in 1.3), "The first failing row's error", "Writing under a memory limit"
- [x] 1.2 SQL logic tests `tests/slt/persistence/parallel_writes.slt`: "A load and a checkpoint on several threads", "A load on several threads under a memory limit"
- [x] 1.3 Zig session tests in `src/session/session.zig`: files of `COPY` (Parquet, CSV, JSON) have the same bytes at `threads` 1 and 4; "The same table files at any number of threads" (load files and data files of two data directories compared byte by byte); a checkpoint uses the global `threads`, not the session's
- [x] 1.4 Zig tests in `src/exec/writes.zig`: blocks emitted in order at 1, 2 and 4 threads, copied and stable rows, blocks cut across batches; the earliest failing block's failure; under a gauge that leaves little, one block in flight at a time
- [x] 1.5 Zig tests in `src/parquet/writer.zig`: row groups encoded by separate encoders and appended with `addGroup` give the same bytes as the writer's own encoder

## 2. Implementation

- [x] 2.1 `src/parquet/writer.zig`: `Encoder`, `Group`, `Writer.addGroup` (D2)
- [x] 2.2 `src/exec/writes.zig`: `Writing`, `Ahead` (D3, D5); `pipeline.Env.gauge`, set in `runStatement`
- [x] 2.3 `src/exec/copy.zig`: Parquet and text blocks (D1)
- [x] 2.4 `src/storage/tables.zig` and `src/storage/loads.zig`: `FileCtx`, `FileBlock`, data files and load files through `Ahead` (D1, D4); `Database.writing` passed to every checkpoint
- [x] 2.5 `tests/iceberg/tool.zig`: `appendParquet` takes the writer's encoder

## 3. Docs

- [x] 3.1 `AGENTS.md` (engine notes: writes on several threads; `writes.zig` in the `exec` layout line), `ARCHITECTURE.md` (parallel execution, Parquet writer), `ROADMAP.md` (15.4 in progress, then done at archiving)

## 4. Verification

- [x] 4.1 `zig build check` passes
- [x] 4.2 `openspec validate parallel-writes --strict` passes
- [x] 4.3 Measure `COPY` to Parquet and CSV at 1 and 12 threads (ReleaseFast) and fill in the table in `design.md`
