## Why

Flight SQL clients (ADBC, the Flight SQL JDBC driver) prepare statements
with `?` placeholders and bind values afterwards, so step 16.3.2 needs
statement parameters in the engine. Following "everything through SQL"
(decided 2026-12-17, `ROADMAP.md`), parameters are a SQL feature of their
own first: `PREPARE`, `EXECUTE` and `DEALLOCATE` make them usable from
every interface and testable in SQL logic tests, which cannot reach the
Flight SQL server.

## What Changes

- Parameters `$1`, `$2`, ... and `?` in SQL text. Each `?` is the next of
  `$1`, `$2`, ... from left to right; a statement that uses both forms
  fails with `syntax`. Parameters are allowed only in a prepared
  statement, and only in queries, `INSERT`, `UPDATE`, `DELETE` and
  `MERGE`; elsewhere they are a `syntax` error.
- `PREPARE name [(type, ...)] AS <statement>`: binds the statement in the
  session's current snapshot, fixes each parameter's type from its
  context (as an untyped quoted literal is typed today; no context:
  `VARCHAR`; the optional list gives types explicitly) and keeps it under
  `name` for the session's life.
- `EXECUTE name [(value, ...)]`: binds the statement again against the
  current catalog with the values converted to the parameter types and
  runs it as if it had been written in its place (rows, a count, or
  nothing).
- `DEALLOCATE [PREPARE] name` and `DEALLOCATE [PREPARE] ALL`.
- `information_schema.prepared_statements` (name, statement text) and
  `information_schema.prepared_statement_parameters` (one row per
  parameter with its type), listing the session's prepared statements.
- A session API (`Session.prepare`) that reports a statement's parameter
  types and result columns, which step 16.3.2 builds on.

SQL surface: the statements `PREPARE`, `EXECUTE`, `DEALLOCATE`; the
parameter tokens `$n` and `?`; the `information_schema` tables
`prepared_statements` and `prepared_statement_parameters`. No settings,
no functions.

## Capabilities

### New Capabilities
- `prepared-statements`: parameters in SQL text, their numbering and
  typing, and the statements `PREPARE`, `EXECUTE` and `DEALLOCATE`.

### Modified Capabilities
- `sql-admin`: the requirement "information_schema" gains the tables
  `prepared_statements` and `prepared_statement_parameters`.

## Non-goals

- Flight SQL: statement updates, `CreatePreparedStatement`,
  `ClosePreparedStatement` and binding parameter values from Arrow
  batches are step 16.3.2.
- Plan caching: `EXECUTE` binds the statement again each time; keeping a
  bound plan is a later optimization.
- Named parameters (`:name`, `$name`) and SQLite's `?NNN`.
- Parameters in DDL, `COPY`, `CREATE TABLE ... AS`, `SET` and the other
  statements that are not queries or DML.
- Prepared statements shared between sessions or surviving a restart.

## Impact

- `src/sql/`: tokenizer (`$n`, `?`), AST (`parameter` expression,
  `Prepare`, `Execute`, `Deallocate` statements), parser (numbering,
  mixing check, where parameters are allowed, `parsePrepared`).
- `src/plan/binder.zig`: `Env.parameters`; typing parameters in
  `coerce`/`adaptTo`; binding the values of `EXECUTE`; `bound.Expr`
  marks a parameter placeholder.
- `src/session/`: the session's prepared statements, the three
  statements, `Session.prepare`, the two `information_schema` tables.
- `src/slt/`: nothing new; tests are `.slt` files under
  `tests/slt/prepared-statements/` plus unit tests.
- No new dependency.
