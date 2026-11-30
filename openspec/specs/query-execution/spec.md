# query-execution Specification

## Purpose
How SQL statements execute through the shared session layer: results as named,
typed columns and rows, SQL NULL semantics, and errors with a stable category
(`syntax`, `binding`, `type`, `execution`, `io`, `internal`) that every
interface reports the same way.

## Requirements
### Requirement: Execute SQL queries without tables
The system SHALL execute `SELECT` statements that do not reference any table,
including literals, arithmetic, string expressions, `VALUES`, common table
expressions and window functions, and SHALL return every result as named,
typed columns and rows.

#### Scenario: Literal expressions with aliases
- **WHEN** the query `SELECT 1 + 2 AS three, 'a' || 'b' AS s` is executed
- **THEN** the result has columns `three` and `s` and exactly one row `(3, 'ab')`

#### Scenario: Integer and decimal division
- **WHEN** the query `SELECT 7 / 2 AS i, 7.0 / 2 AS d` is executed
- **THEN** the result is one row with `i = 3` and `d = 3.5`

#### Scenario: CTE with window function
- **WHEN** the query `WITH t(x) AS (VALUES (1), (2), (3)) SELECT x, SUM(x) OVER (ORDER BY x) AS running FROM t ORDER BY x` is executed
- **THEN** the result rows are `(1, 1)`, `(2, 3)`, `(3, 6)` in that order

#### Scenario: Empty result keeps its columns
- **WHEN** the query `SELECT 1 AS x WHERE false` is executed
- **THEN** the result has one column `x` and zero rows

### Requirement: NULL semantics
The system SHALL apply SQL three-valued logic: comparisons and arithmetic with
NULL yield NULL, `IS NULL` / `IS NOT NULL` yield booleans, and aggregates
ignore NULL inputs.

#### Scenario: Comparison with NULL
- **WHEN** the query `SELECT NULL = NULL AS eq, NULL IS NULL AS isnull, 1 + NULL AS sum` is executed
- **THEN** the result is one row with `eq = NULL`, `isnull = true`, `sum = NULL`

#### Scenario: Aggregates ignore NULL
- **WHEN** the query `SELECT COUNT(x) AS c, COUNT(*) AS n, SUM(x) AS s FROM (VALUES (1), (NULL), (2)) AS t(x)` is executed
- **THEN** the result is one row with `c = 2`, `n = 3`, `s = 3`

#### Scenario: Aggregate over only NULLs
- **WHEN** the query `SELECT SUM(x) AS s FROM (VALUES (CAST(NULL AS INTEGER))) AS t(x)` is executed
- **THEN** the result is one row with `s = NULL`

### Requirement: Categorized errors
Every failed statement SHALL produce an error with exactly one category from
`syntax`, `binding`, `type`, `execution`, `io`, `internal`, and a message.
Messages that concern a named object (table, column, file) SHALL contain that
name. A failed statement SHALL NOT return a partial result.

#### Scenario: Syntax error
- **WHEN** the statement `SELEC 1` is executed
- **THEN** an error with category `syntax` is returned

#### Scenario: Unknown column
- **WHEN** the query `SELECT foo` is executed
- **THEN** an error with category `binding` is returned and its message contains `foo`

#### Scenario: Unknown table
- **WHEN** the query `SELECT * FROM missing_table` is executed
- **THEN** an error with category `binding` is returned and its message contains `missing_table`

#### Scenario: Invalid cast
- **WHEN** the query `SELECT CAST('abc' AS INTEGER)` is executed
- **THEN** an error with category `type` is returned and its message contains `abc`

#### Scenario: Division by zero
- **WHEN** the query `SELECT x / 0 FROM (VALUES (1)) AS t(x)` is executed
- **THEN** an error with category `execution` is returned and its message contains `zero` (case-insensitive)

### Requirement: Shared session layer
All interfaces SHALL execute SQL through one session layer, so that the same
SQL text produces the same result, column names and error categories on every
interface.

#### Scenario: Same result through library and CLI
- **WHEN** `SELECT 1 + 2 AS three` is executed through the session layer API and through `scratchdb -c` with `--format csv`
- **THEN** both return a single column `three` with the single value `3`

