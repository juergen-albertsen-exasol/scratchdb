## 1. Tests first

- [ ] 1.1 SLT `tests/slt/memory-management/window_spills.slt`: every scenario of "Windows spill to temporary files"
- [ ] 1.2 Zig tests (`src/exec/pipeline.zig`): spilled windows equal windows in memory for ranks, `lag`/`lead` with `IGNORE NULLS`, value functions, aggregates over sliding, growing and whole frames, a `DISTINCT` aggregate, `QUALIFY`, two stages (also with a call without `PARTITION BY`), budgets of 1 byte and 64 KiB; a `LIMIT`; one partition does not freeze

## 2. Implementation

- [ ] 2.1 `window.zig`: held size with the estimate, the choice of spill columns, the freeze, spilled rows (D1, D3)
- [ ] 2.2 `window.zig`: `finish` over partitions through windows one level deeper, the second stage, the reordering sink, stops (D2–D4)
- [ ] 2.3 `pipeline.zig`: `spilling` for the window

## 3. Docs

- [ ] 3.1 `AGENTS.md` (engine notes, layout of `src/exec/`), `ARCHITECTURE.md` (memory section, planned parts), `README.md`, `ROADMAP.md` (13.5 done, 13.6 next) — `ROADMAP.md` when archiving

## 4. Verification

- [ ] 4.1 `zig build check` passes
- [ ] 4.2 `openspec validate window-spills --strict` passes
