## Why

Step 6.4 merges `GROUP BY` keys that are the same expression, also when
they come from different select-list items. So in

```sql
SELECT g AS a1, g AS a2, count(*) FROM t GROUP BY a1, ROLLUP (a2)
```

`a2` is never NULL, and every subtotal row repeats a detail row. PostgreSQL
18 and DuckDB 2.0.1 (tested) return `a2` as NULL in the set `(a1)`. The
owner decided on 2026-12-05 (`ROADMAP.md`, "Decided") that each select-list
item is a key of its own, before step 6.5 is proposed.

## What Changes

- A `GROUP BY` item that names a select-list item by position or alias is
  the key of that item. An expression item that equals a select-list
  expression is the key of the first such item (as in PostgreSQL 18). Any
  other expression is a key of its own. Items that resolve to the same
  select-list item or to the same expression stay one key, as today.
- A select-list item that is a key is NULL in a grouping set that leaves
  its key out, even when an equal key from another item is in the set.
- Elsewhere (other select-list items, `HAVING`, `ORDER BY` expressions,
  window arguments and keys), an expression equal to one or more keys has
  its value when any of those keys is in the row's set, and is NULL only
  when all of them are outside it (owner's decision of 2026-12-05).
  PostgreSQL 18 uses the key of the first equal select item there, and
  DuckDB 2.0.1 the key bound last (both tested). See design D2.
- `grouping(e)` returns 1 for an argument only when every key equal to it
  is outside the row's set. PostgreSQL 18 does the same (tested).
- A plain `GROUP BY` (without grouping sets) returns the same results as
  before.
- **BREAKING** (observable results): queries that group the same
  expression through different aliases or positions inside `ROLLUP`,
  `CUBE` or `GROUPING SETS` now return NULL for the item left out of a set.

SQL surface: no new syntax, functions or settings; this changes the results
of `GROUP BY GROUPING SETS`/`ROLLUP`/`CUBE` and `grouping()` in the case
above.

## Non-goals

- Allowing aliases as `grouping()` arguments (PostgreSQL 18 refuses them,
  DuckDB 2.0.1 accepts them, both tested; scratchdb keeps refusing them).
- `GROUP BY DISTINCT` and any other grouping syntax.
- Changing `GROUP BY ALL`. Its keys are the select-list items themselves,
  and it never has grouping sets.

## Capabilities

### New Capabilities

None.

### Modified Capabilities

- `query-execution`: the requirements "Grouping sets" (keys per
  select-list item, and the value of expressions equal to several keys)
  and "grouping()" (an argument equal to several keys).

## Impact

- `src/plan/binder.zig`: `groupBy`/`itemKeys` (key identity per
  select-list item), the grouped rewrite of projections (`grouped`).
- `src/exec/aggregate.zig`: `grouping()` bits over every key equal to an
  argument.
- Tests: `tests/slt/query-execution/grouping_sets.slt`,
  `grouping_function.slt`, the port of `groupingsets.sql:152` in
  `ported_grouping_sets.slt`, and binder unit tests.
- No new dependency.
