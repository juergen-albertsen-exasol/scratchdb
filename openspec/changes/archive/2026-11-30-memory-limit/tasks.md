## 1. Tests from spec scenarios (expected to fail first)

- [x] 1.1 `tests/slt/sql-admin/global_settings.slt` — Global settings: session setting with SET GLOBAL, unknown global setting, global setting without GLOBAL (each with the follow-up `SHOW`)
- [x] 1.2 `tests/slt/memory-management/memory_sizes.slt` — Memory sizes: binary units, decimal units (bytes and `SHOW`), bytes as an integer, decimal number with a unit, SHOW output accepted by SET, invalid sizes (all eight values, limit unchanged)
- [x] 1.3 `tests/slt/memory-management/show_memory_limit.slt` — DataFusion's runtime limit is not shown (`SHOW datafusion.runtime.memory_limit` error); DataFusion's runtime limit is rejected (`SET datafusion.runtime.memory_limit` error). SHOW ALL contents are checked in 1.8, since SHOW ALL output cannot be filtered in SQL
- [x] 1.4 `tests/slt/memory-management/table_data.slt` — Table data counts against the limit: insert beyond the limit (count unchanged), create table as beyond the limit (no table), dropping a table releases its memory, empty table holds no memory
- [x] 1.5 `tests/slt/memory-management/lowering_the_limit.slt` — Lowering the limit: below table data (error, previous value kept), above table data
- [x] 1.6 `tests/slt/memory-management/memory_usage.slt` — Memory usage through SQL: columns and consistency, types, arguments rejected
- [x] 1.7 `tests/slt/query-execution/categorized_errors.slt` — add Scenario: Memory limit exceeded
- [x] 1.8 `crates/core/tests/memory.rs` (Rust) — limit applies to already-open sessions; global settings are per database; default limit and `'50%'` equal 80% / 50% of total memory computed in the test with `sysinfo` (same rule as D6); SHOW ALL contains `('memory_limit', '3.0 GiB')` and no `datafusion.runtime.memory_limit`
- [x] 1.9 `crates/core/tests/memory.rs` — Queries at the limit: grouped aggregation spills (`2500000`), sort spills (stream the 5000000 rows, check count, first and last), query that cannot spill fails with `resources`, recovery after a failed query (`used = used_by_tables`)

## 2. Error category

- [x] 2.1 `error.rs`: add `ErrorCategory::Resources` (`resources`); map `ResourcesExhausted`, also when wrapped, with unit tests for the wrapped forms (D9); 1.7 still fails only on the missing setting

## 3. Memory pool and sizes (`memory.rs`)

- [x] 3.1 Size parsing and formatting with unit tests: every unit, case, spaces, decimals, rounding down, `%` bounds, minimum 1 MiB, negative/unknown/empty, formatting boundaries (`1023.9 KiB` vs `1.0 MiB`) and SHOW→SET round trip (D4)
- [x] 3.2 Total memory via `sysinfo` (physical, cgroup limit, fallback) and the 80% default (D6); add `sysinfo` to `[workspace.dependencies]`
- [x] 3.3 `ScratchMemoryPool`: fair-spill policy with an atomic limit, table-byte counter, `set_limit` rejecting values below table bytes, error messages containing `memory limit` (D3, D5); unit tests: fair share between two spillable consumers, unspillable first, shrink/free on drop, `set_limit` above/below table bytes, concurrent `try_grow` never exceeds the limit
- [x] 3.4 `Database` owns the `RuntimeEnv` with the pool; `Session::open` uses `SessionContext::new_with_config_rt` (D3); existing tests still pass

## 4. SQL surface

- [x] 4.1 `settings.rs` (called from `session.rs`): intercept `SET GLOBAL`, `SET memory_limit`, `SET datafusion.runtime.memory_limit`, `SHOW memory_limit`, `SHOW datafusion.runtime.memory_limit`, `SHOW ALL` (D2); 1.1, 1.2, 1.3 pass
- [x] 4.2 `scratchdb_memory()` table function (D8); 1.6 passes

## 5. Table data accounting

- [x] 5.1 `TableInner` holds an unspillable reservation `table:<schema>.<name>`; `append` resizes it before publishing, for append and overwrite (D7); unit test in `table.rs`: failed reservation publishes nothing and keeps key sets unchanged
- [x] 5.2 `ddl::create_table` passes the database pool; 1.4 and 1.5 pass
- [x] 5.3 Spilling: confirm 1.9 passes with the default `DiskManager`; adjust only the scenario limits (in spec and test together) if DataFusion needs more headroom, and record why in `design.md`

## 6. Docs and verification

- [x] 6.1 Add `memory-management` to the capability names in `AGENTS.md` and the naming rule in `openspec/config.yaml`
- [x] 6.2 `AGENTS.md` "DataFusion integration notes": statement flow (SET GLOBAL / SHOW interception, shared `RuntimeEnv` per `Database`); pitfalls (`SET datafusion.runtime.memory_limit` replaces the pool; built-in pools have a fixed size)
- [x] 6.3 `AGENTS.md` and `README.md`: error category `resources`; `README.md`: setting and inspecting the memory limit, what counts against it (tracked memory, not RSS)
- [x] 6.4 `ROADMAP.md`: 2d in progress with link to this change; remove the 2d row from "Decided, not yet in a change"; add the step 7 open question "system tables vs `scratchdb_*()` table functions for introspection"
- [x] 6.5 Every scenario in the three delta specs maps to at least one test above
- [x] 6.6 `just check` passes and `openspec validate memory-limit --strict` passes
