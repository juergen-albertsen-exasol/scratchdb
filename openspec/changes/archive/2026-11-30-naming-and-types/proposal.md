## Why

Result column names and type names are what agents and humans see first, and
today both leak DataFusion internals: `SELECT 1 + 2` returns a column named
`Int64(1) + Int64(2)`, and `DESCRIBE` shows Arrow types such as `Int32` or
`Utf8View`. Agents use column names as JSON keys and type names to write SQL,
so both should be plain SQL. Fixing this now, before step 2b adds tables and
more tests depend on the current names, keeps the change small.

## What Changes

- **BREAKING** Unaliased expressions in a select list are named after their
  SQL text as written (whitespace runs collapsed), e.g. `1 + 2`, `upper(name)`,
  `count(*)`. Repeated names get `_1`, `_2`, ... suffixes. Aliases and plain
  column references keep their names. Applies to every `SELECT`, including
  subqueries and CTEs, so outer queries can reference inner names.
- **BREAKING** `DESCRIBE` reports SQL type names (`INTEGER`, `VARCHAR`,
  `DECIMAL(10,2)`, ...) instead of Arrow names.
- `DESCRIBE` also accepts table and view names, not only Parquet sources.
- New function `typeof(expr)` returning the SQL type name of an expression.

Non-goals:
- Type names in `information_schema.columns` (moves to step 2b, which takes
  over the catalog; today it lists no user tables).
- Rewriting type names inside DataFusion error messages.
- Changing `arrow_typeof()`, which keeps returning Arrow names for experts.

## Capabilities

### New Capabilities
- `sql-types`: the SQL type names scratchdb reports for values, and `typeof()`.

### Modified Capabilities
- `query-execution`: adds result column naming for unaliased expressions.
- `sql-admin`: `DESCRIBE` reports SQL type names and accepts table names.

## Impact

- SQL surface: `typeof(expr)`; `DESCRIBE <table name>`; new column names.
- Code: `scratchdb-core` session layer (statement rewriting before planning,
  type-name mapping, `DESCRIBE`). No new dependencies.
- Existing tests whose expectations rely on DataFusion names are updated.
- `ROADMAP.md`: step 2a in progress; information_schema type names noted for 2b.
