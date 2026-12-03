## 1. SQL logic tests (first, failing)

- [ ] 1.1 `tests/slt/query-execution/window_frames.slt`: every scenario of "Window frames"
- [ ] 1.2 `tests/slt/query-execution/frame_exclusion.slt`: every scenario of "Frame exclusion"
- [ ] 1.3 `tests/slt/query-execution/value_window_functions.slt`: every scenario of "Value window functions"
- [ ] 1.4 `tests/slt/query-execution/distribution_window_functions.slt`: every scenario of "Distribution window functions"
- [ ] 1.5 `tests/slt/query-execution/ignore_nulls.slt`: every scenario of "IGNORE NULLS"
- [ ] 1.6 `tests/slt/query-execution/named_windows.slt`: every scenario of "Named windows"
- [ ] 1.7 `aggregate_window_functions.slt`: the new scenarios "Moving aggregates", "DISTINCT over sliding frames" and "Sliding frames across batches"
- [ ] 1.8 `misplaced_window_functions.slt`: remove the scenario "Window syntax of a later step"; the others still pass
- [ ] 1.9 `tests/slt/extensions/aggregate_functions_from_extensions.slt`: the scenarios "Extension aggregates over sliding frames" and "Extension aggregates over sliding frames across batches" (the scenario "An aggregate without combine" is task 5.3)

## 2. Parsing (`src/sql/`)

- [ ] 2.1 `ast.Over` with `base`, `named_only` and `frame`; `ast.Frame` and `ast.Bound` (design D1); `OVER name` and a base name inside the parentheses; unit tests including spans
- [ ] 2.2 Frame clauses: `ROWS`/`RANGE`/`GROUPS`, short form and `BETWEEN ... AND ...` (offsets parsed above `AND`), `EXCLUDE ...`; the bound-order `syntax` errors; unit tests for each bound, each exclusion and each error
- [ ] 2.3 `IGNORE NULLS`/`RESPECT NULLS` after the last argument and after `)` (`call.nulls`), the "given twice" error, `lag(x) ignore` still an alias; unit tests
- [ ] 2.4 The `WINDOW` clause after `HAVING` (`Select.windows`); `window` out of `later_clauses`; remove the "not supported yet" errors and their test; unit tests
- [ ] 2.5 Parser fuzz seeds with frames, exclusions, both `IGNORE NULLS` places and `WINDOW`

## 3. Binding (`src/plan/`)

- [ ] 3.1 Bound plan additions of design D2: the six `WindowFunction`s, `bound.Frame` (with `range_type`), `WindowCall.frame` and `ignore_nulls`, the default frame; `sameExpr`/dedup and the walkers see frame offsets
- [ ] 3.2 Named windows (design D3): `Binder.windows` per `SELECT` (saved and cleared for subqueries), `resolveOver` with the PostgreSQL merge rules and errors, binding of every definition after the select list (grouped check included); unit tests
- [ ] 3.3 Frames: `frameOffset()` sharing `limitValue`'s checks, `RANGE` key/offset checks and `range_type`, `GROUPS` needs an order; unit tests over bound plans
- [ ] 3.4 The six functions (argument counts, integer `n`, result types) and `IGNORE NULLS` checks; `functions.window_names` gains them, `later_window_names` and its message go; unit tests
- [ ] 3.5 Check that decorrelation leaves frames intact (design D9): a unit test of a correlated level with a frame

## 4. Execution (`src/exec/`)

- [ ] 4.1 `aggregate.States.combine` for every built-in kind, with the overflow checks (design D6); unit tests per kind, including strings and decimals
- [ ] 4.2 `window.zig`: `group_of`, offset evaluation once per window with the NULL/negative/NaN errors (design D5), and the frame bounds of D4 for `ROWS`, `GROUPS` and `RANGE` (two pointers, saturation, NULL and NaN peers, `DESC`); exclusion pieces; unit tests of bounds over hand-made sorted inputs
- [ ] 4.3 Aggregate paths 1 and 2 (whole partition, growing frame) generalized from 4.5.1; `zig build slt -- window` still passes
- [ ] 4.4 Path 3, the segment tree (fanout 16, batched update/combine/finalize per output batch); a unit test that compares it with path 4 for every built-in aggregate over random frames and exclusions
- [ ] 4.5 Path 4, recompute for `DISTINCT` over sliding frames; unit tests
- [ ] 4.6 `first_value`, `last_value`, `nth_value` over pieces; `ntile`, `percent_rank`, `cume_dist`; `IGNORE NULLS` through `nn`/`nonnull` for the value functions and `lag`/`lead` (design D8); unit tests
- [ ] 4.7 Leak checks with `std.testing.allocator`: an out-of-memory loop over a query with a sliding `sum`, a `DISTINCT` sliding `count`, an extension aggregate over a sliding frame, `RANGE` with NULLs, `nth_value ... IGNORE NULLS` and `EXCLUDE TIES`; errors in offsets and in `combine` free everything
- [ ] 4.8 `zig build slt -- query-execution` passes 1.1–1.8

## 5. Extension ABI (`src/extension/`, `src/session/`, `tests/extensions/`)

- [ ] 5.1 `AggregateFns.combine` in `abi.zig` with its contract (design D7); the wrapper's required `.combine` and its C adapter
- [ ] 5.2 `exec/external.zig`: calling `combine` with the host allocator, errors as `execution` with the function's name
- [ ] 5.3 `session/extensions.zig`: rejecting a null `combine` (`binding`, name and `combine`); unit test for the scenario "An aggregate without combine" next to the alignment tests (a scalar function registered first does not remain)
- [ ] 5.4 `tests/extensions/hello.zig`: `combine` for `longest` and `null_count`; `zig build slt -- extensions` passes 1.9

## 6. Ported tests

- [ ] 6.1 `ported_window_functions.slt` grows by the cases of design D11 (PostgreSQL `window.sql`, DuckDB `test/sql/window`), each record with its source, generated by running scratchdb next to PostgreSQL 18.7 or DuckDB 2.0.1
- [ ] 6.2 `zig build slt` passes with no record failing

## 7. Docs

- [ ] 7.1 `AGENTS.md`: engine notes (frames and named windows in the parser and binder, frame bounds, the four aggregate paths and the segment tree, `combine` for extension aggregates), the step-4.5.2 mention in the extension notes
- [ ] 7.2 `ARCHITECTURE.md`: the window operator's frames and segment tree, `combine` in the extension ABI; step 4.5.2 under "Where the planned parts attach"
- [ ] 7.3 `README.md`: frames, the new functions, `IGNORE NULLS`, `WINDOW`, with the deviations (both `IGNORE NULLS` spellings, `DISTINCT` over frames, constant offsets, per-row `ntile`, decimal `RANGE` offsets)
- [ ] 7.4 `ROADMAP.md`: step 4.5.2 in progress when proposing; when archiving, step 4.5.2 done, step 5 next, the "Window functions, parts for step 4.5.2" row removed from "Decided", and a note under step 5 that `RANGE` frames extend to dates, timestamps and intervals
- [ ] 7.5 Record in `design.md` anything implementation changed

## 8. Verification

- [ ] 8.1 `zig build check` passes
- [ ] 8.2 `openspec validate zig-window-frames --strict` passes
