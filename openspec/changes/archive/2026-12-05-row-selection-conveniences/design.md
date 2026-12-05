## Context

This is step 6.5 of `ROADMAP.md`. The current code paths it builds on:

- **Parsing.** `Parser.select` reads `DISTINCT`/`ALL`, the select items,
  `FROM`, `WHERE`, `GROUP BY`, `HAVING` and `WINDOW`. `QUALIFY` is
  reserved and listed in `later_clauses`, which gives "QUALIFY is not
  supported yet". `Parser.selectItem` turns `*` into `SelectItem.star`
  and `t.*` into `qualified_star`.
- **Binding.** `Binder.select` expands the stars (`addColumnRef`, and
  `outerStar` for a qualifier from an outer frame). It binds `HAVING` and
  `ORDER BY` against `alias_scope`, and `Binder.orderBy` resolves keys by
  position, output name or expression, appending the keys that are not
  output columns as hidden projections. Grouped levels are rewritten by
  `grouped`. `assembleWindow` rewrites the projections over `Window.inputs`
  plus one result column per call.
- **Execution.** `pipeline.runQuery` chains `[aggregate → HAVING] →
  project → [window → project] → [distinct] → [sort | top-N] →
  [offset/limit]`. `exec/distinct.zig` hashes the first `n` columns of
  each batch and passes the first row of each group downstream, columns
  after the first `n` included. The sort's `finish` pushes only the output
  columns and drops the hidden keys.

The owner made these decisions on 2026-12-05, after the comparisons in the
proposal (PostgreSQL 18.7 and DuckDB 2.0.1, run locally):

