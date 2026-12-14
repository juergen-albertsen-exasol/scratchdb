## 1. Tests

- [x] 1.1 SQL logic tests in `tests/slt/memory-management/aggregation_spills.slt` for the scenarios "DISTINCT aggregates with many values in few groups", "DISTINCT aggregates without GROUP BY", "DISTINCT aggregates with FILTER and NULLs", the new query of "Spilling turned off", and "Grouped DISTINCT aggregates of held groups on several threads"
- [x] 1.2 Zig test in `src/exec/aggregate.zig`: a spilled aggregation with `DISTINCT` calls (with `FILTER`, NULL arguments, a set without keys) over many values per group equals the one in memory at several budgets, pairs were written (`pair_chunks` > 0), and a tiny budget splits a pair partition deeper (design D2)

## 2. Implementation

- [x] 2.1 `SetState.pairs`, `spillPairs` in `addRows` for `DISTINCT` calls in mode `frozen` (design D1); a `receivesNulls` helper shared with `State.update`
- [x] 2.2 `feedDistinct` into a frozen level spills pairs
- [x] 2.3 `drainPairs` before `emit` in `finish` and `drain`, with deeper partitions (design D2); frees the `seen` tables first

## 3. Docs and verification

- [x] 3.1 AGENTS.md engine note 23 (aggregation spills): pairs of held groups; ROADMAP.md: step 15.5, open question resolved
- [x] 3.2 `zig build check` passes and `openspec validate distinct-aggregate-spills --strict` passes
