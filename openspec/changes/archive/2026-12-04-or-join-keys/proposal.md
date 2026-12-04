## Why

A join whose only condition between the tables sits inside every branch of an
`OR` has no join key today, so it runs as a nested loop over every pair of
rows. TPC-H query 19 is the standard example:

```sql
WHERE (p_partkey = l_partkey AND p_brand = 'Brand#12' AND l_quantity <= 11 ...)
   OR (p_partkey = l_partkey AND p_brand = 'Brand#23' AND l_quantity >= 10 ...)
   OR (p_partkey = l_partkey AND p_brand = 'Brand#34' AND l_quantity >= 20 ...)
```

At SF1 that is 200,000 × 6,000,000 pairs. The `OR` also stops conditions on
one table from reaching that table, so nothing is filtered or pruned before
the join. Step 6.2 (`ROADMAP.md`) fixes this before TPC-H runs in step 7.

## What Changes

- **Common conditions:** a condition that appears in every branch of an `OR`
  (a conjunct of each branch, compared after binding) is taken out of the
  `OR`: `(a AND b) OR (a AND c)` is treated as `a AND (b OR c)`, and `a OR
  (a AND c)` as `a`. A taken-out condition then counts like any other `WHERE`
  or `ON` conjunct. An equality across the two sides becomes a hash-join key,
  and a condition on one side is pushed into that side, under the same rules
  as today ("Join pushdown").
- **Derived filters for each side:** when every branch of an `OR` that stays
  in a join's condition has at least one conjunct over only one input's
  columns, the `OR` of those conjuncts is a filter for that input. It is
  derived and pushed into the input wherever a conjunct over that input could
  be pushed. The `OR` itself stays in the condition. A derived filter
  skips Parquet row groups and files like any other pushed filter. For Q19
  that is `p_brand = 'Brand#12' AND ... OR p_brand = 'Brand#23' AND ... OR
  ...` on `part` and the matching `OR` on `lineitem`.
- This is what PostgreSQL (common factors in `canonicalize_qual`, per-table
  `OR` filters in `extract_restriction_or_clauses`) and DuckDB do. DuckDB
  also turns the derived filters into ranges (`brand >= 1 AND brand <= 2`);
  this change does not.
- Results are unchanged. The rewrites are exact under three-valued logic, so
  NULLs behave as before. An error raised by an expression inside a derived
  filter can now also come from input rows that the join would have
  discarded, as with every pushed conjunct today.

SQL surface: none. No statement, function, setting or system table changes.
The change is observable as speed, and as Parquet row groups and files that
are no longer read (tested with `testdata/pruning.parquet`, whose second row
group cannot be read).

## Non-goals

- Turning derived `OR` filters into ranges or `IN` lists (`x = 1 OR x = 2` →
  `x IN (1, 2)` or `x BETWEEN 1 AND 2`).
- General conversion to conjunctive normal form, and rewriting `OR` into
  `UNION` (as SQL Server and Oracle can do).
- `OR`s that are not conjuncts of a `WHERE` or `ON` condition over a join
  (for example inside `CASE`, or a `WHERE` without a join: one table already
  gets the whole `OR` as its filter).
- `EXPLAIN` (no plan output exists yet). Unit tests on the bound plan check
  the join keys.
- Inferring conditions through equalities (from `a.x = b.x AND a.x = 1`,
  deriving `b.x = 1`).

## Capabilities

### New Capabilities

None.

### Modified Capabilities

- `query-execution`: a new requirement "OR conditions in joins" (common
  conditions as join keys and pushed filters, derived filters for each
  side).

## Impact

- `src/plan/joins.zig`: `pushWhere` and `addOn` take common conditions out of
  an `OR` conjunct and push derived filters. `finish` is unchanged.
- `sameExpr` (with `sameValue`) moves from `src/plan/binder.zig` to
  `src/plan/bound.zig`, so that `joins.zig` can use it.
- Correlated subqueries and `LATERAL` inputs benefit too, because
  `plan/decorrelate.zig` distributes conditions through the same functions.
- Tests: `tests/slt/query-execution/or_conditions_in_joins.slt`, and unit
  tests in `src/plan/joins.zig`.
- No dependencies, no new modules.
