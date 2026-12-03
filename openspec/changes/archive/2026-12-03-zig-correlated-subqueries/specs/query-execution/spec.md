## MODIFIED Requirements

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
PostgreSQL and DuckDB do; SQLite returns the first row). Every
uncorrelated subquery of a statement (scalar, `IN`, `EXISTS`, quantified)
SHALL run at most once per statement, and only when the first row reaches
it; a correlated subquery (see "Correlated subqueries") SHALL be evaluated
only for the outer values of the rows that reach it. A subquery in a
`CASE` branch that no row takes SHALL NOT run, as `CASE` and `coalesce`
skip other expressions that no row needs (a deliberate deviation from
PostgreSQL and DuckDB for uncorrelated subqueries, which they evaluate
before the query).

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

## ADDED Requirements

### Requirement: Correlated subqueries
A scalar, `IN`, `EXISTS` or quantified subquery SHALL be able to reference
columns of the queries around it (outer references), in any clause of the
subquery but `LIMIT` and `OFFSET`, and from any depth of nesting, including
from a derived table, a `VALUES` list or a CTE body inside the subquery.
A name SHALL be resolved in the innermost query that has it: the
subquery's own columns first, then each query around it from the inside
out. `t.*` for a table `t` of a query around it SHALL stand for `t`'s
columns as outer references, and an outer reference in a select list
SHALL be named after its column, as a column of the query's own `FROM` is
(PostgreSQL and DuckDB do both). For each row of the outer query that reaches the subquery, its result
SHALL be the result of the subquery with the outer references replaced by
that row's values; all rules of uncorrelated subqueries (NULLs, `more than
one row`, `one column`, types) SHALL apply per row. In particular a
`count(*)` over no matching rows SHALL be `0`, and a row whose outer value
is NULL SHALL see the subquery as for any other value (a comparison `k =
NULL` matches nothing). A correlated subquery SHALL be evaluated only for
the outer values of the rows that reach it, so a `CASE` branch that a row
does not take SHALL NOT evaluate it for that row's values (PostgreSQL
does the same; DuckDB evaluates it for all outer values first and can fail
where PostgreSQL does not). Correlated subqueries SHALL be executed
without running the subquery once per row (by decorrelation into joins
and aggregations). In a grouped query, an outer reference SHALL name a
`GROUP BY` key of that query (or be inside an outer aggregate, see "Outer
aggregates"); any other column SHALL fail with category `binding` and a
message containing `ungrouped` and the column. An outer reference in
`LIMIT` or `OFFSET` SHALL fail with category `binding` and a message
containing `LIMIT` or `OFFSET` (as DuckDB does; PostgreSQL accepts it).

#### Scenario: Correlated EXISTS and NOT EXISTS
- **WHEN** the queries `SELECT x FROM (VALUES (1), (2), (3)) AS o(x) WHERE EXISTS (SELECT 1 FROM (VALUES (1), (3), (3)) AS i(y) WHERE i.y = o.x) ORDER BY x` and `SELECT x FROM (VALUES (1), (2), (3)) AS o(x) WHERE NOT EXISTS (SELECT 1 FROM (VALUES (1), (3), (3)) AS i(y) WHERE i.y = o.x)` are executed
- **THEN** the first returns `1`, `3` in that order; the second returns `2`

#### Scenario: Correlated aggregates and the count bug
- **WHEN** the query `SELECT x, (SELECT count(*) FROM (VALUES (1), (1), (3)) AS i(k) WHERE k = x) AS c, (SELECT sum(k) FROM (VALUES (1), (1), (3)) AS i(k) WHERE k = x) AS s FROM (VALUES (1), (2), (NULL)) AS o(x) ORDER BY x` is executed
- **THEN** the rows are `(1, 2, 2)`, `(2, 0, NULL)`, `(NULL, 0, NULL)` in that order

#### Scenario: ORDER BY and LIMIT per outer row
- **WHEN** the query `SELECT x, (SELECT y FROM (VALUES (1, 5), (1, 7), (2, 9)) AS i(k, y) WHERE i.k = o.x ORDER BY y DESC LIMIT 1) AS top FROM (VALUES (1), (2), (3)) AS o(x) ORDER BY x` is executed
- **THEN** the rows are `(1, 7)`, `(2, 9)`, `(3, NULL)` in that order

#### Scenario: More than one row for one outer row
- **WHEN** the queries `SELECT x, (SELECT y FROM (VALUES (1, 5), (1, 7)) AS i(k, y) WHERE i.k = o.x) AS v FROM (VALUES (2), (1)) AS o(x)` and `SELECT x, (SELECT y FROM (VALUES (1, 5), (1, 7)) AS i(k, y) WHERE i.k = o.x) AS v FROM (VALUES (2), (3)) AS o(x) ORDER BY x` are executed
- **THEN** the first fails with category `execution` and a message containing `more than one row`; the second returns `(2, NULL)`, `(3, NULL)` in that order

#### Scenario: Correlated IN and NOT IN with NULLs
- **WHEN** the query `SELECT x, x IN (SELECT y FROM (VALUES (1, 1), (2, NULL), (3, 3)) AS i(k, y) WHERE k = x) AS i, x NOT IN (SELECT y FROM (VALUES (1, 1), (2, NULL), (3, 3)) AS i(k, y) WHERE k = x) AS n FROM (VALUES (1), (2), (3), (4)) AS o(x) ORDER BY x` is executed
- **THEN** the rows are `(1, true, false)`, `(2, NULL, NULL)`, `(3, true, false)`, `(4, false, true)` in that order

#### Scenario: Correlated ANY and ALL
- **WHEN** the query `SELECT x, x * 2 > ALL (SELECT y FROM (VALUES (1, 1), (1, 2), (2, 5)) AS i(k, y) WHERE k = x) AS a, x * 2 > ANY (SELECT y FROM (VALUES (1, 1), (1, 2), (2, 5)) AS i(k, y) WHERE k = x) AS b FROM (VALUES (1), (2), (3)) AS o(x) ORDER BY x` is executed
- **THEN** the rows are `(1, false, true)`, `(2, false, false)`, `(3, true, false)` in that order

#### Scenario: Correlation by other comparisons
- **WHEN** the query `SELECT x, (SELECT count(*) FROM (VALUES (1), (2), (3)) AS i(y) WHERE y < o.x) AS c FROM (VALUES (1), (3), (NULL)) AS o(x) ORDER BY x` is executed
- **THEN** the rows are `(1, 0)`, `(3, 2)`, `(NULL, 0)` in that order

#### Scenario: Outer references across levels and in VALUES
- **WHEN** the queries `SELECT x, (SELECT (SELECT o.x * 100 + i.y) FROM (VALUES (1)) AS i(y)) AS v FROM (VALUES (1), (2)) AS o(x) ORDER BY x` and `SELECT x, (SELECT max(v) FROM (VALUES (o.x), (o.x + 1)) AS t(v)) AS m FROM (VALUES (1), (5)) AS o(x) ORDER BY x` are executed
- **THEN** the first returns `(1, 101)`, `(2, 201)` in that order; the second returns `(1, 2)`, `(5, 6)` in that order

#### Scenario: Correlated subqueries in other clauses
- **WHEN** the queries `SELECT x FROM (VALUES (1), (2), (3)) AS o(x) ORDER BY (SELECT -o.x)`, `SELECT g FROM (VALUES (1, 1), (1, 2), (2, 3)) AS o(g, x) GROUP BY g HAVING (SELECT g * 10) > 15` and `SELECT a.x, b.y FROM (VALUES (1), (2)) AS a(x) JOIN (VALUES (1), (2), (3)) AS b(y) ON b.y = (SELECT max(v) FROM (VALUES (1), (2), (3)) AS t(v) WHERE v <= a.x + 1) ORDER BY a.x` are executed
- **THEN** the first returns `3`, `2`, `1` in that order; the second returns `2`; the third returns `(1, 2)`, `(2, 3)` in that order

#### Scenario: Correlated CTE
- **WHEN** the query `SELECT x, (WITH c AS MATERIALIZED (SELECT o.x * 2 AS d) SELECT d + (SELECT d FROM c) FROM c) AS v FROM (VALUES (1), (2)) AS o(x) ORDER BY x` is executed
- **THEN** the rows are `(1, 4)`, `(2, 8)` in that order

#### Scenario: Outer columns through t.* and their names
- **WHEN** the queries `SELECT (SELECT max(t.x) FROM (SELECT o.*) AS t) AS m FROM (VALUES (1, 'a'), (2, 'b')) AS o(x, y) ORDER BY m` and `SELECT (SELECT t.x FROM (SELECT o.x) AS t) AS v FROM (VALUES (5)) AS o(x)` are executed
- **THEN** the first returns `1`, `2` in that order; the second returns `5`

#### Scenario: Inner names win
- **WHEN** the query `SELECT x, (SELECT x FROM (VALUES (5)) AS i(x)) AS v FROM (VALUES (1)) AS o(x)` is executed
- **THEN** the single row is `(1, 5)`

#### Scenario: Evaluated only for rows that reach it
- **WHEN** the query `SELECT x, CASE WHEN x <> 'a' THEN (SELECT CAST(o.x AS INT)) END AS v FROM (VALUES ('a'), ('2')) AS o(x) ORDER BY x` is executed
- **THEN** the rows are `('2', 2)`, `('a', NULL)` in that order

#### Scenario: Correlated subqueries over Parquet files
- **WHEN** the queries `SELECT count(*) FROM 'testdata/many_rows.parquet' AS a WHERE EXISTS (SELECT 1 FROM 'testdata/many_rows.parquet' AS b WHERE b.n = a.n * 2)`, `SELECT count(*) FROM 'testdata/many_rows.parquet' AS a WHERE a.n > (SELECT avg(b.n) FROM 'testdata/many_rows.parquet' AS b WHERE b.n % 10 = a.n % 10)` and `SELECT count(*) FROM 'testdata/many_rows.parquet' AS a WHERE (SELECT count(*) FROM 'testdata/many_rows.parquet' AS b WHERE b.n < a.n) = a.n` are executed
- **THEN** they return `(2500)`, `(2500)` and `(5000)`

#### Scenario: Ungrouped outer column
- **WHEN** the query `SELECT g, (SELECT x) FROM (VALUES (1, 1), (1, 2), (2, 3)) AS o(g, x) GROUP BY g` is executed
- **THEN** an error with category `binding` is returned and its message contains `ungrouped` and `x`

#### Scenario: Outer reference in LIMIT
- **WHEN** the query `SELECT x, (SELECT count(*) FROM (SELECT 1 FROM (VALUES (1), (2), (3)) AS i(k) LIMIT o.x) AS s) FROM (VALUES (1), (2)) AS o(x)` is executed
- **THEN** an error with category `binding` is returned and its message contains `LIMIT`

### Requirement: Outer aggregates
The system SHALL compute an aggregate call inside a subquery in an outer
query when its arguments reference columns of queries around the
subquery and no column of the subquery's own `FROM` (as the SQL standard,
PostgreSQL and DuckDB say): it SHALL belong to the innermost outer query
it references, be computed over that query's rows or groups, make that
query a grouped query, and be a constant within the subquery. `count(*)`,
an aggregate that references any column of the subquery's own `FROM`,
and an aggregate whose arguments contain a subquery SHALL belong to the
subquery (the last is a simplification of the standard). An outer
aggregate SHALL follow the rules for aggregates of the query it belongs
to: where that query does not allow aggregates (`WHERE`, `JOIN`
conditions, `GROUP BY`), it SHALL fail with category `binding` and a
message containing `aggregate` and the clause.

#### Scenario: Aggregate of an outer column
- **WHEN** the query `SELECT (SELECT sum(o.x)) AS s FROM (VALUES (10), (20)) AS o(x)` is executed
- **THEN** the single row is `(30)`

#### Scenario: Outer aggregate per group
- **WHEN** the query `SELECT o.g, (SELECT sum(o.x) + count(*) FROM (VALUES (1), (2), (3)) AS i(y)) AS s FROM (VALUES (1, 10), (1, 20), (2, 5)) AS o(g, x) GROUP BY o.g ORDER BY o.g` is executed
- **THEN** the rows are `(1, 33)`, `(2, 8)` in that order

#### Scenario: Mixed arguments belong to the subquery
- **WHEN** the query `SELECT (SELECT sum(o.x + y) FROM (VALUES (1), (2)) AS i(y)) AS s FROM (VALUES (10)) AS o(x)` is executed
- **THEN** the single row is `(23)`

#### Scenario: Outer aggregate in WHERE
- **WHEN** the query `SELECT x FROM (VALUES (1)) AS o(x) WHERE (SELECT sum(o.x)) > 0` is executed
- **THEN** an error with category `binding` is returned and its message contains `aggregate` and `WHERE`

### Requirement: LATERAL derived tables
The system SHALL accept `LATERAL` before a derived table in `FROM`
(`LATERAL (query) [AS] alias [(columns)]`). A `LATERAL` derived table
SHALL be able to reference the columns of the `FROM` items before it in
the same `FROM`: those before a comma, and the left side of the join it is
the right side of. Its rows SHALL be computed for each row of those items,
with the references replaced by that row's values, and joined to that row:
a comma, `CROSS JOIN` or `[INNER] JOIN ... ON` keeps the pairs (and the
condition), a `LEFT JOIN ... ON` also keeps a left row without any pair,
NULL-extended. A `LATERAL` derived table SHALL follow the rules of
correlated subqueries (evaluation without per-row runs, aggregates over no
rows, no outer references in `LIMIT`/`OFFSET`). A derived table without
`LATERAL` that references an earlier item of its `FROM` SHALL fail with
category `binding`, a message containing the referenced table and a hint
containing `LATERAL` (as PostgreSQL, MySQL and Snowflake do; DuckDB also
accepts it without the keyword). A `LATERAL` derived table that is the
right side of a `RIGHT` or `FULL` join SHALL NOT reference any other item:
it SHALL fail with category `binding` and a message containing `LATERAL`.
PostgreSQL and DuckDB refuse references to that join's left side in the
same way; they accept references to items before a comma there, which
this engine refuses (as it refuses such references from the conditions of
`RIGHT` and `FULL` joins, see "Comma joins"). A referenced item on the
NULL-supplying side of an earlier outer join is fine: its values are
NULL in the rows it does not match. `LATERAL` before anything but a
parenthesized query SHALL fail with category `syntax`. `LATERAL` SHALL be
a keyword only at the start of a `FROM` item before `(`; elsewhere
`lateral` SHALL remain usable as a name (PostgreSQL and DuckDB reserve it).

#### Scenario: LATERAL after a comma
- **WHEN** the query `SELECT o.x, l.z FROM (VALUES (1), (2)) AS o(x), LATERAL (SELECT o.x * 10 AS z) AS l ORDER BY o.x` is executed
- **THEN** the rows are `(1, 10)`, `(2, 20)` in that order

#### Scenario: Several rows per outer row
- **WHEN** the query `SELECT o.x, l.z FROM (VALUES (1), (2)) AS o(x) CROSS JOIN LATERAL (SELECT o.x + y AS z FROM (VALUES (1), (2)) AS i(y)) AS l ORDER BY o.x, l.z` is executed
- **THEN** the rows are `(1, 2)`, `(1, 3)`, `(2, 3)`, `(2, 4)` in that order

#### Scenario: LEFT and INNER JOIN LATERAL
- **WHEN** the queries `SELECT o.x, l.z FROM (VALUES (1), (2)) AS o(x) LEFT JOIN LATERAL (SELECT o.x * 10 AS z WHERE o.x > 1) AS l ON true ORDER BY o.x` and `SELECT o.x, l.z FROM (VALUES (1), (2)) AS o(x) JOIN LATERAL (SELECT o.x * 10 AS z) AS l ON l.z > 10` are executed
- **THEN** the first returns `(1, NULL)`, `(2, 20)` in that order; the second returns `(2, 20)`

#### Scenario: Aggregate in a LATERAL derived table
- **WHEN** the query `SELECT o.x, l.c FROM (VALUES (1), (2)) AS o(x), LATERAL (SELECT count(*) AS c FROM (VALUES (1), (1)) AS i(k) WHERE k = o.x) AS l ORDER BY o.x` is executed
- **THEN** the rows are `(1, 2)`, `(2, 0)` in that order

#### Scenario: LATERAL over Parquet files
- **WHEN** the query `SELECT count(*), sum(c) FROM 'testdata/many_rows.parquet' AS a, LATERAL (SELECT count(*) AS c FROM 'testdata/many_rows.parquet' AS b WHERE b.n % 100 = a.n % 100 AND b.s IS NULL) AS l` is executed
- **THEN** the single row is `(5000, 35750)`

#### Scenario: Reference without LATERAL
- **WHEN** the query `SELECT o.x, l.z FROM (VALUES (1), (2)) AS o(x), (SELECT o.x * 10 AS z) AS l` is executed
- **THEN** an error with category `binding` is returned, its message contains `o` and its hint contains `LATERAL`

#### Scenario: LATERAL across a right join
- **WHEN** the queries `SELECT o.x, l.z FROM (VALUES (1), (2)) AS o(x) RIGHT JOIN LATERAL (SELECT o.x * 10 AS z) AS l ON true` and `SELECT * FROM (VALUES (1)) AS a(x), (VALUES (2)) AS b(y) FULL JOIN LATERAL (SELECT a.x AS z) AS l ON true` are executed
- **THEN** both fail with category `binding` and a message containing `LATERAL`

#### Scenario: Reference to a NULL-supplying side
- **WHEN** the query `SELECT * FROM (VALUES (1)) AS a(x) LEFT JOIN (VALUES (2)) AS b(y) ON false CROSS JOIN LATERAL (SELECT b.y AS z) AS l` is executed
- **THEN** the single row is `(1, NULL, NULL)`

#### Scenario: LATERAL needs a subquery
- **WHEN** the query `SELECT * FROM (VALUES (1)) AS o(x), LATERAL 'testdata/people.parquet'` is executed
- **THEN** an error with category `syntax` is returned

#### Scenario: lateral as a name
- **WHEN** the query `SELECT lateral.lateral FROM (VALUES (1)) AS lateral(lateral)` is executed
- **THEN** the single value is `1`

## REMOVED Requirements

### Requirement: Uncorrelated subqueries only
**Reason**: Step 4.4.2 implements correlated subqueries; outer references are no longer an error.
**Migration**: None needed: queries that failed with "correlated subqueries are not supported yet" now run (see "Correlated subqueries").
