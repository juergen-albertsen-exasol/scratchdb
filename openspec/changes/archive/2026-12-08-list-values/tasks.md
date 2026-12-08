## 1. Tests first

- [x] 1.1 `tests/slt/sql-types/list_values.slt`: update "Refused list operations" and "List types combine only with list types"
- [x] 1.2 `tests/slt/sql-types/list_literals.slt`: every scenario of "List literals"
- [x] 1.3 `tests/slt/sql-types/list_casts.slt`: every scenario of "List type names and casts"
- [x] 1.4 `tests/slt/sql-types/list_element_access.slt`: every scenario of "List element access"
- [x] 1.5 `tests/slt/sql-types/list_comparison.slt`: every scenario of "List comparison and ordering"
- [x] 1.6 `tests/slt/query-execution/list_length_functions.slt` and `tests/slt/query-execution/array_agg.slt`: the scenarios of "List length functions" and "array_agg"
- [x] 1.7 `tests/slt/parquet-reader/read_parquet.slt`: "A list of paths", "Wrong lists"
- [x] 1.8 `tests/slt/table-storage/create_table.slt`: "List columns" (replacing the old syntax error); `tests/slt/persistence/types.slt`: a declared list column survives a restart
- [x] 1.9 `tests/slt/sql-types/type_names.slt`: drop `onlyif types` from the `make_array` record
- [x] 1.10 Parser tests: list literals, `ARRAY[`, `array` as a name, subscripts and slices (nesting, precedence against `::`), `T[]` type names; unit tests of `text.splitList`, `value.order`, `registry.commonType`

## 2. Types

- [x] 2.1 `registry.commonType` (interning) and list rules of `sql_type.commonType`; `castable` for lists (D2, D4)
- [x] 2.2 `text.splitList`: list text into element texts (D4)
- [x] 2.3 `value.order`: the total order of values, lists recursively (D7)

## 3. Parser

- [x] 3.1 `colon` token; `[...]` and `ARRAY[...]` literals; subscripts and slices (`ast.Expr.Kind.list`, `subscript`) (D1, D5)
- [x] 3.2 `ast.TypeName.list_depth`; `[]` after type names, also in `CREATE TABLE` (D3)

## 4. Binder

- [x] 4.1 List literals and `list_value`/`make_array` (`Function.list_value`), `NULL[]`, binder-wide common types through `registry.commonType` (D1, D2)
- [x] 4.2 List type names in casts and column types; untyped literals adapting to lists (D3, D4)
- [x] 4.3 Subscripts and slices (`list_extract`, `list_slice`), length functions (D5, D6)
- [x] 4.4 Lift `refuseList` from comparisons and keys; keep it for `||`, arithmetic, `COPY TO` Parquet (D7)
- [x] 4.5 `array_agg`/`list` aggregate; `min`/`max` of lists (D8)
- [x] 4.6 `read_parquet` with a list literal (D9)

## 5. Execution

- [x] 5.1 `eval`: `list_value`, `list_extract`, `list_slice`, length functions; list casts (list to list, text to list)
- [x] 5.2 List order and hash in the compare kernels, `orderValue`, `sort.orderAt`, `hash.hashValue`, `hash.equalAt` (D7)
- [x] 5.3 `aggregate.zig`: `array_agg` and list `min`/`max` on `Ordered`; window per-row path (D8)

## 6. Docs

- [x] 6.1 `AGENTS.md` engine notes, `ARCHITECTURE.md`, `README.md`, `ROADMAP.md`

## 7. Verification

- [x] 7.1 `zig build check` passes
- [x] 7.2 `openspec validate list-values --strict` passes
