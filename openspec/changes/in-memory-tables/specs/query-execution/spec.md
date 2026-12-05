## MODIFIED Requirements

### Requirement: Execute SQL queries without tables
The system SHALL execute `SELECT` and `VALUES` statements and SHALL return
every result as named, typed columns and rows. A `SELECT` SHALL consist of `SELECT`, optionally `DISTINCT` or `ALL` (see
"SELECT DISTINCT"), a select list (expressions, `*`, `t.*`, each expression
optionally aliased with or without `AS`), an optional `FROM` with one or
more items separated by commas, each a table reference or a join of table
references (see "Joins" and "Comma joins"), an optional `WHERE`, an optional `GROUP BY` (see "GROUP
BY") and an optional `HAVING` (see "HAVING"). A `SELECT` or `VALUES` query,
also as a derived table or a subquery, MAY be preceded by `WITH` (see "Common
table expressions") and MAY be followed by `ORDER BY` (see "ORDER BY") and
then by `LIMIT`/`OFFSET` or `OFFSET`/`FETCH` (see "LIMIT and OFFSET"). A table
reference SHALL be a derived table, `(VALUES ...)` or `(SELECT ...)`, the name
of a common table expression, the name of a table (capability
`table-storage`), or a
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

#### Scenario: All clauses together
- **WHEN** `SELECT x % 2 AS p, count(*) AS n FROM (VALUES (1), (2), (3), (4), (5)) AS t(x) WHERE x > 1 GROUP BY p HAVING count(*) > 1 ORDER BY p DESC LIMIT 1` is executed
- **THEN** the only row is `(1, 2)`

#### Scenario: Several items in FROM
- **WHEN** the query `SELECT a.x, b.y FROM (VALUES (1)) AS a(x) JOIN (VALUES (2)) AS b(y) ON true, (VALUES (3)) AS c(z)` is executed
- **THEN** the result has columns `x`, `y` and the single row `(1, 2)`

#### Scenario: A common table expression as table reference
- **WHEN** the query `WITH t(x) AS (VALUES (1), (2)) SELECT s.x FROM t AS s(x) WHERE s.x > 1` is executed
- **THEN** the result is one column `x` with the single row `2`

#### Scenario: A table as table reference
- **WHEN** `CREATE TABLE t (x INTEGER)`, `INSERT INTO t VALUES (1), (2)` and `SELECT s.y FROM t AS s(y) WHERE s.y > 1` are executed
- **THEN** the result is one column `y` with the single row `2`

### Requirement: Categorized errors
Every failed statement SHALL produce an error with exactly one category from
`syntax`, `binding`, `type`, `execution`, `io`, `constraint`, `resources`,
`internal`, and a message, and MAY carry a hint that says how to avoid the
error. Messages that concern a named object (table, column, function, type)
SHALL contain that name. A failed statement SHALL NOT
return a partial result. Running out of memory SHALL fail with category
`resources`; a defect in scratchdb itself SHALL be reported with category
`internal` rather than ending the process where it can be caught.

#### Scenario: Syntax error
- **WHEN** the statement `SELEC 1` is executed
- **THEN** an error with category `syntax` is returned

#### Scenario: Unterminated string
- **WHEN** the statement `SELECT 'abc` is executed
- **THEN** an error with category `syntax` is returned

#### Scenario: Unknown column
- **WHEN** the query `SELECT foo` is executed
- **THEN** an error with category `binding` is returned and its message contains `foo`

#### Scenario: Unknown table
- **WHEN** the query `SELECT * FROM missing_table` is executed
- **THEN** an error with category `binding` is returned and its message contains `missing_table`

#### Scenario: No partial result
- **WHEN** `SELECT 10 / x AS q FROM (VALUES (5), (0), (2)) AS t(x)` is executed
- **THEN** an error with category `execution` is returned and no rows are returned

#### Scenario: Constraint violation
- **WHEN** `CREATE TABLE t (id INTEGER NOT NULL)` and `INSERT INTO t VALUES (NULL)` are executed
- **THEN** the insert fails with category `constraint` and a message containing `id`
