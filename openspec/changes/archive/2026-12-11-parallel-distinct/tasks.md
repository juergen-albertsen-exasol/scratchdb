## 1. Tests first

- [x] 1.1 SQL logic tests `tests/slt/query-execution/parallel_distinct.slt`: "DISTINCT keeps its order", "Set operations keep their order", "INTERSECT ALL and EXCEPT ALL count repeats", "DISTINCT aggregates", "DISTINCT aggregates over a join" (at `threads` 1 and 4 where the scenario says so)
- [x] 1.2 SQL logic test in `tests/slt/memory-management/`: "DISTINCT, set operations and DISTINCT aggregates at the limit on several threads"
- [x] 1.3 Zig tests in `src/exec/parallel.zig`: at 4 and 12 threads the rows, order and batches of one thread for `DISTINCT`, `DISTINCT ON`, `DISTINCT ... LIMIT`, `UNION`, `INTERSECT`, `EXCEPT` (with and without `ALL`), and `DISTINCT` aggregates (grouped, keyless, grouping sets, `FILTER`, NULL arguments, through a join, beside non-`DISTINCT` calls); counters show per-thread `DISTINCT`, parallel set-operation builds and probes, and partitioned merges ran; forced small budgets (early absorption, frozen operators) give the rows of one thread; no leaks
- [x] 1.4 Zig tests in `src/exec/distinct.zig` (`Local` drops only repeats, clears, gives up) and `src/exec/setop.zig` (`absorb` and `probeRead` equal the serial operator, also frozen)

## 2. Implementation

- [x] 2.1 `src/exec/distinct.zig`: `Local` (D1)
- [x] 2.2 `src/exec/setop.zig`: `Local`, `absorb`, `probeRead` (D2, D3)
- [x] 2.3 `src/exec/aggregate.zig`: `mergeable` with `DISTINCT` calls, `collect_distinct`, `absorb` returning group maps, `feedDistinct`, the partitioned merge (`DistinctMerge`) (D4)
- [x] 2.4 `src/exec/parallel.zig`: per-thread `DISTINCT` in `stage` mode, the `setop` step, `tryRunOperand`, `buildSetOp` with the `count` top, the partitioned merge on several threads, `runChain` gating `DISTINCT` aggregates of multi-region chains (D1–D4)
- [x] 2.5 `src/exec/pipeline.zig`: `runSetOperation` hands operands and builds to `parallel.zig`

## 3. Docs

- [x] 3.1 `AGENTS.md` (engine notes: parallel `DISTINCT`, set operations, `DISTINCT` aggregates), `ARCHITECTURE.md` (parallel execution), `ROADMAP.md` (15.2.2 in progress, then done at archiving)

## 4. Verification

- [x] 4.1 `zig build check` passes
- [x] 4.2 `openspec validate parallel-distinct --strict` passes
