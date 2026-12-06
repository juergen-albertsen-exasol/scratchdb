## Context

The parser refuses statements of later steps with "... statements are not
supported yet" (`laterObject`, `later_statements` in
`src/sql/parser.zig`). `CREATE INDEX` went through that path. The roadmap
decided on 2026-12-05 that scratchdb gets no general-purpose secondary
indexes, and that `CREATE INDEX` without a provider fails with a clear
error instead of being accepted and ignored.

## Decisions

### D1. Refused in the parser, category `syntax`

`createTable` and `dropTable` check for `INDEX` (and `UNIQUE INDEX` after
`CREATE [OR REPLACE]`) before `laterObject`, and fail at the word `INDEX`
(or `UNIQUE`) with `<statement>: scratchdb has no secondary indexes` and
the hint `columnar scans need no index; declare keys with PRIMARY KEY or
UNIQUE in CREATE TABLE`. The rest of the statement is not parsed, so every
spelling (PostgreSQL's `USING`, `CONCURRENTLY`, `INCLUDE`, `WHERE`, DuckDB's
and SQLite's forms) gets the same message.

`syntax` matches the other statements scratchdb does not have; `binding`
would need an AST node and a binder path for a statement that never runs.

Comparison: PostgreSQL builds a B-tree; DuckDB builds an ART (tested
locally: `CREATE INDEX i ON t (a)` succeeds), which its documentation
advises against for analytical filters; ClickHouse's `CREATE INDEX ...
TYPE` adds a skip index per block, not per row; Snowflake supports indexes
only on hybrid tables (from documentation).

Rejected: accepting `CREATE INDEX` and doing nothing (misleads users about
performance); keeping the "not supported yet" message.

### D2. Index providers later

When the index providers extension point arrives (after step 10.2),
`CREATE INDEX ... USING <method>` with a loaded provider becomes valid; the
change that adds it modifies this requirement.

## Risks

- Scripts written for PostgreSQL or SQLite that create indexes stop at that
  statement. That was already so; only the message changes.
