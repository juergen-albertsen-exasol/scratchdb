## 1. Tests first

- [ ] 1.1 SQL logic tests `tests/slt/query-execution/parallel_sort_window.slt`: "Sorted rows", "Tied rows keep their order", "A sorted join", "The error of the first failing row in a sort", "Window functions over many partitions", "Peers in a window keep their order", "A window without PARTITION BY", "The error of the first failing window call" (at `threads` 1 and 4 where the scenario says so)
- [ ] 1.2 SQL logic tests in `tests/slt/memory-management/`: "Sort spills on several threads", "Windows spill on several threads"
- [ ] 1.3 Zig tests in `src/exec/workers.zig`: the parallel sort equals `pdq` under a total order (sizes below, at and above the threshold, all-equal keys, sorted, reversed, random), the fallback without a buffer; `forEach` runs every task once
- [ ] 1.4 Zig tests in `src/exec/sort.zig`: ties in input order (full sort, top-N with compaction, across spilled runs), `adopt` of several sorts (heaps and full) equals one sort over all rows, runs written through a host
- [ ] 1.5 Zig tests in `src/exec/window.zig`: ranges cut at partition starts and independent of the thread count, peers in arrival order, results at 1, 4 and 12 threads equal (every function, frames, several specifications, NULL partition keys, the first error)
- [ ] 1.6 Zig tests in `src/exec/parallel.zig`: at 4 and 12 threads the rows and order of one thread for full sorts, top-N with `OFFSET`, `DISTINCT ON` after a sort, sorts over joins and Parquet files, windows; forced small budgets make the threads' sorts spill into the level's file; counters show `sort` mode regions ran; no leaks

## 2. Implementation

- [ ] 2.1 `src/exec/workers.zig`: `Workers`, `forEach` (moved from `parallel.zig`), the parallel sort (D2)
- [ ] 2.2 `src/exec/sort.zig`: the position column and key (D1), `workers` at `finish` and `spillRun` (D4), `takeBudget`, `host` for runs written into the level's file, `adopt` (D3)
- [ ] 2.3 `src/exec/window.zig`: stable sort per specification with D2, ranges, views computing tasks, results per range, emission through the ranges, the first error (D5)
- [ ] 2.4 `src/exec/parallel.zig`: `Mode.sort`, `PositionSink`, per-thread sorts adopted after the region (D3, D6)
- [ ] 2.5 `src/exec/pipeline.zig`: `Top.sort`, `workers` for sorts and windows

## 3. Docs

- [ ] 3.1 `AGENTS.md` (engine notes: stable sorts, parallel sorts and windows; `workers.zig` in the `exec` layout line), `ARCHITECTURE.md` (parallel execution), `ROADMAP.md` (15.3 in progress, then done at archiving; the open question on `DISTINCT` aggregates moved to step 15.5)

## 4. Verification

- [ ] 4.1 `zig build check` passes
- [ ] 4.2 `openspec validate parallel-sort-and-window --strict` passes
