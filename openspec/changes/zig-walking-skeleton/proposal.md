## Why

The Zig branch has a build and a binary that prints its version, but no
engine. Every later step (Parquet, relational operators, tables, Flight SQL)
needs the same backbone: SQL text in, a parsed and bound statement, columnar
batches pushed through vectorized pipelines, and results or categorized errors
out through one session layer. This change builds that backbone end to end on
the smallest SQL that exercises it, together with the SQL logic test runner
every later change relies on. It also fixes the SQL dialect decisions taken
for Z1 (`ROADMAP.md`) in specs, so they hold from the first query on.

## What Changes

- **Session layer** (`Database`, `Session`): executes SQL text and returns
  results as named, typed columns, or an error with a category and a message.
  Every interface goes through it.
- **SQL core**: hand-written tokenizer and parser, binder (names, types,
  coercion), and push-based vectorized pipelines over batches of 2,048 values.
- **SQL surface added:**
  - statements: `SELECT` and `VALUES`; several separated by `;`;
  - `SELECT` with a select list (expressions, `*`, `t.*`, aliases with or
    without `AS`), an optional `FROM` with one derived table
    (`(VALUES ...) [AS] t[(cols)]` or `(SELECT ...) [AS] t[(cols)]`), and an
    optional `WHERE`;
  - literals: integers (`BIGINT`, or `DECIMAL(p,0)` beyond 64 bits),
    decimals (`DECIMAL(p,s)`), exponent literals (`DOUBLE`), strings,
    `TRUE`/`FALSE`, `NULL`;
  - operators: unary `-`/`+`; `+ - * / // %`; `||`;
    `= <> != < <= > >=`; `AND OR NOT`; `IS [NOT] NULL`; `CASE` (simple and
    searched); `CAST(x AS t)` and `x::t`; parentheses; `--` and `/* */`
    comments;
  - functions: `upper`, `lower`, `length`, `nullif`, `coalesce`, `typeof`;
  - types: `BOOLEAN`, `INTEGER`, `BIGINT`, `DOUBLE`, `DECIMAL(p,s)` (up to 38
    digits), `VARCHAR`, and the type of the `NULL` literal.
- **Dialect rules** (from `ROADMAP.md`): exact decimal literals; `/` never
  truncates and stays `DECIMAL` (`7 / 2` = `3.500000`), `//` truncates; 64-bit
  integer arithmetic; division by zero and overflow are errors with a hint;
  quoted literals adapt to their context (`1 = '1'`), typed values never
  convert implicitly; names match case-insensitively and keep their spelling;
  values print as specified (decimals with their scale, doubles shortest with
  `.0`, booleans `true`/`false`).
- **CLI**: `scratchdb --version`, `--help`, `-c <sql>`, SQL from stdin,
  `--format table|csv|json`, errors on stderr as `Error [<category>]:
  <message>`, exit codes 0/1/2. Without `-c`, the binary reads SQL from stdin
  until end of input, terminal or not; the interactive shell is step Z1b.
- **SQL logic test runner** in Zig (`zig build slt`, also run by `zig build
  test` and `check`): runs every `.slt` file in-process with a fresh database
  per file, holds back records marked `onlyif <label>` for features not built
  yet, and reports how many records wait on each label. Every existing `.slt`
  record that needs a later feature gets its label; expectations that
  contradict the Z1 dialect decisions are corrected.
- **Release build mode** (`small` or `safe`) decided by measurement.

## Capabilities

### New Capabilities
- `query-execution`: executing `SELECT`/`VALUES` without tables through the
  session layer: results as named, typed columns; literals and types;
  arithmetic, comparison, boolean logic and NULL semantics; mixing literals
  with typed values; casts; functions; value text; categorized errors; result
  column names; name matching. Requirements adapted from
  `openspec/reference/query-execution`, plus the expression and type rules
  the reference left to DataFusion.
- `cli-shell`: the binary's non-interactive use: version and help, `-c`,
  stdin, output formats, error output and exit codes. Adapted from
  `openspec/reference/cli-shell` without the interactive shell.

### Modified Capabilities
None (`openspec/specs/` is empty).

## Non-goals

- Tables, Parquet, aggregates, `GROUP BY`, `ORDER BY`, `LIMIT`, joins, CTEs,
  window functions, `BETWEEN`, `IN`, `LIKE` (Z2, Z3, Z6). Their `.slt` records
  are labeled, not removed.
- Types beyond the six above (`SMALLINT`, `REAL`, dates, timestamps, lists,
  ...) and the full SQL type-name table (Z4). `typeof()` is included early
  because Z1's type decisions need it to be testable.
- Unicode case mapping: `upper`/`lower` map ASCII letters only (see
  `design.md`).
- Settings, `SHOW`, `DESCRIBE`, `version()`, `information_schema` (Z5).
- Transaction statements (open question due by Z6).
- The interactive shell (Z1b).
- Parallel execution and query optimization. Memory accounting is in place;
  the memory limit comes with Z8.

## Impact

- New code under `src/` (`sql/`, `plan/`, `exec/`, `session/`, `cli/`,
  `slt/`; boundaries in `design.md`).
- `build.zig`: new `slt` step and runner executable, included in `test` and
  `check`.
- `tests/slt/`: `onlyif` labels on records for later features; spec headers
  point at `openspec/specs/`; corrected expectations for `7 / 2` and
  `7.0 / 2`.
- No dependencies beyond Zig's standard library; none need confirmation.
