## Context

Step 5.4.1 (`binary-lists-lz4`) gave the engine list types (`SqlType.list`,
interned element types in `types.ListTypes`), Arrow `ListView` vectors
(`vector.List`: offsets and sizes into a growing `Child` vector) and
`Value.list` (`ListRef`: a window onto a child vector), and carried lists
through every operator. Its design D7 refused everything else with
`Binder.refuseList`. This change turns lists into ordinary values.

Decisions taken 2026-12-08 with the recommended options (the owner asked
to apply step 11 "using your recommendations without asking").
PostgreSQL from documentation; DuckDB 2.0.1 tested locally.

## Goals / Non-Goals

**Goals:** list literals, `T[]` type names, list casts, element access and
slices, length functions, comparison and ordering everywhere a value can
be compared, `min`/`max`, `array_agg`, `read_parquet` over a list of paths.

**Non-Goals:** see the proposal.

## Decisions

### D1. Literals: `[...]` and `ARRAY[...]`

`[1, 2]` is DuckDB's (and ClickHouse's) form, `ARRAY[1, 2]` the standard's
and PostgreSQL's; DuckDB accepts both (tested), so both are accepted.
`list_value(...)` and `make_array(...)` (DuckDB's names; `make_array` is
what the reference specs use) build the same. The parser reads `[` in an
expression's prefix position as a list literal, and `ARRAY` only right
before `[` (so `array` stays a name). All four bind to the function
`list_value` (a `bound.Function`), so every plan walker treats a literal
as a call.

The element type is the elements' common type, found as `VALUES` columns
are (`Binder.unify`: untyped strings adapt to the typed elements, a list
of only strings is `VARCHAR[]`); elements of different families are a
`type` error naming both types (`[1, DATE '2024-01-01']`). DuckDB makes
`[1, 'a']` an `INTEGER[]` and fails at run time; we do the same through
`unify`'s adaptation, which fails at bind time for a literal that does not
convert (`'a'` is not a `BIGINT`: `type`).

`[]` has the type `NULL[]` (DuckDB: `"NULL"[]`, tested); a list of only
NULLs `[NULL]` likewise. `NULL[]` combines with every list type, so
`coalesce(l, [])` and `CASE ... ELSE [] END` work.

### D2. Common types of list types

`sql_type.commonType` stays free of allocation: two list types combine
when one element type is the elements' common type (`INTEGER[]` and
`BIGINT[]` give `BIGINT[]`, `NULL[]` and `T[]` give `T[]`, recursively).
When the common element type is neither side's (`DECIMAL(5,2)[]` with
`DECIMAL(7,1)[]`), `registry.commonType(lists, arena, a, b)` interns the
new list type; the binder calls that one everywhere it combined types
(`unify`, `compare`, recursive CTE values, subquery comparison). A list
and a non-list never combine.

### D3. Type names

`ast.TypeName.list_depth` counts the `[]` after a type name (`INTEGER[][]`
is 2); `Binder.typeOf` and the cast path wrap the element type that many
times through the interner. `T ARRAY` (SQL standard spelling) is not
accepted; DuckDB 2.0.1 does not accept it either (tested). In `CREATE
TABLE`, the step 8.1 "list columns cannot be declared yet" error goes.

### D4. Casts

`castable(from, to)` for lists: a list to a list when the element types
are castable (recursively); `VARCHAR` to a list; a list to `VARCHAR`
(unchanged). Nothing else (`INTEGER[]` to `INTEGER` stays a `type`
error).

- **List to list** (`eval.castList`): per row, each element is converted
  with the element cast (recursively for nested lists) into a new child
  vector; a failing element fails the statement with the element cast's
  message (`type`, as every failed cast).
- **Text to list** (`types.text.splitList`): the inverse of "List text":
  `[`, elements separated by `,`, `]`, blanks around elements ignored; an
  element is `NULL` (any case, unquoted), a quoted SQL string (`'it''s'`),
  a nested `[...]`, or unquoted text up to the next `,` or `]` (trimmed).
  Each element's text is then cast from `VARCHAR` to the element type
  (`'[1, 2]'::INTEGER[]`). Malformed text (`'[1, 2'`) fails with
  `type` ("is not a valid INTEGER[]"). DuckDB accepts the same forms
  (tested) but reads `'it''s'` inside list text as `its`; PostgreSQL's
  array text is `{1,2}` (from documentation), not accepted. Failures are
  `type` errors, as for every cast of this engine.
- **A quoted literal next to a list** (`l = '[1, 2]'`, `INSERT` into a
  list column, `CAST('[1]' AS INTEGER[])`) adapts as for other types and
  is checked at bind time (`value.checkListText`: split and every element
  converted), so malformed text is a `type` error as for other literals.
  It cannot be folded into a constant (the binder cannot build vectors:
  `types` and `plan` do not import `exec`), so it stays a `cast` of the
  `VARCHAR` constant, converted per batch.
- **Assignment** (`INSERT`, `UPDATE`): a list assigns to a list column
  when its elements assign to the element type (`assignable`,
  recursively), and to a `VARCHAR` column; `VARCHAR` data does not assign
  to a list column without `CAST`, as it does not to `INTEGER`.

### D5. Element access and slices

