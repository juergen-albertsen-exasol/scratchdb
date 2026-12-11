## 1. Tests first

- [x] 1.1 SQL logic tests `tests/slt/query-execution/parallel_execution.slt`: "Rows keep their order", "Groups in order of first appearance", "Aggregates over a whole table", "Parallel reads of Parquet files", "Through views and derived tables", "The error of the first failing row", "Floating-point sums", "Spilling aggregation on several threads"
- [x] 1.2 SQL logic tests `tests/slt/sql-admin/threads_setting.slt`: "Default", "Set for the session and globally" (sessions `a` and `b`), "Invalid values", "The threads row"; `settings.slt`: "SHOW ALL", "Sources and scopes" updated
- [x] 1.3 Config file test (session test "Threads from the config file"): "From the config file"
- [x] 1.4 Zig tests in `src/exec/parallel.zig`: a region over many morsels gives the serial batches in order; a `stop` ends it; the error of the earliest failing morsel wins also when a later morsel fails first; partial aggregation merges groups in first-appearance order; a forced small budget absorbs early and spills with correct results; no leaks (testing allocator)
- [x] 1.6 `tests/slt/parquet-reader/limit_stops_reading.slt` at 4 threads: "LIMIT stops before a broken row group" (modified)
- [x] 1.5 `zig build slt` runs the suite at 1 thread and at 4 threads with morsels of 2,048 rows (`--threads`, `--morsel-rows` of the runner)

## 2. Implementation

- [x] 2.1 `src/session/settings.zig`: the session setting `threads` (D2); `Defaults.threads` from the CPU count
- [x] 2.2 `src/parquet/brotli.zig`: `Dictionary.get` safe for threads (D8)
- [x] 2.3 `src/exec/scan.zig`: morsels of a Parquet source (pruning first) and `pushMorsel`; `push` as a loop over them (D3)
- [x] 2.4 `src/exec/stored.zig`: morsels of a version and `pushMorsel`; `push` as a loop over them (D3)
- [x] 2.5 `src/exec/parallel.zig`: chain check, region with workers, gate and errors (D1, D4, D5, D7)
- [x] 2.6 `src/exec/aggregate.zig`: first-appearance positions, `absorb`; partial aggregation in `parallel.zig` (D6)
- [x] 2.7 `src/exec/pipeline.zig`: `Env.threads`, `Env.morsel_rows`; `runQuery` runs a level's source through a region; recursive parts at one thread (D4)
- [x] 2.8 `src/session/session.zig`: `threads` into `pipeline.Env`; `Database.morsel_rows` for tests; `src/slt/` runner options `--threads` and `--morsel-rows`; `build.zig` runs `slt` twice (D3)

## 3. Docs

- [x] 3.1 `AGENTS.md` (engine notes: parallel regions; "Building and testing": the two SLT runs), `ARCHITECTURE.md` (parallel execution), `README.md` (the `threads` setting), `ROADMAP.md` (15.1 done, 15.2 next)

## 4. Verification

- [x] 4.1 `zig build check` passes
- [x] 4.2 `openspec validate parallel-scans --strict` passes
