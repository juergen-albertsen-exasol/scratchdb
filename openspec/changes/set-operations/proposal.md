## Why

`UNION`, `INTERSECT` and `EXCEPT` are basic SQL that every analytical user
expects; today they fail with "UNION is not supported yet". TPC-DS needs
them (step 8), recursive CTEs build on `UNION` (step 6.6), and `UNION ALL` is
the workaround the roadmap names for reading several unrelated Parquet paths
(see the `read_parquet` decision in `ROADMAP.md`). This is step 6.3.

## What Changes

- **Set operations:** `query UNION [ALL | DISTINCT] query`, `INTERSECT [ALL |
  DISTINCT]` and `EXCEPT [ALL | DISTINCT]`. Without `ALL` duplicates are
  removed; with `ALL` they are kept as multisets (`INTERSECT ALL`: a row as
  often as the smaller count of both sides; `EXCEPT ALL`: the left count
  minus the right count). NULLs compare as equal (not distinct), as in
  `SELECT DISTINCT`.
- **Precedence:** `INTERSECT` binds tighter than `UNION` and `EXCEPT`, which
  are equal and left-associative; parentheses group (SQL standard, PostgreSQL
  18, DuckDB 2.0.1, ClickHouse; tested. SQLite's strict left to right was
  rejected).
- **Parenthesized queries** become operands and statements: `(SELECT ...
  ORDER BY x LIMIT 3) UNION ALL (SELECT ...)`, and `(SELECT 1)` on its own.
  `ORDER BY`, `LIMIT`, `OFFSET` and `FETCH` after the last operand apply to
  the whole set operation; an operand that has its own needs parentheses.
- **Column count, names and types:** both sides need the same number of
  columns (`binding` error otherwise). Names come from the first operand.
  Each result column's type is the common type of both sides by the same
  rule as `VALUES` columns: lossless widening, quoted literals adapt, other
  mismatches are a `type` error with a `CAST` hint (as PostgreSQL 18; DuckDB's
  looser rule, `INTEGER` with `VARCHAR` → `VARCHAR`, was rejected).
- **`ORDER BY` on a set operation** takes output column names (of the first
  operand), positions, and expressions over output columns (`ORDER BY -a`,
  `lower(name)`), as DuckDB 2.0.1 does (tested). This deviates from
  PostgreSQL 18 and SQLite, which refuse expressions; recorded in the spec.
  Any other name (a column of an operand's `FROM`, an alias only a later
  operand uses) is a `binding` error naming the output columns.
- **`UNION [ALL] BY NAME`** (DuckDB's spelling, tested in 2.0.1): columns are
  matched by name instead of position; the result has the first operand's
  columns, then the second operand's other columns, and a side lacking a
  column contributes NULL. Only for `UNION`, as in DuckDB.
- **Not accepted:** `MINUS` as a synonym for `EXCEPT` (Oracle, Snowflake,
  Exasol from documentation; not PostgreSQL, DuckDB, SQLite or ClickHouse,
  tested), because it would reserve the word `minus`.
- Set operations work wherever a query does: in derived tables, CTEs,
  scalar, `IN`, `EXISTS` and quantified subqueries, correlated ones and
  `LATERAL` inputs included.

SQL surface: the operators above (no new statements, functions, settings or
system tables). `UNION`, `INTERSECT` and `EXCEPT` were reserved already.

## Non-goals

- `INTERSECT BY NAME`, `EXCEPT BY NAME` (DuckDB has neither), `CORRESPONDING`
  (SQL standard, in almost no engine), `MINUS`.
- `WITH RECURSIVE` (step 6.6).
- A query that begins with a parenthesized operand where an expression or a
  `FROM` item starts (`FROM ((SELECT 1) UNION SELECT 2) t`, `x IN ((SELECT
  1) UNION SELECT 2)`): the parser takes `((` there as a parenthesized
  expression or join. `FROM (SELECT 1 UNION (SELECT 2)) t` works. Recorded
  in the spec as a limitation.
- A stable row order of `UNION ALL` without `ORDER BY` beyond what the spec
  guarantees (left operand's rows before the right one's is not promised).
- Optimizations across set operations: pushing `WHERE` of an outer query
  into the operands, pruning Parquet row groups through a set operation,
  turning `UNION` into `UNION ALL` when the sides cannot overlap.

## Capabilities

### New Capabilities

None.

### Modified Capabilities

- `query-execution`: new requirements "Set operations", "Set operation
  precedence and parentheses", "Set operation columns and types", "ORDER BY
  and LIMIT on set operations", "UNION BY NAME", and "Set operations in
  subqueries".

## Impact

- `src/sql/ast.zig`, `src/sql/parser.zig`: a set-operation body and
  parenthesized operands, parsed with precedence; `later_clauses` loses
  `union`, `intersect` and `except`.
- `src/plan/bound.zig`, `src/plan/binder.zig`: a `set_operation` source,
  column count and type checks, `BY NAME` matching, `ORDER BY` over output
  columns.
- `src/plan/decorrelate.zig`: set operations in correlated subqueries and
  `LATERAL` inputs.
- `src/exec/pipeline.zig` and a new `src/exec/setop.zig` (the `INTERSECT` /
  `EXCEPT` operator; `UNION` reuses the pipeline and `exec/distinct.zig`).
- Tests: new `.slt` files under `tests/slt/query-execution/`, parser and
  binder unit tests; ported cases from PostgreSQL's `union.sql`.
- No dependencies, no new source directories.
