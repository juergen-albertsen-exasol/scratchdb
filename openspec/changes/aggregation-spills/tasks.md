## 1. Tests first

- [x] 1.1 SLT `tests/slt/memory-management/aggregation_spills.slt`: every scenario of "Aggregation, DISTINCT and set operations spill to temporary files"
- [x] 1.2 Zig tests (`src/exec/aggregate.zig`): spilled aggregation equals the one in memory over grouping sets, with and without a mask, `FILTER`, a `DISTINCT` aggregate, `grouping()`, ordered `string_agg` (merge mode), budgets of 1 byte and 64 KiB, no file names left; `Ordered` states combine
- [x] 1.3 Zig tests (`src/exec/distinct.zig`): first row per group kept when spilled; `stop` while draining
- [x] 1.4 Zig tests (`src/exec/setop.zig`): `INTERSECT`, `EXCEPT`, with and without `ALL`, spilled equals in memory
- [x] 1.5 Zig tests (`src/exec/spill.zig`): the counter; partitions written and read back, constants flattened

## 2. Shared pieces

- [x] 2.1 `spill.zig`: `Spilling` with `takeBudget`, `partitionOf`, `SpillFile`, `Partitions`, `flat`, `Counter` (D2, D3, D6)
- [x] 2.2 `pipeline.zig`: `Exec.spilling`, spilling set for aggregation, `DISTINCT` (not after a sort, not in recursive CTEs) and `SetOp`; their `finish` calls (D1)

## 3. Operators

- [x] 3.1 Aggregation: counter, frozen table, spilled rows per set, passes, recursion (D3)
- [x] 3.2 Merge mode and `Ordered.combine` (D3)
- [x] 3.3 `Distinct` (D4)
- [x] 3.4 `SetOp` (D5)

## 4. Docs

- [x] 4.1 `AGENTS.md` (engine notes, layout of `src/exec/`), `ARCHITECTURE.md` (memory section), `README.md`, `ROADMAP.md` (13.3 done, 13.4 next) — `ROADMAP.md` when archiving

## 5. Verification

- [x] 5.1 `zig build check` passes
- [x] 5.2 `openspec validate aggregation-spills --strict` passes
