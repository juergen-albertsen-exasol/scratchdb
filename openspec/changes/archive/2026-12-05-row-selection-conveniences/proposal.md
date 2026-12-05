## Why

Three everyday analytical patterns take a derived table today, or listing
every column by hand:
- "The latest row per customer" needs a `row_number()` subquery and an
  outer `WHERE`.
- "Every column but one" means writing out all the others.
- "Every column, one of them changed" means the same.

`DISTINCT ON`, `QUALIFY` and `SELECT * EXCLUDE/REPLACE` express each in one
query. They were planned as step 6.5's dialect conveniences (`ROADMAP.md`,
decided 2026-12-01), and today `QUALIFY` is reserved but fails with "not
supported yet". This is step 6.5.

## What Changes

- **`SELECT DISTINCT ON (expr, ...)`** keeps one row per distinct tuple of
  the expressions: the first one in `ORDER BY` order. The keys are written
  like `ORDER BY` keys: a select-list position, an output column name, or an
  expression over the input columns. Keys compare as in `SELECT DISTINCT`
  (NULL equals NULL). Without `ORDER BY`, which row of a group is kept is
  unspecified. `LIMIT` and `OFFSET` count the rows that remain.
  - **`ORDER BY` may be anything** (decided 2026-12-05, DuckDB's rule):
    the first row per key in `ORDER BY` order is kept, and the result comes
    in `ORDER BY` order.
  - PostgreSQL 18 requires `ORDER BY` to start with the `DISTINCT ON`
    expressions and fails otherwise (tested). Every query PostgreSQL
    accepts gives the same result here.
  - DuckDB 2.0.1 (tested) behaves as decided. Not in the SQL standard;
    SQLite has no `DISTINCT ON`.
- **`QUALIFY condition`** filters rows after the window functions are
  computed, as `HAVING` does after aggregates.
  - The condition may contain window functions and select-list aliases;
    in grouped queries also aggregates and keys. It must be `BOOLEAN`,
    and rows where it is NULL are dropped.
  - Clause order (DuckDB 2.0.1's, tested):
    `... HAVING ... WINDOW ... QUALIFY ... ORDER BY`.
  - `SELECT DISTINCT` and `DISTINCT ON` apply after `QUALIFY`.
  - **A level without any window function** (in the select list,
    `QUALIFY` or `ORDER BY`) **fails with `binding`** (decided 2026-12-05).
    DuckDB 2.0.1 does the same (tested), as do Snowflake and Databricks
    (from documentation). BigQuery requires no window function (from
    documentation). PostgreSQL 18 and SQLite have no `QUALIFY` (tested:
    syntax error). `QUALIFY` is already reserved.
- **`SELECT * EXCLUDE (name, ...)`** leaves the named columns out of `*`;
  **`SELECT * REPLACE (expr AS name, ...)`** puts the expression in place
  of the named column, at its position and under its name.
  - Both work after `*` and `t.*`, together in the order `EXCLUDE ...
    REPLACE ...`. A single item needs no parentheses.
  - Names may be qualified (`EXCLUDE (t.g)`) and follow the "Name
    matching" rules.
  - **An unqualified name that matches several columns of `*`** (the two
    `g`s of `t JOIN u ON t.g = u.g`) **affects all of them** (decided
    2026-12-05, DuckDB 2.0.1 tested; Snowflake from documentation).
  - Binding errors:
    - a name that is not a column of the star;
    - a name given twice;
    - a name in both lists;
    - a select list left with no columns.
  - The spelling follows DuckDB (tested) and Snowflake (from
    documentation). ClickHouse and BigQuery write `* EXCEPT`, which reads
    like the set operation and is not offered (decided 2026-12-01).
    PostgreSQL 18 and SQLite have neither (tested: syntax error).
- All three work wherever a `SELECT` does: in derived tables, CTEs,
  subqueries (correlated ones included), `LATERAL` inputs and set
  operation operands.

SQL surface: the `DISTINCT ON (...)` form of `SELECT`, the `QUALIFY`
clause, and the `EXCLUDE`/`REPLACE` modifiers of `*` and `t.*`. No
functions, statements, settings or system tables. No new reserved word:
`EXCLUDE` and `REPLACE` stay names everywhere (also `replace(...)`, the
string function), since nothing else can follow a star.

## Capabilities

### New Capabilities

None.

### Modified Capabilities

- `query-execution`: new requirements "DISTINCT ON", "QUALIFY",
  "SELECT * EXCLUDE and REPLACE" and "Row selection conveniences in
  subqueries"; "Misplaced window functions" lists `QUALIFY` as a clause
  where window functions are allowed.

## Non-goals

- `COLUMNS(...)`, `* LIKE`/`* SIMILAR TO` column patterns, `* RENAME`
  (DuckDB, Snowflake).
- `* EXCEPT` (BigQuery, ClickHouse spelling).
- `PIVOT`/`UNPIVOT` (an open question in `ROADMAP.md`).
- `DISTINCT ON` in aggregates (`count(DISTINCT ON ...)` does not exist
  anywhere tested).
- Faster `DISTINCT ON` when the `ORDER BY` keys start with the `DISTINCT
  ON` keys (a streaming comparison with the previous row instead of a hash
  set). The hash set is correct for every order; the optimization can come
  later.

## Impact

- `src/sql/ast.zig`, `src/sql/parser.zig`: `Select.distinct_on`,
  `Select.qualify`, the star items' `exclude`/`replace` lists; `QUALIFY`
  leaves `later_clauses`.
- `src/plan/bound.zig`, `src/plan/binder.zig`: `Query.distinct_on`
  (projection indexes) and `Query.qualify`; star expansion with
  exclusions and replacements; the window check for `QUALIFY`.
- `src/plan/decorrelate.zig` and every walker over a level's `having`
  and projections also cover `qualify` and `distinct_on`.
- `src/exec/pipeline.zig`, `src/exec/distinct.zig`: distinct over chosen
  key columns, placed after the sort for `DISTINCT ON`; `QUALIFY` is the
  filter of the stage after the window.
- New SQL logic tests under `tests/slt/query-execution/`.
- No dependencies; binary size grows only by the new parser and binder
  paths.
