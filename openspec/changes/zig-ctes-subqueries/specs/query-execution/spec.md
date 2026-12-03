## MODIFIED Requirements

### Requirement: Execute SQL queries without tables
The system SHALL execute `SELECT` and `VALUES` statements that do not
reference a stored table and SHALL return every result as named, typed
columns and rows. A `SELECT` SHALL consist of `SELECT`, optionally `DISTINCT` or `ALL` (see
"SELECT DISTINCT"), a select list (expressions, `*`, `t.*`, each expression
optionally aliased with or without `AS`), an optional `FROM` with one or
more items separated by commas, each a table reference or a join of table
references (see "Joins" and "Comma joins"), an optional `WHERE`, an optional `GROUP BY` (see "GROUP
BY") and an optional `HAVING` (see "HAVING"). A `SELECT` or `VALUES` query,
also as a derived table or a subquery, MAY be preceded by `WITH` (see "Common
table expressions") and MAY be followed by `ORDER BY` (see "ORDER BY") and
then by `LIMIT`/`OFFSET` or `OFFSET`/`FETCH` (see "LIMIT and OFFSET"). A table
reference SHALL be a derived table, `(VALUES ...)` or `(SELECT ...)`, the name
of a common table expression, or a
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

## ADDED Requirements

### Requirement: Common table expressions
A query SHALL accept a `WITH` clause before it: `WITH name [(c1, c2, ...)]
AS [MATERIALIZED | NOT MATERIALIZED] (query)`, more of them separated by
commas, then the query. This holds for a whole statement, a derived table
and a subquery. Each common table expression (CTE) SHALL be usable by its
name as a table reference in the CTEs after it and in the query, with its
columns named by the column list (leading columns) or else by the query.
A CTE name SHALL be matched case-insensitively, and SHALL hide a CTE of the
same name of an enclosing query. A CTE MAY be referenced any number of
times, and each reference SHALL return all its rows. The same name twice
in one `WITH` SHALL fail with category `binding` and a message containing
the name and `more than once`. A reference to a CTE of the same `WITH` that
comes later SHALL fail with category `binding` and a message containing
the name. A column list naming more columns than the CTE has SHALL fail
with category `binding` and a message containing the name. `WITH
RECURSIVE` SHALL fail with category `syntax` and a message containing
`RECURSIVE`. Every CTE SHALL be bound, also when it is not used, so a
binding error in an unused CTE fails the statement (as PostgreSQL does; a
deliberate difference from DuckDB, which ignores unused CTEs). A CTE that
is not used SHALL NOT run. `MATERIALIZED` and `NOT MATERIALIZED` SHALL NOT
change results. Without them, a CTE used once SHALL run as part of the
query that uses it, and a CTE used more than once SHALL run once, its rows
kept for every reference (as PostgreSQL and DuckDB do); `MATERIALIZED`
SHALL run it once and keep its rows, `NOT MATERIALIZED` SHALL run it for
each reference.

#### Scenario: CTEs referencing earlier ones
- **WHEN** the query `WITH t(x) AS (VALUES (1), (2)), u AS (SELECT x * 10 AS y FROM t) SELECT x, y FROM t, u WHERE y = x * 10 ORDER BY x` is executed
- **THEN** the rows are `(1, 10)`, `(2, 20)` in that order

#### Scenario: Column list renames leading columns
- **WHEN** the query `WITH t AS (SELECT 1 AS x, 2 AS y) SELECT * FROM t AS a(p)` is executed
- **THEN** the result has columns `p`, `y` and the row `(1, 2)`

#### Scenario: Inner WITH hides an outer CTE
- **WHEN** the query `WITH t AS (SELECT 1 AS x) SELECT (SELECT x FROM t) + 1 AS v, x FROM (WITH t AS (SELECT 5 AS x) SELECT x FROM t) AS s` is executed
- **THEN** the single row is `(2, 5)`

#### Scenario: Case-insensitive names and several references
- **WHEN** the queries `WITH T AS (SELECT 1 AS x) SELECT x FROM t` and `WITH t AS (SELECT x FROM (VALUES (1), (2), (3)) AS v(x)) SELECT count(*) FROM t AS a, t AS b` are executed
- **THEN** the first returns `(1)`; the second returns `(9)`

#### Scenario: MATERIALIZED hints do not change results
- **WHEN** the queries `WITH t AS MATERIALIZED (SELECT x FROM (VALUES (1), (2), (3)) AS v(x)) SELECT count(*) FROM t AS a, t AS b` and `WITH t AS NOT MATERIALIZED (SELECT x FROM (VALUES (1), (2), (3)) AS v(x)) SELECT count(*) FROM t AS a, t AS b` are executed
- **THEN** each returns `(9)`

#### Scenario: A CTE over Parquet used twice
- **WHEN** the query `WITH p AS (SELECT * FROM 'testdata/people.parquet') SELECT name FROM p WHERE id IN (SELECT id FROM p WHERE age > 30)` is executed
- **THEN** the single row is `('alice')`

#### Scenario: Unused CTEs
- **WHEN** the queries `WITH c AS (SELECT 1 / 0 AS z) SELECT 1 AS v` and `WITH c AS (SELECT nope) SELECT 1 AS v` are executed
- **THEN** the first returns `(1)`; the second fails with category `binding` and a message containing `nope`

#### Scenario: CTE errors
- **WHEN** the queries `WITH t AS (SELECT 1 AS x), T AS (SELECT 2 AS x) SELECT * FROM t`, `WITH a AS (SELECT * FROM b), b AS (SELECT 1 AS x) SELECT * FROM a`, `WITH t AS (SELECT 1 AS x) SELECT * FROM t AS a(p, q)` and `WITH RECURSIVE t AS (SELECT 1 AS x) SELECT * FROM t` are executed
- **THEN** they fail with category `binding` (message containing `t` and `more than once`), `binding` (message containing `b`), `binding` (message containing `a`) and `syntax` (message containing `RECURSIVE`) respectively

### Requirement: Scalar subqueries
The system SHALL accept a query in parentheses, `(SELECT ...)`, `(VALUES
...)` or `(WITH ...)`, as an expression anywhere an expression is allowed: in the
select list, `WHERE`, join conditions, `GROUP BY`, `HAVING`, `ORDER BY`,
`LIMIT`/`OFFSET`, inside function calls, `CASE` and other subqueries. It
SHALL return one column, otherwise the statement SHALL fail with category
`binding` and a message containing `one column`. Its type SHALL be that
column's type; its value SHALL be the column's value in the subquery's
only row, or NULL when the subquery returns no row. A subquery that
returns more than one row SHALL fail with category `execution`, a message
containing `more than one row` and a hint containing `LIMIT 1` (as
PostgreSQL and DuckDB do; SQLite returns the first row). Every subquery
of a statement (scalar, `IN`, `EXISTS`, quantified) SHALL run at most once
per statement, and only when the first row reaches it: a subquery in a
`CASE` branch that no row takes SHALL NOT run, as `CASE` and `coalesce`
skip other expressions that no row needs (a deliberate deviation from
PostgreSQL and DuckDB, which evaluate such subqueries before the query).

#### Scenario: Scalar subquery in the select list
- **WHEN** the query `SELECT x, (SELECT max(y) FROM (VALUES (3), (7)) AS u(y)) AS m FROM (VALUES (1), (2)) AS t(x) ORDER BY x` is executed
- **THEN** the rows are `(1, 7)`, `(2, 7)` in that order

#### Scenario: Scalar subquery in WHERE and ORDER BY
- **WHEN** the query `SELECT x FROM (VALUES (1), (5), (9)) AS t(x) WHERE x > (SELECT avg(y) FROM (VALUES (2), (4)) AS u(y)) ORDER BY x * (SELECT -1)` is executed
- **THEN** the rows are `9`, `5` in that order

#### Scenario: No row gives NULL
- **WHEN** the query `SELECT (SELECT y FROM (VALUES (1)) AS u(y) WHERE y > 5) IS NULL AS none` is executed
- **THEN** the single value is `true`

#### Scenario: More than one row
- **WHEN** the query `SELECT (SELECT y FROM (VALUES (1), (2)) AS u(y)) AS v` is executed
- **THEN** an error with category `execution` is returned, its message contains `more than one row` and its hint contains `LIMIT 1`

#### Scenario: More than one column
- **WHEN** the query `SELECT (SELECT 1, 2) AS v` is executed
- **THEN** an error with category `binding` is returned and its message contains `one column`

#### Scenario: A subquery runs only when a row needs it
- **WHEN** the queries `SELECT CASE WHEN x > 5 THEN (SELECT 1 / y FROM (VALUES (0)) AS u(y)) ELSE 0 END AS v FROM (VALUES (1), (2)) AS t(x)` and `SELECT CASE WHEN x > 1 THEN (SELECT 1 / y FROM (VALUES (0)) AS u(y)) ELSE 0 END AS v FROM (VALUES (1), (2)) AS t(x)` are executed
- **THEN** the first returns `(0)`, `(0)`; the second fails with category `execution`

#### Scenario: Scalar subquery as LIMIT
- **WHEN** the query `SELECT x FROM (VALUES (1), (2), (3)) AS t(x) ORDER BY x LIMIT (SELECT 2)` is executed
- **THEN** the rows are `1`, `2` in that order

### Requirement: IN and EXISTS subqueries
`x IN (subquery)` SHALL be true when the subquery's single column has a
value equal to `x` as `=` compares them, NULL when it has none but `x` is
NULL or the column contains NULL (and the subquery returns at least one
row), and false otherwise; `x NOT IN (subquery)` SHALL be its negation, so
it is never true when the column contains NULL. Over a subquery without
rows, `IN` SHALL be false and `NOT IN` true, also for a NULL `x`. The
operand and the column SHALL be typed as by `=`: types that `=` cannot
compare SHALL fail with category `type` as for `=`. A subquery with more
than one column SHALL fail with category `binding` and a message
containing `one column`. `EXISTS (subquery)` SHALL be true when the
subquery returns at least one row, whatever its columns and values, and
false otherwise; `NOT EXISTS` its negation. Neither SHALL ever be NULL.

#### Scenario: IN subquery filters rows
- **WHEN** the query `SELECT x FROM (VALUES (1), (2), (NULL)) AS t(x) WHERE x IN (SELECT y FROM (VALUES (2), (3)) AS u(y))` is executed
- **THEN** the single row is `2`

#### Scenario: NULLs in IN and NOT IN
- **WHEN** the query `SELECT x, x IN (SELECT y FROM (VALUES (2), (NULL)) AS u(y)) AS i, x NOT IN (SELECT y FROM (VALUES (2), (NULL)) AS u(y)) AS n FROM (VALUES (1), (2), (NULL)) AS t(x)` is executed
- **THEN** the rows are `(1, NULL, NULL)`, `(2, true, false)`, `(NULL, NULL, NULL)` in any order

#### Scenario: IN over an empty subquery
- **WHEN** the query `SELECT x IN (SELECT y FROM (VALUES (1)) AS u(y) WHERE false) AS a, x NOT IN (SELECT y FROM (VALUES (1)) AS u(y) WHERE false) AS b FROM (VALUES (NULL)) AS t(x)` is executed
- **THEN** the single row is `(false, true)`

#### Scenario: IN subquery over Parquet files
- **WHEN** the queries `SELECT count(*) FROM 'testdata/many_rows.parquet' WHERE n IN (SELECT n * 2 FROM 'testdata/many_rows.parquet')` and `SELECT count(*) FROM 'testdata/many_rows.parquet' WHERE s IN (SELECT s FROM 'testdata/many_rows.parquet' WHERE n < 10)` are executed
- **THEN** they return `(2500)` and `(8)`

#### Scenario: IN subquery types
- **WHEN** the queries `SELECT 2 IN (SELECT y FROM (VALUES (2.0)) AS u(y)) AS v`, `SELECT 1 IN (SELECT y FROM (VALUES ('1')) AS u(y)) AS v` and `SELECT 1 IN (SELECT 1, 2) AS v` are executed
- **THEN** the first returns `(true)`; the second fails with category `type` and a message containing `BIGINT` and `VARCHAR`; the third fails with category `binding` and a message containing `one column`

#### Scenario: EXISTS
- **WHEN** the query `SELECT EXISTS (SELECT 1 WHERE false) AS a, NOT EXISTS (SELECT 1 WHERE false) AS b, EXISTS (SELECT NULL, NULL) AS c` is executed
- **THEN** the single row is `(false, true, true)`

### Requirement: Quantified comparisons
The system SHALL accept `x op ANY (subquery)`, `x op SOME (subquery)` (the
same) and `x op ALL (subquery)` for `op` one of `=`, `<>`, `<`, `<=`, `>`,
`>=`, over a subquery with one column typed as by `op`. `ANY` SHALL be
true when `x op v` is true for some value `v` of the column, false when
it is false for every row (also when there is no row), and NULL otherwise.
`ALL` SHALL be true when `x op v` is true for every row (also when there
is no row), false when it is false for some row, and NULL otherwise. `x =
ANY (subquery)` SHALL equal `x IN (subquery)`, and `x <> ALL (subquery)`
SHALL equal `x NOT IN (subquery)`. A subquery with more than one column
SHALL fail with category `binding` and a message containing `one column`;
`ANY` or `ALL` followed by anything but a parenthesized query SHALL fail
with category `syntax`.

#### Scenario: ANY and ALL
- **WHEN** the query `SELECT 5 > ANY (SELECT y FROM (VALUES (1), (9)) AS u(y)) AS a, 5 > ALL (SELECT y FROM (VALUES (1), (9)) AS u(y)) AS b, 5 > ALL (SELECT y FROM (VALUES (1), (NULL)) AS u(y)) AS c, 5 < SOME (SELECT y FROM (VALUES (1), (NULL)) AS u(y)) AS d, 5 = ALL (SELECT y FROM (VALUES (1)) AS u(y) WHERE false) AS e, 5 = ANY (SELECT y FROM (VALUES (1)) AS u(y) WHERE false) AS f` is executed
- **THEN** the single row is `(true, false, NULL, NULL, true, false)`

#### Scenario: Equality and inequality forms
- **WHEN** the query `SELECT 5 <> ALL (SELECT y FROM (VALUES (1), (2)) AS u(y)) AS a, 2 = ALL (SELECT y FROM (VALUES (2), (2)) AS u(y)) AS b, NULL > ANY (SELECT 1) AS c, 3 <> ANY (SELECT y FROM (VALUES (3), (NULL)) AS u(y)) AS d` is executed
- **THEN** the single row is `(true, true, NULL, NULL)`

#### Scenario: ANY filters rows
- **WHEN** the queries `SELECT x FROM (VALUES (1), (2)) AS t(x) WHERE x = ANY (SELECT y FROM (VALUES (2), (3)) AS u(y))` and `SELECT count(*) FROM 'testdata/many_rows.parquet' WHERE n > ALL (SELECT n FROM 'testdata/many_rows.parquet' WHERE n < 4000)` are executed
- **THEN** the first returns `2`; the second returns `(1000)`

#### Scenario: ANY needs a subquery
- **WHEN** the query `SELECT 1 = ANY (1, 2)` is executed
- **THEN** an error with category `syntax` is returned

### Requirement: Uncorrelated subqueries only
A subquery SHALL see only its own `FROM` (and CTEs), not the columns of
the query around it. A reference to a column that only an enclosing query
has SHALL fail with category `binding`, a message containing `correlated`
and the column as written; correlated subqueries come in a later step.

#### Scenario: Reference to an outer column
- **WHEN** the query `SELECT x FROM (VALUES (1)) AS o(x) WHERE EXISTS (SELECT 1 FROM (VALUES (1)) AS i(y) WHERE i.y = o.x)` is executed
- **THEN** an error with category `binding` is returned and its message contains `correlated` and `o.x`
