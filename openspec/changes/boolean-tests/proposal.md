## Why

`x IS NOT TRUE` keeps the rows where a condition is false or unknown, which
`NOT x` does not: `NOT NULL` is NULL, and `WHERE` drops it. scratchdb
rejects the boolean tests with a syntax error today (`SELECT NULL IS NOT
TRUE` fails at `TRUE`); the table format spike (step 10.1) needed `IS NOT
TRUE` for its copy-on-write delete and had to write `NOT coalesce(x,
false)`. The boolean tests are standard SQL (feature F571) and in
PostgreSQL and DuckDB, so a user expects them. This is step 10.2.1, inserted
before persistent tables on 2026-12-07.

## What Changes

- Six predicates at the precedence of `IS [NOT] NULL`: `x IS TRUE`, `x IS
  NOT TRUE`, `x IS FALSE`, `x IS NOT FALSE`, `x IS UNKNOWN`, `x IS NOT
  UNKNOWN`. Each is `BOOLEAN` and never NULL: for `x` NULL, `IS TRUE` and
  `IS FALSE` are false, `IS NOT TRUE` and `IS NOT FALSE` true, `IS UNKNOWN`
  true. Same truth table as PostgreSQL (from documentation) and DuckDB
  2.0.1 (tested).
- The operand must be `BOOLEAN`; a quoted literal or `NULL` takes the type
  `BOOLEAN` (`'true' IS TRUE` is true, `'x' IS TRUE` fails with `type`).
  Another type fails with category `type` naming the test and the type, as
  in PostgreSQL ("argument of IS TRUE must be type boolean", from
  documentation). DuckDB 2.0.1 instead casts (`1 IS TRUE` is true, tested)
  and treats `IS UNKNOWN` as `IS NULL` for any type (`'x' IS UNKNOWN` is
  false, tested); scratchdb follows PostgreSQL, since no value converts
  implicitly to `BOOLEAN` anywhere else either (`SELECT 1 AND true` is a
  `type` error).
- Non-goals: `IS [NOT] DISTINCT FROM` (a separate feature; not asked for
  yet); boolean tests on lists (lists are refused as operands, as for every
  comparison until step 11).

SQL surface: the six predicates above. No new statements, functions,
settings or system tables.

## Capabilities

### New Capabilities

### Modified Capabilities

- `query-execution`: new requirement "Boolean tests".

## Impact

- `src/sql/ast.zig`, `src/sql/parser.zig`: the `IS` branch reads `TRUE`,
  `FALSE` and `UNKNOWN` after `IS [NOT]`.
- `src/plan/binder.zig`: binds the tests as expressions the engine already
  has (`coalesce`, `NOT`, `IS NULL`), so no later phase changes.
- `tests/slt/query-execution/boolean_tests.slt`: the scenarios, with cases
  ported from PostgreSQL's `boolean.sql` regression test.
- No new dependency; no change to the binary beyond the parser and binder
  code.
