## 1. Tests first

- [ ] 1.1 SLT `tests/slt/memory-management/memory_sizes.slt`: "Binary units", "Decimal units" (`953.6 MiB`), "Bytes as an integer", "Decimal number with a unit", "SHOW output is accepted by SET", "Invalid sizes", "Not a literal"
- [ ] 1.2 SLT `show_memory_limit.slt`: drop the DataFusion records; "Global only" (`tests/slt/sql-admin/global_settings.slt`, which has it); `session_time_zone.slt` stops using `memory_limit` as an unknown setting
- [ ] 1.3 SLT `table_data.slt`: "Empty table holds no memory", "Dropping a table releases its memory" (also `DROP SCHEMA ... CASCADE`, `CREATE OR REPLACE`), "Insert beyond the limit", "Create table as beyond the limit"
- [ ] 1.4 SLT `queries_at_the_limit.slt` (new): "Query that needs too much memory fails", "Recovery after a failed query"; `query-execution/categorized_errors.slt`: "Memory limit exceeded"
- [ ] 1.5 SLT `lowering_the_limit.slt`: "Limit below table data", "Limit above table data"
- [ ] 1.6 SLT `memory_usage.slt`: "Columns and consistency", "Types", "Arguments are rejected"
- [ ] 1.7 SLT `sql-admin/settings.slt`: "SHOW ALL" and "Sources and scopes" with the `memory_limit` row, "The memory limit's row"
- [ ] 1.8 Zig tests (`src/session/session.zig`): "Default limit", "Percentage", "Limit applies to all sessions", "SHOW ALL lists the limit", "Saved and from the config file", "Opening beyond the limit", and the insert under a sweep of limits (design D11)
- [ ] 1.9 Zig tests (`src/session/accounting.zig`): refusal at the limit for alloc and growth, frees and shrinks never refused, `exceeded`, suspension; (`system_memory.zig`): cgroup values parsed (`max`, a number, v1's unlimited)

## 2. Enforcement

- [ ] 2.1 `accounting.zig`: `limit`, `exceeded`, `suspendLimit`/`resumeLimit` (D2)
- [ ] 2.2 `session/system_memory.zig`: total memory with the cgroup limit (D5)
- [ ] 2.3 `Session.execute`: clear `exceeded`, the `memory limit exceeded` failure (D2)

## 3. The setting

- [ ] 3.1 `settings.zig`: `memory_limit` (global), percentages, the 1 MiB minimum, the default from the total memory (D5, D6)
- [ ] 3.2 `session.zig`: apply the limit after `loadConfig`, `openDirectory` (lifted while opening) and `changeGlobal` (lifted while setting; checked against `used_by_tables`) (D7, D8)

## 4. Table memory and `scratchdb_memory()`

- [ ] 4.1 `used_by_tables` over every catalog's current snapshot; `hash.GroupTable.bytesAllocated` (D4)
- [ ] 4.2 `binder.Env.memory` and `scratchdb_memory()` in `FROM` (D9)
- [ ] 4.3 `memory_limit` in `SessionEngine.supported` (`src/slt.zig`); `onlyif memory_limit` lines removed

## 5. Docs

- [ ] 5.1 `AGENTS.md` (engine notes, layout, label list), `ARCHITECTURE.md` (memory section), `README.md` (memory limit), `ROADMAP.md` (13.1 done, 13.2 next)

## 6. Verification

- [ ] 6.1 `zig build check` passes
- [ ] 6.2 `openspec validate memory-limit --strict` passes
