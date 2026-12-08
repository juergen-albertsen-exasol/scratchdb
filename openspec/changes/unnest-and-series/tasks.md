## 1. Tests first

- [ ] 1.1 `tests/slt/query-execution/table_functions.slt`: every scenario of "Table functions"
- [ ] 1.2 `tests/slt/query-execution/unnest_select_list.slt`: every scenario of "unnest in the select list"
- [ ] 1.3 `tests/slt/query-execution/lateral.slt` (or the existing LATERAL file): "LATERAL as the first item of a subquery", `LATERAL unnest(l)`
- [ ] 1.4 Pending records: drop `onlyif types`, use the `generate_series` column; add `types` to `SessionEngine.supported`
- [ ] 1.5 Parser tests: `WITH ORDINALITY`, `LATERAL f(...)`, `with` and `ordinality` as names elsewhere; binder tests of the plan shapes

## 2. Parser

- [ ] 2.1 `ast.TableRef` function `ordinality`; `WITH ORDINALITY`; `LATERAL name(` (D1)

## 3. Binder

- [ ] 3.1 `bound.Generate`, `Source.generate`; `generateLevel`, series typing, implicit LATERAL; decorrelation (D1)
- [ ] 3.2 `Function.unnest`, `Binder.srf`, `assembleUnnest`, `bound.Unnest`; decorrelation of a level with `unnest` (D3)
- [ ] 3.3 First LATERAL item as a derived frame (D4)

## 4. Execution

- [ ] 4.1 `exec/generate.zig`: table functions and `Expand`; pipeline stages (D1, D3)
- [ ] 4.2 `join.Build.tails`: build order per key (D2)

## 5. Docs

- [ ] 5.1 `AGENTS.md` (engine notes, labels), `ARCHITECTURE.md`, `README.md`, `ROADMAP.md`

## 6. Verification

- [ ] 6.1 `zig build check` passes
- [ ] 6.2 `openspec validate unnest-and-series --strict` passes
