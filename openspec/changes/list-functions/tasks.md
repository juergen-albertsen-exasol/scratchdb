## 1. Tests first

- [ ] 1.1 `tests/slt/query-execution/list_functions.slt`: every scenario of "List functions"
- [ ] 1.2 `tests/slt/query-execution/literals_adapt.slt` (or the file of "Literals adapt to their context"): "Concatenation of lists"; old records that expected `||` on lists to fail updated
- [ ] 1.3 Binder unit test: `||` of lists binds as a strict `list_concat`, `list_sort` words fold into `option`

## 2. Binder

- [ ] 2.1 `bound.Function` list functions, names and aliases in `known` and `functions.scalar_names` (D1)
- [ ] 2.2 `listCall` signatures and types, `sortWord`, `listAggregate` typing (D1, D2, D4)
- [ ] 2.3 `||` and `concat` with lists; `refuseList` hint (D2)
- [ ] 2.4 Argument count message (D5)

## 3. Execution

- [ ] 3.1 `vector.setListValues`; `eval.listFunction` (D3)
- [ ] 3.2 `eval.listAggregate` through `aggregate.States` (D4)

## 4. Docs

- [ ] 4.1 `AGENTS.md` engine notes, `ARCHITECTURE.md`, `README.md`, `ROADMAP.md`

## 5. Verification

- [ ] 5.1 `zig build check` passes
- [ ] 5.2 `openspec validate list-functions --strict` passes
