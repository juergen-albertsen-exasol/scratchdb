## Why

Since step 5.4.1 lists come out of Parquet files, but SQL can only carry
them: no list can be written in a query, a table column cannot be declared
as a list, and comparing, sorting, grouping or indexing lists fails with
"not supported yet". Step 11.1 of `ROADMAP.md` makes lists ordinary values,
the base that `UNNEST` (11.2), the list functions (11.3) and the vector
type (11.6) build on.

## What Changes

- List literals `[1, 2, 3]` and `ARRAY[1, 2, 3]`, and the functions
  `list_value(...)` and `make_array(...)` that build the same; the element
  type is the common type of the elements (untyped strings adapt, as in
  `VALUES`); `[]` has the type `NULL[]`, which combines with every list
  type.
- Type names `T[]` (any depth) wherever a type name is accepted: `CAST`,
  `::`, `CREATE TABLE` columns.
- Casts between list types (element by element), from `VARCHAR` (list
  text, the form lists print in) to a list type, and from a quoted
  literal to a list type where a list is expected.
- Element access `l[i]` and slices `l[a:b]`, `l[a:]`, `l[:b]`: 1-based,
  negative positions count from the end, out of range is NULL (access) or
  clipped (slices).
- `len(l)`, `array_length(l [, 1])` and `cardinality(l)`.
- Lists compared with `=`, `<>`, `<`, `<=`, `>`, `>=`, `IN`, `BETWEEN`,
  `nullif`, `greatest`/`least`; used in `ORDER BY`, `GROUP BY`,
  `DISTINCT`, `DISTINCT ON`, set operations, join keys, `PARTITION BY`, a
  window's `ORDER BY`, outer references and `count(DISTINCT l)`. Lists
  order element by element; a shorter list that is a prefix comes first;
  NULL elements equal each other and sort after every value (PostgreSQL
  and DuckDB).
- `min(l)` and `max(l)`.
- The aggregate `array_agg(x [ORDER BY ...])` (also `list(x)`): every
  value of the group, NULLs included, in input order or the given order;
  NULL for no rows; also as a window function.
- `read_parquet(['a.parquet', 'b/*.parquet'])`: a list of paths and globs.

SQL surface: list literals, `ARRAY[...]`, subscripts and slices, `T[]`
type names; functions `list_value`, `make_array`, `len`, `array_length`,
`cardinality`; aggregates `array_agg`, `list`; `read_parquet` with a list.
No statements, settings or system tables.

## Capabilities

### New Capabilities

None.

### Modified Capabilities

- `sql-types`: "List values" modified (lists are no longer refused);
  new requirements "List literals", "List type names and casts", "List
  element access", "List comparison and ordering".
- `query-execution`: new requirements "List length functions" and
  "array_agg".
- `parquet-reader`: "read_parquet table function" takes a list of paths.
- `table-storage`: "Create a table" accepts list column types.

## Non-goals

- `||` on lists and every other list function (step 11.3), `UNNEST` and
  `generate_series` (step 11.2), structs, maps and fixed-size arrays
  (steps 11.4 to 11.6).
- Subscripts of strings (`'abc'[1]`) and assignment to elements
  (`UPDATE t SET l[1] = 0`).
- PostgreSQL's array text `{1,2}` and multi-dimensional arrays with
  bounds; `ARRAY(subquery)`.
- Writing list columns to Parquet with `COPY TO` (still a `type` error).

## Impact

- `src/sql/`: list literals, `ARRAY[`, subscripts and slices; `[]` after
  type names (`ast.TypeName.list_depth`).
- `src/types/`: common types of list types (`registry.commonType` with
  interning), list text parsing (`text.splitList`), a total order and
  equality of values (`value.order`).
- `src/plan/binder.zig`: list literals, subscripts, list functions,
  `array_agg`, list casts; `refuseList` kept only for `||`, arithmetic and
  `COPY TO` Parquet.
- `src/exec/`: list construction, element access, slices and casts in
  `eval.zig`; list comparison in the compare kernels, sort, hash and
  equality; `array_agg` and list `min`/`max` in `aggregate.zig` and the
  window.
- Tests: `tests/slt/sql-types/` (list literals, casts, access,
  comparison), `tests/slt/query-execution/array_agg.slt`, parser and
  unit tests.
