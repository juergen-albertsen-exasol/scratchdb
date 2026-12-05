## Why

Hierarchies (an org chart, a bill of materials), graph walks (what can be
reached from a node) and generated series need a query that reads its own
result. In SQL that is `WITH RECURSIVE`. Today the parser refuses it with
"WITH RECURSIVE is not supported yet". This is step 6.6 of `ROADMAP.md`;
its decisions were made on 2026-12-05 (the "Recursive CTEs" row of the
"Decided" table, plus the decimal question below).

## What Changes

- **`WITH RECURSIVE`** before a `WITH` list. A CTE in it whose query refers
  to its own name is recursive and has the form
  `starting part UNION [ALL] recursive part`.
  - The starting part runs once.
  - The recursive part then runs again and again. Each reference to the
    CTE in it reads the rows the previous run added: the starting part's
    rows on the first run.
  - It stops when a run adds no rows. The CTE's rows are all rows added.
  - With `UNION`, a row equal to one already added (NULL equal to NULL) is
    not added again, so cycles in graph data end.
  - A CTE in the list that does not refer to itself behaves as without
    `RECURSIVE`. Forward references to a later CTE stay a `binding` error,
    as in DuckDB (PostgreSQL allows them; mutual recursion is in neither).
- **Scope: the basic form only** (decided 2026-12-05). Every database
  tested has it: PostgreSQL 18, DuckDB 2.0.1, SQLite 3.54, and MySQL and
  SQL Server from documentation.
  - The standard's `SEARCH`/`CYCLE` clauses are left out. PostgreSQL 14+,
    Oracle and DB2 have them (documentation); DuckDB and SQLite reject them
    (tested).
  - DuckDB's `USING KEY` is left out too.
  - Both stay open questions in `ROADMAP.md`.
- **Runaway recursion** (decided 2026-12-05).
  - When the recursive part has run 1,000,000 times and its last run still
    added rows, the statement fails with `execution`, naming the limit.
  - Step 12 turns the limit into a setting that can be raised or turned
    off.
  - An outer `LIMIT` stops the recursion early when the CTE runs as part
    of the query that uses it: `... SELECT * FROM t LIMIT 3` returns three
    rows even without a stopping condition. DuckDB 2.0.1, SQLite and
    PostgreSQL 18 do the same (tested).
  - PostgreSQL, DuckDB and SQLite have no limit; MySQL stops after 1,000
    rounds, SQL Server after 100 (documentation).
- **Where the recursive part may refer to the CTE** (decided 2026-12-05):
  anywhere in `FROM`.
  - That includes several references, derived tables, CTEs inside the
    recursive part, `LATERAL` inputs and the NULL-supplying side of an
    outer join.
  - Aggregates and window functions over these references work too.
  - DuckDB 2.0.1 allows all of these (tested). PostgreSQL 18 refuses
    several references, aggregates and outer joins (tested).
  - A reference inside a subquery in an expression (`WHERE EXISTS (SELECT
    ... FROM t)`) is a `binding` error, as in PostgreSQL and SQLite
    (DuckDB allows it). It can be lifted later without breaking anything.
- **Errors in the form**, all `binding`:
  - a reference to the CTE in its starting part;
  - a self-reference in a query that is not `UNION [ALL]` (`INTERSECT`,
    `EXCEPT`, `BY NAME`, no set operation);
  - `ORDER BY`, `LIMIT` or `OFFSET` on the whole `starting part UNION
    recursive part`.

  PostgreSQL 18 and DuckDB 2.0.1 refuse the same (tested).
  - A parenthesized part may have its own `ORDER BY` and `LIMIT`, which
    apply per run. PostgreSQL 18 and DuckDB 2.0.1 both allow this
    (tested).
  - This narrows the roadmap row's wording, "ORDER BY/LIMIT in the
    recursive part are errors", to what those two databases do.
- **Column types** (decided 2026-12-05).
  - The starting part's types are the CTE's column types, with one
    exception: a `DECIMAL(p,s)` column becomes `DECIMAL(38,s)`, so a
    counter starting at `1.0` (a `DECIMAL(2,1)`) does not overflow at
    `10.0`.
  - The recursive part's values convert to these types only within a
    family, and without loss:
    - integers into integers or decimals;
    - decimals of the same or a smaller scale;
    - `REAL` into `DOUBLE`;
    - strings into strings, bytes into bytes;
    - NULL into anything;
    - other types only into the same type.
  - A value out of range fails as `CAST` does.
  - Anything else is a `type` error naming the CTE and the column, with a
    hint to cast the starting part.
  - Other databases:
    - PostgreSQL 18 requires the starting part's type to be the type of
      the whole union, and fails otherwise (tested).
    - DuckDB 2.0.1 casts silently, so `n + 0.5` into an integer column
      rounds, and `1.0` overflows at `10.0` (tested).
- **Correlated recursive CTEs** (decided 2026-12-05): a recursive CTE that
  refers to columns of an outer query is a `binding` error. DuckDB 2.0.1
  (tested) and PostgreSQL (documentation) support it. This stays an open
  question in `ROADMAP.md`. An uncorrelated recursive CTE inside a
  subquery works.

SQL surface: the `RECURSIVE` keyword after `WITH`. No functions,
statements, settings or system tables; `recursive` stays a name everywhere
else. Step 12 adds the setting for the round limit.

## Capabilities

### New Capabilities

None.

### Modified Capabilities

- `query-execution`:
  - new requirements "Recursive CTEs", "Recursive references",
    "Recursive CTE column types" and "Runaway recursion";
  - "Common table expressions" no longer refuses `WITH RECURSIVE`, and
    its error scenario loses that case.

## Non-goals

- `SEARCH DEPTH|BREADTH FIRST`, `CYCLE` and `USING KEY`.
- Correlated recursive CTEs.
- References to the CTE inside subqueries in expressions.
- Mutual recursion, and forward references under `RECURSIVE`.
- A setting for the round limit (step 12).
- Stopping a materialized recursive CTE early. A CTE read by two
  references, or marked `MATERIALIZED`, runs to its end, because every
  reference may need every row. PostgreSQL reads such a CTE lazily and
  can stop it early (documentation); that can come later.

## Impact

- `src/sql/parser.zig`, `src/sql/ast.zig`: `WITH RECURSIVE` sets a flag on
  the query's `WITH` list.
- `src/plan/bound.zig`:
  - new source kinds `recursive` (starting part, recursive part, `ALL`,
    the CTE's slot and name, the statement slots to reset per run) and
    `working` (the rows of the previous run).
- `src/plan/binder.zig`:
  - recursion detection in `withClause`;
  - the form, reference, correlation and type checks;
  - a check when a subquery is bound.
- `src/plan/decorrelate.zig` and other walkers over sources handle the two
  new kinds.
- `src/exec/pipeline.zig`: `runRecursive`, the loop over runs; `UNION`
  through `exec/distinct.zig`.
- `src/exec/subquery.zig`: the runner keeps the working table per CTE
  slot, and resets CTE buffers and kept build sides between runs.
- New SQL logic tests under `tests/slt/query-execution/`. The `RECURSIVE`
  record in `common_table_expressions.slt` changes.
- No dependencies. The binary grows only by the new binder and executor
  paths.
