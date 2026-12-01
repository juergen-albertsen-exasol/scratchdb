# query-execution Specification

## Purpose
How SQL statements execute through the shared session layer: results as named,
typed columns and rows, SQL NULL semantics, and errors with a stable category
(`syntax`, `binding`, `type`, `execution`, `io`, `constraint`, `resources`,
`internal`) that every interface reports the same way. Every statement commits
on its own; transaction statements are accepted as no-ops for drivers.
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
`syntax`, `binding`, `type`, `execution`, `io`, `constraint`, `resources`,
`internal`, and a message. Messages that concern a named object (table, column,
file) SHALL contain that name. A failed statement SHALL NOT return a partial
result. The category `resources` SHALL be used when a statement fails because
the memory limit would be exceeded (see the `memory-management` spec), with a
message containing `memory limit`.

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

#### Scenario: Constraint violation
- **WHEN** `CREATE TABLE t (id INTEGER NOT NULL)` and then `INSERT INTO t VALUES (NULL)` are executed
- **THEN** the insert fails with category `constraint` and its message contains `id`

#### Scenario: Memory limit exceeded
- **WHEN** `SET GLOBAL memory_limit = '8MiB'` and `SELECT array_length(array_agg(value)) FROM generate_series(1, 5000000)` are executed
- **THEN** an error with category `resources` is returned and its message contains `memory limit`

### Requirement: Shared session layer
All interfaces SHALL execute SQL through one session layer, so that the same
SQL text produces the same result, column names and error categories on every
interface.

#### Scenario: Same result through library and CLI
- **WHEN** `SELECT 1 + 2 AS three` is executed through the session layer API and through `scratchdb -c` with `--format csv`
- **THEN** both return a single column `three` with the single value `3`

### Requirement: Result column names
Every result column SHALL have a name. A column produced by an alias takes the
alias; a plain column reference takes the column's name. Any other select-list
expression SHALL be named after its SQL text exactly as written, with each run
of whitespace collapsed to one space. If a name produced this way repeats an
earlier output name in the same select list, it SHALL get the suffix `_1`, the
next repeat `_2`, and so on. These rules apply to every `SELECT`, including
subqueries and common table expressions.

#### Scenario: Expressions are named after their text
- **WHEN** `SELECT 1 + 2, upper('a'), count(*) FROM (VALUES (1)) AS t(x)` is executed
- **THEN** the result columns are named `1 + 2`, `upper('a')`, `count(*)` and the row is `(3, 'A', 1)`

#### Scenario: Text is kept as written, whitespace collapsed
- **WHEN** the text `SELECT UPPER(  'a'  ),  1`, a line break, and `+   2` is executed as one statement
- **THEN** the result columns are named `UPPER( 'a' )` and `1 + 2`

#### Scenario: Aliases and column references keep their names
- **WHEN** `SELECT x, t.y, x + 1 AS z FROM (VALUES (1, 2)) AS t(x, y)` is executed
- **THEN** the result columns are named `x`, `y`, `z`

#### Scenario: Repeated expression names get suffixes
- **WHEN** `SELECT 1 + 1, 1 + 1, 1 + 1` is executed
- **THEN** the result columns are named `1 + 1`, `1 + 1_1`, `1 + 1_2`

#### Scenario: Inner names can be referenced
- **WHEN** `SELECT "x + 1" FROM (SELECT x + 1 FROM (VALUES (1)) AS t(x)) AS s` is executed
- **THEN** the result is one column named `x + 1` with the single value `2`

#### Scenario: Grouping and ordering by expressions still work
- **WHEN** `SELECT x % 2, count(*) FROM (VALUES (1), (2), (3)) AS t(x) GROUP BY x % 2 ORDER BY x % 2` is executed
- **THEN** the result columns are named `x % 2`, `count(*)` and the rows are `(0, 1)`, `(1, 2)`

### Requirement: Transaction statements
The system SHALL accept the statements `BEGIN`, `BEGIN TRANSACTION`, `BEGIN WORK`, `START
TRANSACTION`, `COMMIT`, `COMMIT TRANSACTION`, `COMMIT WORK`, `END`,
`ROLLBACK`, `ROLLBACK TRANSACTION` and `ROLLBACK WORK` on every interface,
returning no result columns. scratchdb has no multi-statement
transactions: every statement takes effect when it completes, whether or not a
`BEGIN` preceded it, and `ROLLBACK` SHALL NOT undo anything. This deviates from
PostgreSQL and exists so that Postgres drivers, which send these statements by
default, work. Transaction options (isolation level, `READ ONLY`, savepoints,
`ROLLBACK TO SAVEPOINT`) SHALL fail with category `binding` and a message
containing `transaction`.

#### Scenario: Statements are accepted
- **WHEN** `BEGIN`, `COMMIT`, `START TRANSACTION`, `END`, `BEGIN WORK`, `ROLLBACK` are executed one by one
- **THEN** each succeeds and returns no result columns

#### Scenario: ROLLBACK undoes nothing
- **WHEN** `CREATE TABLE tx (id INTEGER)`, `BEGIN`, `INSERT INTO tx VALUES (1)`, `ROLLBACK` and `SELECT count(*) AS n FROM tx` are executed
- **THEN** the result is the single row `1`

#### Scenario: Transaction options are rejected
- **WHEN** `BEGIN ISOLATION LEVEL SERIALIZABLE` is executed, then `SAVEPOINT s`
- **THEN** both fail with category `binding` and a message containing `transaction`

