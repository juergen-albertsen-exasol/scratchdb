## 1. Tests first

- [x] 1.1 `tests/slt/query-execution/table_functions.slt`: every scenario of "Table functions"
- [x] 1.2 `tests/slt/query-execution/unnest_select_list.slt`: every scenario of "unnest in the select list"
- [x] 1.3 `tests/slt/query-execution/lateral_derived_tables.slt`: "LATERAL as the first item of a subquery", `LATERAL unnest(l)`
- [x] 1.4 Pending records: drop `onlyif types`, use the `generate_series` column; add `types` to `SessionEngine.supported`
- [x] 1.5 Parser tests: `WITH ORDINALITY`, `LATERAL f(...)`, `with` and `ordinality` as names elsewhere; binder tests of the plan shapes

## 2. Parser

- [x] 2.1 `ast.TableRef` function `ordinality`; `WITH ORDINALITY`; `LATERAL name(` (D1)

## 3. Binder

- [x] 3.1 `bound.Generate`, `Source.generate`; `generateLevel`, series typing, implicit LATERAL; decorrelation (D1)
- [x] 3.2 `Function.unnest`, `Binder.srf`, `assembleUnnest`, `bound.Unnest`; decorrelation of a level with `unnest` (D3)
- [x] 3.3 First LATERAL item as a derived frame (D4)

## 4. Execution

- [x] 4.1 `exec/generate.zig`: table functions and `Expand`; pipeline stages (D1, D3)
- [x] 4.2 `join.Build.tails`: build order per key (D2)

## 5. Docs

- [x] 5.1 `AGENTS.md` (engine notes, labels), `ARCHITECTURE.md`, `README.md`, `ROADMAP.md`

## 6. Verification

- [x] 6.1 `zig build check` passes
- [x] 6.2 `openspec validate unnest-and-series --strict` passes