- `DISTINCT ON` accepts any `ORDER BY` (DuckDB's rule).
- `QUALIFY` without a window function is a `binding` error.
- An unqualified name in `EXCLUDE`/`REPLACE` affects every column of the
  star with that name.

The spelling of `QUALIFY`, `EXCLUDE` and `REPLACE` was decided on
2026-12-01. The following points follow DuckDB 2.0.1 (tested) without a
separate decision:

- `QUALIFY` comes after `WINDOW`.
- A single `EXCLUDE`/`REPLACE` item needs no parentheses.
- Duplicate names, a name in both lists, and an empty select list are
  errors.
- `DISTINCT ON` keys resolve like `ORDER BY` keys.

The following points deviate deliberately:

- `QUALIFY` must be `BOOLEAN`, as `WHERE` and `HAVING` must here.
- `exclude` and `replace` stay names (DuckDB fails on `SELECT 2 exclude`),
  in keeping with "no new reserved words" (AGENTS.md "Engine notes").

## Goals / Non-Goals

**Goals:** the SQL surface in the proposal, in every `SELECT` (also
correlated subqueries and `LATERAL` inputs), with errors that name the
clause.

**Non-Goals:**
- `COLUMNS(...)`, `* LIKE`, `* RENAME`, `* EXCEPT`, `PIVOT`.
- Making `DISTINCT ON` stream when `ORDER BY` starts with its keys.

## Decisions

### D1. AST and parser

- **`ast.Select`.** Gains `distinct_on: []const *const Expr` (empty
  without `ON`) and `qualify: ?*const Expr`. `DISTINCT ON` reads `(`, at
  least one expression, then `)`. `DISTINCT ON ()` is a `syntax` error at
  the `)`. `distinct` stays false when `ON` is given.
- **`QUALIFY`.** Read after the `WINDOW` clause. `"qualify"` leaves
  `later_clauses` (which becomes empty and is removed with its check).
  `QUALIFY` before `HAVING` or `WINDOW` then falls through to the generic
  "syntax error at or near" message, as any misplaced clause does.
  `QUALIFY` is already in the reserved list and in `clauseEndAt`.
- **Star modifiers.** `SelectItem.star` and `qualified_star` become
  structs carrying `exclude: []const ColumnName` and `replace: []const
  Replacement`. A `ColumnName` is an optional qualifier, a name and a
  span. A `Replacement` is an expression, the name it replaces, and a
  span. After `*` or `t.*`:
  - `exclude` is read only when followed by `(` or a name;
  - `replace` is read only when followed by `(` or the start of an
    expression;
  - each list has one item without parentheses, or a comma list in
    parentheses;
  - `REPLACE` items need `AS name`.

  Neither word is reserved. A star cannot take an alias, so after a star
  these words can only be modifiers, and everywhere else they stay names.
  `replace(` in an expression is still a function call. Duplicate and
  overlapping names are checked in the binder, which knows the matching
  rules (case, quoting).

### D2. Star expansion with EXCLUDE and REPLACE (binder)

`Binder.select` expands a star in three steps:

1. **Collect** the star's columns as today. For `*`: the scope's columns
   that are neither virtual nor `merged_away`. For `t.*`: the columns
   with that qualifier, or those of `outerStar`.
2. **Resolve each name.** Every `EXCLUDE`/`REPLACE` name is matched
   against that list by the "Name matching" rules. The exact spelling
   wins, otherwise the match is case-insensitive. A qualified name must
   match a column's qualifier too. The result is a set of matched
   positions, all positions with that name, which is what the 2026-12-05
   decision asks for.
   - No match: `binding`, "column \"nope\" in EXCLUDE is not a column of
     *" (or of `t.*`).
   - Two names of one list matching the same position: `binding`, "named
     twice".
   - The same position matched by both lists: `binding`, naming `x`,
     `EXCLUDE` and `REPLACE`.
3. **Emit** the projections in star order. An excluded position is
   skipped. A replaced position becomes the bound replacement expression,
   bound by the same path as an `.expr` select item (aggregates and
   window calls collected, untyped literals coerced unless
   `keep_untyped`), named by the column's name and not registered as an
   alias. It is bound once per matched position, so a replacement over
   two `g` columns yields two projections of the same expression.
   `sameExpr` makes them one aggregate or window call.

After all items, a select list with no visible columns fails (`binding`,
"SELECT list is empty after EXCLUDE"). It can only become empty through
`EXCLUDE`: a select list cannot be written empty.

**Alternative rejected:** expanding modifiers in the parser. The parser
does not know the star's columns.

### D3. DISTINCT ON keys (binder)

`bound.Query` gains `distinct_on: []const u32`: indexes into
`projections`, visible or hidden; empty for none. `Binder.select` binds the
keys after `ORDER BY`, with `alias_scope` and the same collect state as
`ORDER BY`. Each key is resolved by the rule `orderBy` uses for one key:
- an integer literal is a position;
- a bare name is an output column (`outputColumn`);
- anything else is an expression matched against existing projections by
  `sameExpr`, or appended as a hidden projection.

That per-key part of `orderBy` moves into a helper that takes the
clause's name for messages ("DISTINCT ON position 3 is not in the select
list, which has 2 columns"). `orderBy` runs with `distinct = false` under
`DISTINCT ON`, so its keys need not be in the select list. Duplicate keys
are kept: they change nothing. List-typed keys are refused with
`refuseList` ("DISTINCT ON over"), as `SELECT DISTINCT` refuses them.

Because the keys are projections, the grouped rewrite and
`assembleWindow`, which rewrite every projection hidden ones included,
cover them with no extra code.

### D4. Running DISTINCT ON (pipeline)

`distinct.Distinct` is generalized. Its keys become a list of column
indexes (`keys: []const u32` with their types), and it gains `width`, the
number of leading columns it passes downstream. `SELECT DISTINCT` uses
keys `0..columns` and width `projections.len`, which is today's behavior,
hidden keys included. `DISTINCT ON` uses its keys and width
`columns.len`, so its hidden projections never leave the level.

Placement in `runQuery`:

- **Without `ORDER BY`:** project → distinct-on → offset/limit, streaming
  like `SELECT DISTINCT`. Which row of a key survives depends on the
  source's order, which the spec leaves unspecified.
- **With `ORDER BY`:** project → sort → distinct-on → offset/limit. The
  sort keeps and emits every projection (its output width becomes
  `projections.len` instead of `columns.len`), so the distinct sees the
  hidden keys in sorted order. The first row per key that reaches it is
  the first in `ORDER BY` order, the one the spec asks for. Top-N is
  disabled (`keep = null`), since `LIMIT` counts rows after `DISTINCT
  ON`. A `stop` from the limit ends `sort.finish`'s loop as it does
  today.

Costs:
- **Memory:** one hash-table entry per distinct key tuple (the key
  values only, copied by `hash.GroupTable`), plus the sort's rows when
  `ORDER BY` is present.
- **Time:** O(n) hashing; the sort is O(n log n), as for any `ORDER BY`.

**Alternatives rejected:**
- Rewriting to `row_number() OVER (PARTITION BY keys ORDER BY ...) = 1`
  in a derived table (how some engines desugar it). It needs a window
  sort per partition plus the final sort, and hidden keys in a second
  level.
- Comparing each row with the previous one after the sort. That is only
  correct when `ORDER BY` starts with the keys, and the decision allows
  any order. It may come later as an optimization for that case.

### D5. QUALIFY (binder and pipeline)

**Binding.** `Binder.select` binds `QUALIFY` after `HAVING` and before
`ORDER BY`. It uses `alias_scope` (aliases as a fallback, as in `ORDER
BY`), with `agg` and `win` both collecting. The condition goes through
`booleanOperand` and must be `BOOLEAN` ("QUALIFY condition must be
BOOLEAN, not BIGINT", category `type`). The result is
`bound.Query.qualify`, an expression over the same row as the
projections.

After `ORDER BY` is bound, a level with `QUALIFY` and no collected window
call fails with `binding`: "QUALIFY needs a window function in the select
list, QUALIFY or ORDER BY". The check runs after `ORDER BY` because
DuckDB 2.0.1 also counts window calls there (tested).

`QUALIFY` is rewritten wherever the projections are:
- by `grouped` in a grouped level;
- by `assembleWindow`, whose `inputs` must include the columns the
  condition uses. `assembleWindow` takes the extra expressions as a
  parameter next to `projections`.

**Execution.** The stage after the window (`post` in `runQuery`) already
has a `filter` field, always null today; it becomes `q.qualify`. Rows
pass to the projections only where the condition is `true`, so
`DISTINCT`, `DISTINCT ON`, the sort and `LIMIT` see only kept rows. This
needs no new operator.

### D6. Walkers and decorrelation

Every walker over a level's `having` and projections also visits
`qualify`:
- `joins.markColumns` (through the window inputs, which already include
  its columns);
- `decorrelate`'s `mapExpr` (window-row mapping, as the projections),
  `usedParams`, `correlated` and `remap`;
- `bound.sameExpr`/subquery identity, where a query is compared.

Decorrelation prepends `p` domain columns to a level's output. For a
level with `distinct_on`, the domain columns `0..p-1` are prepended to
the keys and the old indexes shift by `p`, so `DISTINCT ON` applies per
outer row, as `SELECT DISTINCT` does through its widened output today.
Sort keys already get the domain columns first (`limit_groups`), and
those stay compatible: sorting by the domain first, then by the query's
`ORDER BY`, keeps the first row per (domain, keys) tuple.

## Risks / Trade-offs

- **The sort under `DISTINCT ON` holds every row,** even with `LIMIT`,
  where a plain `ORDER BY ... LIMIT` would keep a heap. That is
  acceptable for a first version; the streaming variant (Non-Goals) would
  remove it for the common key-first order.
- **Sort output width change.** Passing hidden keys through the sort
  under `DISTINCT ON` changes what `sort.finish` emits for that one case.
  The unit tests of `sort.zig` cover the default width and the new one.
- **`exclude`/`replace` as names after a star.** `SELECT * replace`
  cannot be written to mean anything else, since a star takes no alias,
  so no query changes meaning.

## Migration Plan

None needed. Queries that worked before keep their results. `QUALIFY`
changes from "not supported yet" to working, and the "not supported yet"
parser test is replaced by tests of the clause.

## Open Questions

None.

## Implementation notes

What implementation showed, beyond the decisions above:

- **The sort already had an output width** (`Sort.visible`). `DISTINCT
  ON` passes `projections.len` there; no new parameter was needed.
- **`REPLACE` names are unqualified** (`expr AS name`); the name of a
  `Replacement` is an `ast.ColumnName` without qualifier, so it matches
  every star column of that name.
- **`keyColumn`** is the per-key part of `orderBy`, shared with `DISTINCT
  ON`. `outputColumn` takes the clause name for its ambiguity messages.
- **`assembleWindow`** takes the `QUALIFY` condition as `extra`: its
  columns become window inputs and it is mapped onto the window's row
  like the projections.
- **Decorrelation of a `DISTINCT ON` level** keeps its sort (domain
  columns first) even without `LIMIT`, since the sort decides which row
  survives, and keeps its hidden projections without `ORDER BY`, since
  keys may be hidden. `limit_groups` is set only when there is a `LIMIT`
  or `OFFSET`.
- **Outer stars** (`o.*` of an enclosing query) now collect their
  columns first (`outerStarColumns`) and create outer references only
  for the columns `EXCLUDE` leaves, so excluded columns add no parameter.
- **Tests:** SQL logic tests have no column-name records, so the column
  names of the star scenarios are asserted in `src/session/session.zig`.
  NaN keys come from `testdata/nan.parquet` (a `'NaN'` string does not
  cast to `DOUBLE`). The ported PostgreSQL cases build `onek`, `tenk1`
  and `distinct_on_tbl` as CTEs over `testdata/many_rows.parquet`
  (`onek.string4` from `n % 3`, since its real values come from a data
  file), and `floor(random())` becomes `0 * f1` (no `random()` or
  `floor()` yet); results were checked against PostgreSQL 18.7 over the
  same rows and DuckDB 2.0.1.
