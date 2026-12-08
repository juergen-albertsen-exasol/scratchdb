## 1. Tests first

- [x] 1.1 `tests/slt/query-execution/list_functions.slt`: every scenario of "List functions"
- [x] 1.2 `tests/slt/query-execution/literals_adapt.slt`: "Concatenation of lists"; old records that expected `||` on lists to fail updated
- [x] 1.3 Binder unit test: `||` of lists binds as a strict `list_concat`, `list_sort` words fold into `option`

## 2. Binder

- [x] 2.1 `bound.Function` list functions, names and aliases in `known` and `functions.scalar_names` (D1)
- [x] 2.2 `listCall` signatures and types, `sortWord`, `listAggregate` typing (D1, D2, D4)
- [x] 2.3 `||` and `concat` with lists; `refuseList` hint (D2)
- [x] 2.4 Argument count message (D5)

## 3. Execution

- [x] 3.1 `vector.setListValues`; `eval.listFunction` (D3)
- [x] 3.2 `eval.listAggregate` through `aggregate.States` (D4)

## 4. Docs

- [x] 4.1 `AGENTS.md` engine notes, `ARCHITECTURE.md`, `README.md`, `ROADMAP.md`

## 5. Verification

- [x] 5.1 `zig build check` passes
- [x] 5.2 `openspec validate list-functions --strict` passes
