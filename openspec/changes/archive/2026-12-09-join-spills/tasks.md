## 1. Tests first

- [x] 1.1 SLT `tests/slt/memory-management/join_spills.slt`: every scenario of "Hash joins spill to temporary files"
- [x] 1.2 Zig tests (`src/exec/join.zig`): spilled join equals the one in memory for inner, left, right and full joins, with a residual, NULL and null-safe keys, merged columns, duplicate keys, budgets of 1 byte and 64 KiB; a `stop` while pairs run; one key does not freeze

## 2. Implementation

- [x] 2.1 `join.zig`: build size, freeze (rows held written out), spilled build and probe rows, `finish` over partition pairs, the one-key check (D2–D5)
- [x] 2.2 `pipeline.zig`: `spilling` for joins with keys, not LATERAL, without `keep_build` (D1)

## 3. Docs

- [x] 3.1 `AGENTS.md` (engine notes, layout of `src/exec/`), `ARCHITECTURE.md` (memory section), `README.md`, `ROADMAP.md` (13.4 done, 13.5 next; the cap as 13.6) — `ROADMAP.md` when archiving

## 4. Verification

- [x] 4.1 `zig build check` passes
- [x] 4.2 `openspec validate join-spills --strict` passes
