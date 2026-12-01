## MODIFIED Requirements

### Requirement: Execute SQL queries without tables
The system SHALL execute `SELECT` and `VALUES` statements that do not
reference a stored table and SHALL return every result as named, typed
columns and rows. A `SELECT` SHALL consist of a select list (expressions, `*`,
`t.*`, each expression optionally aliased with or without `AS`), an optional
`FROM` with exactly one table reference, and an optional `WHERE`. A table
reference SHALL be a derived table, `(VALUES ...)` or `(SELECT ...)`, or a
quoted Parquet file path (capability `parquet-reader`), optionally followed by
`[AS] alias` and an optional column list `alias(c1, c2, ...)` that renames
the leading columns. Without a column list, the
columns of a `VALUES` list SHALL be named `column1`, `column2`, ...; a `VALUES`
statement on its own SHALL return the same columns. All rows of a `VALUES`
list SHALL have the same number of values, otherwise the statement SHALL fail
with category `syntax` and a message containing `VALUES`. A column list
naming more columns than the table reference has SHALL fail with category
`binding` and a message containing the alias. `*` without `FROM` SHALL fail
with category `binding` and a message containing `*`.

#### Scenario: Literal expressions with aliases
- **WHEN** the query `SELECT 1 + 2 AS three, 'a' || 'b' AS s` is executed
- **THEN** the result has columns `three` and `s` and exactly one row `(3, 'ab')`

#### Scenario: VALUES statement
- **WHEN** the statement `VALUES (1, 'a'), (2, 'b')` is executed
- **THEN** the result has columns `column1` and `column2` and the rows `(1, 'a')`, `(2, 'b')` in that order

#### Scenario: Derived table with a column list
- **WHEN** the query `SELECT y, x FROM (VALUES (1, 'a'), (2, 'b')) AS t(x, y)` is executed
- **THEN** the result has columns `y` and `x` and the rows `('a', 1)`, `('b', 2)`

#### Scenario: Derived table without a column list
- **WHEN** the query `SELECT column2 FROM (VALUES (1, 'a')) t` is executed
- **THEN** the result is one column `column2` with the single value `'a'`

#### Scenario: Subquery as derived table
- **WHEN** the query `SELECT s.z * 10 AS w FROM (SELECT x + 1 AS z FROM (VALUES (1), (2)) AS t(x)) AS s` is executed
- **THEN** the result is one column `w` with the rows `20`, `30`

#### Scenario: Star and qualified star
- **WHEN** the queries `SELECT * FROM (VALUES (1, 'a')) AS t(x, y)` and `SELECT t.*, 0 AS z FROM (VALUES (1, 'a')) AS t(x, y)` are executed
- **THEN** the first returns columns `x`, `y` and the row `(1, 'a')`; the second returns columns `x`, `y`, `z` and the row `(1, 'a', 0)`

#### Scenario: WHERE filters rows
- **WHEN** the query `SELECT x FROM (VALUES (1), (2), (3)) AS t(x) WHERE x > 1` is executed
- **THEN** the result rows are `2` and `3` in that order

#### Scenario: Empty result keeps its columns
- **WHEN** the query `SELECT 1 AS x WHERE false` is executed
- **THEN** the result has one column `x` of type `BIGINT` and zero rows

#### Scenario: VALUES rows of different lengths
- **WHEN** the statement `VALUES (1, 2), (3)` is executed
- **THEN** an error with category `syntax` is returned and its message contains `VALUES`

#### Scenario: Too many column aliases
- **WHEN** the query `SELECT * FROM (VALUES (1)) AS t(x, y)` is executed
- **THEN** an error with category `binding` is returned and its message contains `t`

#### Scenario: Star without FROM
- **WHEN** the query `SELECT *` is executed
- **THEN** an error with category `binding` is returned and its message contains `*`

#### Scenario: Parquet file as table reference
- **WHEN** the query `SELECT t.x FROM 'testdata/people.parquet' AS t(x) WHERE t.x > 1` is executed
- **THEN** the result is one column `x` with the rows `2`, `3` in that order
