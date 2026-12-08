## Context

Lists (step 11.1) are `vector.List` vectors: per row an offset and size
into a child vector. `types.value.order` compares two non-NULL values of a
type, lists included; `eval.listCall` runs the step 11.1 functions row by
row through `Value`s. Aggregates run through `aggregate.States`, which
hash aggregation and the window share.

## Goals / Non-Goals

**Goals:** the list function library of PostgreSQL arrays and DuckDB lists
that needs no lambdas, with both systems' names as aliases, and `||` on
lists.

**Non-Goals:** lambdas, vectorized kernels per function (the functions run
row by row, as string functions do; lists are rarely long), list
aggregates beyond the five common ones.

## Decisions

### D1: One `bound.Function` per behaviour, aliases in the name table

Each behaviour is one `bound.Function`; aliases map to it in the binder's
`known` table and `functions.scalar_names`. Variants travel in
`call.option`: `list_concat` option 1 is the strict form of `||`;
`list_sort` bit 0 is descending, bit 1 NULLs first (resolved from the
constant words at bind time, `sortWord`; without a `nulls` word the
`ORDER BY` default is filled in); `list_reverse_sort` binds as
`list_sort` with bit 0 set; `list_aggregate` stores the tag of its
`AggregateFunction`. Every walker already keeps `option`.

Alternatives: a function per alias (more code, no gain); the sort words as
runtime arguments (DuckDB allows only constants too; constants make the
error a `binding` one and keep the per-row code simple).

### D2: Types

List arguments of `list_concat` and `||` unify like `VALUES` columns
(`unify`, then each argument coerced), so `[1] || [2.5]` is a
`DECIMAL` list. `list_append`, `list_prepend`, `list_contains` and
`list_position` take the common type of the element type and the value
(`commonType`); when it is wider than the element type the list is cast
to a list of it. A quoted literal adapts to the element type as in a
comparison. `list_has_any`/`list_has_all` unify their two lists.
`array_to_string` takes `VARCHAR` separators and writes each element's
value text (as `CAST(x AS VARCHAR)`), lists inside lists included.
`string_to_array` returns `VARCHAR[]`.

`||` in the binder: two list operands (or a list and a `NULL` constant)
become `list_concat` with option 1; a list next to anything else is a
`type` error whose hint names `list_append`/`list_prepend`. `concat` and
`concat_ws` keep refusing lists (`refuseList`), now with a hint naming
`list_concat`.

### D3: Behaviour row by row, with first occurrences kept

`listFunction` evaluates the arguments and builds each result row from
`Value`s with `vector.setListValues` (reserve the child, set each value,
then offset, size and validity). Equality is `types.value.order == .eq`,
with NULL equal only to NULL where the spec says so (`list_position`).
`list_distinct` and `list_unique` sort element positions (stable, NULLs
last), mark the first position of each run of equal values, and keep the
marked ones in their original order: O(n log n) per list and first
occurrences kept, which DuckDB does not promise but which is the
order a user expects. `list_sort` uses `std.mem.sort` (stable) with the
direction and NULL placement of D1; DuckDB 2.0.1 puts NULLs last even
for `'DESC'`, we follow our own `ORDER BY` (DESC puts NULLs first, as in
PostgreSQL), so `list_sort(l, 'DESC')` equals `ORDER BY x DESC` over
`unnest(l)`.

`string_to_array` with an empty separator steps through characters with
`types.utf8.next` (invalid bytes one per character).

### D4: List aggregates through the aggregate states

`listAggregate` flattens all elements of the batch into one vector with
each element's row as its group id, then runs one `aggregate.States`
over it: `grow(rows)`, `update`, `finalize`. So `list_sum` has exactly
`sum`'s result type, overflow check and NULL handling, `list_avg`
`avg`'s, and `list_min`/`list_max` of lists go through the kept rows with
an `ORDER BY` of the argument, as `min`/`max` of a list column do. A NULL
list gives NULL even for `list_count`. The binder types the call with
`aggregateSignature`'s rules (`sum` over small integers is `BIGINT`, over
decimals `DECIMAL(38,s)`); `list_sum`/`list_avg` of a non-number list is
a `type` error.

### D5: Argument count message

Functions with an argument range now say "takes 1 to 3 arguments" when
the range spans more than two counts; "takes 2 or 3 arguments" stays for
two.

## Risks / Trade-offs

- Row-by-row evaluation through `Value` is slower than typed kernels.
  Acceptable for a first version; a list of numbers can get kernels later
  without a spec change.
- `list_distinct` and `list_sort` allocate per row in the batch arena,
  which lives as long as the batch: memory grows with the batch's total
  element count, not more.
