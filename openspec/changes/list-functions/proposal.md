## Why

Steps 11.1 and 11.2 made lists values that can be built, indexed and
unnested, but there is no way yet to work with a list as a whole:
concatenate, search, deduplicate, sort or sum it, or turn it into a string
and back. These are the everyday list operations of PostgreSQL arrays and
DuckDB lists. Step 11.3 of `ROADMAP.md` adds them.

## What Changes

- `||` of two lists concatenates them (NULL if either is NULL); `||` of a
  list and a non-list still fails with category `type`, now with a hint
  naming `list_append`.
- New scalar functions, with PostgreSQL's and DuckDB's aliases:
  `list_concat`, `list_append`, `list_prepend`, `list_contains`,
  `list_position`, `list_has_any`, `list_has_all`, `list_distinct`,
  `list_unique`, `list_sort`, `list_reverse_sort`, `list_reverse`,
  `flatten`, `array_to_string`, `string_to_array`, and the list
  aggregates `list_sum`, `list_avg`, `list_min`, `list_max`, `list_count`.
- Wrong argument counts of functions with a range of three or more now say
  "takes 1 to 3 arguments".

SQL surface: the functions above and `||` on lists. No statements,
settings or system tables.

## Capabilities

### New Capabilities

None.

### Modified Capabilities

- `query-execution`: new requirement "List functions"; "Literals adapt to
  their context" modified (`||` with lists).

## Non-goals

- Lambdas and the functions that take them (`list_transform`,
  `list_filter`, `list_reduce`), and list comprehensions.
- `list_aggregate(l, 'name')` with a function name, and list aggregates
  beyond the five above (`list_product`, `list_stddev_*`, ...).
- `list_slice` as a function (the `l[a:b]` syntax exists since step 11.1),
  `list_zip`, `list_resize`, `list_grade_up`, `array_remove`,
  `array_replace`, multidimensional PostgreSQL arrays.

## Impact

- `src/plan/`: `bound.Function` gains the list functions; binder signature
  checks (`listCall`), `||` and `concat` on lists, `list_aggregate` typed
  as its aggregate; `functions.scalar_names`.
- `src/exec/eval.zig`: `listFunction` (row by row) and `listAggregate`
  (through `aggregate.States`); `vector.setListValues`.
- Tests: `tests/slt/query-execution/list_functions.slt`, the `||` records
  of the literal tests, binder unit tests.
