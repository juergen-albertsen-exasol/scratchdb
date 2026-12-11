## 1. Tests first

- [x] 1.1 SQL logic tests `tests/slt/query-execution/parallel_joins.slt`: "Joins keep their order", "Matches in the order of the right input", "Several joins with aggregation", "Outer joins and NULL keys", "Unmatched right rows come last", "An empty right input", "The error of the first failing row in a join" (each at `threads` 1 and 4 where the scenario says so)
- [x] 1.2 SQL logic test `tests/slt/memory-management/join_spills.slt`: "Joins spill on several threads"
- [x] 1.3 Zig tests in `src/exec/parallel.zig`: joins through regions give the serial batches in order (inner, left, right, full, nested-loop, `USING`, three joins, joins under partial aggregation, LIMIT); a parallel build's chains keep the right input's order; a forced small budget freezes on several threads and gives the rows of one thread (sorted), also for outer joins; the earliest failing morsel's error wins across a join; no leaks (testing allocator)
- [x] 1.4 Zig tests in `src/exec/hash.zig`: `findHashed`, `adopt` and `insertHashed` agree with `find`/`findOrInsert`

## 2. Implementation

- [x] 2.1 `src/exec/hash.zig`: `findHashed`, `adopt`, `insertHashed` (D3)
- [x] 2.2 `src/exec/spill.zig`: `SpillFile.readInto` with the caller's buffer and diagnostic (D6)
- [x] 2.3 `src/exec/join.zig`: `Build.parts` (one for serial builds), `Probe` split out of `Join`, atomic `matched`, `Slot`s for spills, `finish` and drain through a `Probe`, drain over all slots (D3, D4, D6)
- [x] 2.4 `src/exec/join.zig`: `Collector`, `prepareParts` and `insertPart` (sorted chunks, partitioned insert), freeze while collecting (D3, D6)
- [x] 2.5 `src/exec/parallel.zig`: steps and chains through joins, builds outermost first, segments, finish morsels, partition morsels, the `collect` top, `forEach`, `buildJoin` (D1, D2, D5, D7, D8)
- [x] 2.6 `src/exec/pipeline.zig`: `runJoin` builds through `parallel.buildJoin`

## 3. Docs

- [x] 3.1 `AGENTS.md` (engine notes: parallel joins), `ARCHITECTURE.md` (parallel execution), `ROADMAP.md` (15.2.1 in progress, then done at archiving)

## 4. Verification

- [x] 4.1 `zig build check` passes
- [x] 4.2 `openspec validate parallel-joins --strict` passes