`l[i]` (any integer expression, cast to `BIGINT`) is the `i`-th element,
1-based; `-1` is the last element, `-n` the first; `0`, positions beyond
either end and a NULL position give NULL; a NULL list gives NULL. The
result type is the element type. PostgreSQL is 1-based and gives NULL out
of range (from documentation), but reads negative positions as array
bounds (NULL for default bounds); DuckDB counts them from the end
(tested), which reads more naturally, so we follow DuckDB.

`l[a:b]` is the list of elements `a` to `b`, both included, 1-based,
negative bounds from the end; a missing bound is the list's start or end
(`l[2:]`, `l[:-2]`); bounds are clipped to the list; `a > b` gives `[]`;
a NULL bound gives NULL (DuckDB tested; PostgreSQL also 1-based inclusive
without negative bounds). A subscript applies to any expression ending in
a primary (`l[1][2]`, `(x)[1]`, `f(x)[2]`) and binds tighter than `::`.
A subscript of a non-list is a `type` error.

The parser reads `[` after an operand as a subscript; the tokenizer gains
a `colon` token (`:` alone; `::` stays `double_colon`). `ast.Expr.Kind`
gets `subscript: { operand, index, end, slice }`, bound to the functions
`list_extract` and `list_slice`.

### D6. Length functions

`len(l)`, `cardinality(l)` and `array_length(l)` give the number of
elements as `BIGINT` (NULL for a NULL list), counting NULL elements;
`array_length(l, 1)` is the same (PostgreSQL's dimension argument; another
dimension than 1 gives NULL, as PostgreSQL does for a missing dimension).
DuckDB has all three (tested); PostgreSQL has `array_length(a, dim)` and
`cardinality`, where `array_length('{}', 1)` is NULL, while we give 0, as
DuckDB does and as `len` does. `length(s)` stays a string function.

### D7. Comparison and ordering: one total order

Lists compare element by element in their common type; the first unequal
pair decides; if one list is a prefix of the other, the shorter comes
first. NULL elements equal each other and sort after every non-NULL value,
so `[1, NULL] = [1, NULL]` is true and `[1, 2] < [1, NULL]`; only a NULL
list makes a comparison NULL. PostgreSQL (from documentation) and DuckDB
(tested) agree on all of this. Element doubles order as top-level doubles
(NaN above everything, `-0.0 = 0.0`).

The order is one function on values, `types.value.order(t, x, y)`
(recursive through `ListRef`s), used by every kernel at its `.list` arm:
the compare kernel and `orderValue` (`eval.zig`), `sort.orderAt`,
`hash.equalAt`, and `hash.hashValue` (which hashes a list's elements
recursively, NULL elements as the NULL hash, so equal lists hash alike).
That lifts `refuseList` from comparisons, `IN`, `BETWEEN`, `nullif`,
`ORDER BY`, `GROUP BY`, `DISTINCT`, `DISTINCT ON`, set operations, join
keys, window keys and outer references (parameters are domain keys).
`refuseList` stays for `||`, `concat` and `concat_ws` (step 11.3) and
`COPY TO` Parquet; `string_agg` over a list casts it to its list text.

Per-row value comparison is slower than the typed loops; lists are not the
hot path of the kernels, and typed list loops can follow when a benchmark
asks for them.

### D8. `min`, `max` and `array_agg`

- `min(l)`/`max(l)` use the `Ordered` state (every row kept, sorted by the
  argument at the first `finalize`, the first non-NULL taken), so no
  per-group copy of the best list is needed. The window computes them on
  the per-row path for sliding frames, as `string_agg` with an order.
- `array_agg(x [ORDER BY ...])` and its DuckDB alias `list(x)`: the result
  type is `T[]` for `x` of type `T`; every row of the group, NULLs
  included (PostgreSQL and DuckDB, tested), in arrival order or by the
  `ORDER BY` keys (`Ordered`); NULL for a group without rows (both).
  `DISTINCT` keeps each value once (with `ORDER BY`, only over the
  argument itself, as for `string_agg`). `FILTER` applies. As a window
  function it runs on the per-row path for frames that do not only grow.
  `required = 0`: no argument drops a row.

### D9. `read_parquet` with a list

`read_parquet([...])` takes a list literal of string literals (paths or
globs); the files of all of them are read as one table, each element's
files in its own order, elements in the order written; a file matched
twice is read twice (DuckDB tested). An empty list, NULL elements or
non-string elements fail with `binding` naming `read_parquet`. The binder
reads the literal from the AST, so only literals are accepted.

## Risks / Trade-offs

- [Value-level comparison of lists is slower than typed loops] → lists
  are rare as keys; measured later if needed.
- [Text-to-list casts of literals are converted per batch] → they are
  checked at bind time, so errors still come before execution; the binder
  cannot build vectors.
- [`min`/`max` of lists keep every row] → memory O(rows) per aggregate;
  acceptable for a rare aggregate, revisited with spilling (step 13).

## Found during implementation

- The parser renders subscripts as calls, so a subscript of a non-list
  names the function: "function list_extract needs a list argument, not
  BIGINT".
- `greatest`/`least` skip NULL arguments, lists included:
  `greatest(NULL::INTEGER[], [1, 2])` is `[1, 2]`.
- Window aggregates over sliding frames: `array_agg` and list `min`/`max`
  take the per-row path in `window.zig` (`ordered`), as `string_agg`
  does; the segment tree would combine rows out of order.
- Main-spec requirements of `query-execution` that described list
  refusals ("Literals and their types", "Casts", "Set operation columns
  and types", "DISTINCT ON") are modified in this change's delta.
