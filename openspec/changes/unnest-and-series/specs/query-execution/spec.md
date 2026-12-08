## ADDED Requirements

### Requirement: Table functions
The system SHALL accept the table functions `unnest`, `generate_series`
and `range` as `FROM` items, optionally followed by `WITH ORDINALITY`,
then an optional alias and column list:

- `unnest(l1, ..., ln)` (at least one list) SHALL return one row per
  position up to the longest list's length, with one column per list
  holding its element at that position, NULL past a shorter list's end
  (PostgreSQL zips several lists the same way; DuckDB's `unnest` table
  function takes one list); a NULL or empty list contributes no rows. Its
  columns are named `unnest` and have the element types. An argument that
  is not a list SHALL fail with category `type`; `NULL` is an empty list.
- `generate_series(start, stop [, step])` SHALL return the values from
  `start` to `stop` inclusive, in steps of `step`; `range(start, stop [,
  step])` the same with `stop` excluded. A negative step counts down. With
  one argument, `generate_series(stop)` and `range(stop)` start at 0.
  Integer arguments give `BIGINT` values (step 1 by default); a `DATE` or
  `TIMESTAMP` start and stop give `TIMESTAMP` values and a `TIMESTAMP WITH
  TIME ZONE` start and stop give `TIMESTAMP WITH TIME ZONE` values, which
  need an `INTERVAL` step, added again and again (months and days on the
  calendar, in the session's time zone for `TIMESTAMP WITH TIME ZONE`).
  The column is named after the function. A NULL argument SHALL give no
  rows; a step of 0 SHALL fail with category `execution` and a message
  containing `step`; values past the type's range end the series. Other
  argument types, mixed kinds of start and stop, an `INTERVAL` step for
  integers and timestamps without a step SHALL fail with category `type`
  or `binding`. This follows DuckDB 2.0.1 (tested); PostgreSQL 18 has
  `generate_series` with two or three arguments and no `range`.
- `WITH ORDINALITY` SHALL add a last column `ordinality`, a `BIGINT`
  counting the rows from 1 (per row of the items before it, see below).
  After any other function it SHALL fail with category `binding`.

An alias without a column list SHALL name the column of a function with
one column (`unnest(l) AS u` has the column `u`), as in PostgreSQL and
DuckDB; a column list names the columns in order. The arguments SHALL
be able to reference the columns of the `FROM` items before the function,
as in a `LATERAL` derived table (see "LATERAL derived tables"), without the
keyword: the function then runs for each row of those items, and its rows
are joined to that row in the order the function returns them. Outer
queries SHALL be referenceable as in any subquery. Aggregates and window
functions in the arguments SHALL fail with category `binding`. In an
expression, `generate_series(...)` and `range(...)` SHALL fail with
category `binding` and a hint containing `FROM`.

#### Scenario: Series of integers
- **WHEN** `SELECT * FROM generate_series(1, 3)`, `SELECT * FROM range(1, 3)`, `SELECT * FROM generate_series(3)`, `SELECT * FROM generate_series(10, 1, -4)` and `SELECT count(*), sum(generate_series) FROM generate_series(1, 100000)` are executed
- **THEN** the first returns one column `generate_series` with the rows `1`, `2`, `3`; the second one column `range` with `1`, `2`; the third `0`, `1`, `2`, `3`; the fourth `10`, `6`, `2`; the fifth `(100000, 5000050000)`

#### Scenario: Series of timestamps
- **WHEN** `SELECT * FROM generate_series(DATE '2024-01-01', DATE '2024-01-03', INTERVAL 1 DAY)`, `SELECT * FROM range(TIMESTAMP '2024-01-31', TIMESTAMP '2024-05-01', INTERVAL 1 MONTH)` and, with `SET TimeZone = 'Europe/Berlin'`, `SELECT * FROM generate_series(TIMESTAMPTZ '2024-03-30 00:00+01', TIMESTAMPTZ '2024-04-01 00:00+02', INTERVAL 1 DAY)` are executed
- **THEN** the first returns `2024-01-01 00:00:00`, `2024-01-02 00:00:00`, `2024-01-03 00:00:00` (type `TIMESTAMP`); the second `2024-01-31 00:00:00`, `2024-02-29 00:00:00`, `2024-03-29 00:00:00`, `2024-04-29 00:00:00`; the third `2024-03-30 00:00:00+01`, `2024-03-31 00:00:00+01`, `2024-04-01 00:00:00+02`

#### Scenario: Empty series and errors
- **WHEN** `SELECT count(*) FROM generate_series(1, NULL)`, `SELECT count(*) FROM generate_series(3, 1)`, `SELECT * FROM generate_series(1, 3, 0)`, `SELECT * FROM generate_series(9223372036854775806, 9223372036854775807)`, `SELECT * FROM generate_series(TIMESTAMP '2024-01-01', TIMESTAMP '2024-01-02')`, `SELECT * FROM generate_series(1, 2, INTERVAL 1 DAY)` and `SELECT generate_series(1, 3)` are executed
- **THEN** the first two return `(0)`; the third fails with category `execution` and a message containing `step`; the fourth returns `9223372036854775806`, `9223372036854775807`; the fifth fails with category `binding` and a message containing `step`; the sixth fails with category `type` and a message containing `INTERVAL`; the seventh fails with category `binding` and a hint containing `FROM`

#### Scenario: unnest in FROM
- **WHEN** `SELECT * FROM unnest([1, 2, NULL])`, `SELECT * FROM unnest([1, 2], ['a'])`, `SELECT u FROM unnest(['x', 'y']) AS u WHERE u > 'x'` and `SELECT count(*) FROM unnest(NULL)` are executed
- **THEN** the first returns one column `unnest` with `1`, `2`, `NULL` in that order; the second `(1, 'a')`, `(2, NULL)` in that order; the third `('y')`; the fourth `(0)`

#### Scenario: WITH ORDINALITY
- **WHEN** `SELECT * FROM unnest(['a', 'b']) WITH ORDINALITY` and `SELECT * FROM generate_series(1, 10, 4) WITH ORDINALITY AS t(v, i)` are executed
- **THEN** the first returns the columns `unnest`, `ordinality` with `('a', 1)`, `('b', 2)`; the second the columns `v`, `i` with `(1, 1)`, `(5, 2)`, `(9, 3)`

#### Scenario: Arguments from the items before
- **WHEN** `SELECT x, e FROM (VALUES (1, [1, 2, 3]), (2, []), (3, [4, 5])) AS t(x, l), unnest(l) AS u(e)`, `SELECT x, y FROM generate_series(1, 3) AS a(x), generate_series(1, x) AS b(y) ORDER BY x, y` and `SELECT v, i FROM (VALUES ([10, 20])) AS t(l), LATERAL unnest(l) WITH ORDINALITY AS u(v, i)` are executed
- **THEN** the first returns `(1, 1)`, `(1, 2)`, `(1, 3)`, `(3, 4)`, `(3, 5)` in that order; the second `(1, 1)`, `(2, 1)`, `(2, 2)`, `(3, 1)`, `(3, 2)`, `(3, 3)` in that order; the third `(10, 1)`, `(20, 2)` in that order

#### Scenario: unnest in a correlated subquery
- **WHEN** `SELECT x, (SELECT sum(e) FROM unnest(t.l) AS u(e)) AS s FROM (VALUES (1, [1, 2]), (2, [5]), (3, [])) AS t(x, l) ORDER BY x` is executed
- **THEN** the rows are `(1, 3)`, `(2, 5)`, `(3, NULL)` in that order

#### Scenario: unnest over a Parquet list column
- **WHEN** `SELECT n, e FROM 'testdata/lists.parquet' AS f, unnest(f.i) WITH ORDINALITY AS u(e, k) ORDER BY n, k` is executed
- **THEN** the rows are `(1, 1)`, `(1, 2)`, `(1, 3)`, `(4, NULL)`, `(4, -5)` in that order

#### Scenario: Wrong arguments
- **WHEN** `SELECT * FROM unnest(1)`, `SELECT * FROM unnest()`, `SELECT * FROM generate_series('a', 2)`, `SELECT * FROM generate_series(1.5, 3)` and `SELECT * FROM read_parquet('testdata/people.parquet') WITH ORDINALITY` are executed
- **THEN** the first fails with category `type` and a message containing `list`; the second with category `binding`; the third and fourth with category `type`; the fifth with category `binding` and a message containing `ORDINALITY`

### Requirement: unnest in the select list
`unnest(l)` with one list argument SHALL be allowed in the select list of
a `SELECT`, also inside an expression (`unnest(l) + 1`). Each row of the
level (after `WHERE`, grouping, `HAVING`, window functions and `QUALIFY`)
SHALL be repeated once per element of its longest list among the level's
`unnest` calls, each call giving its list's element at that position, NULL
past its list's end; a row whose lists are all NULL or empty SHALL give no
rows. The other select-list expressions SHALL have the row's values in
every repeated row. `DISTINCT`, `ORDER BY`, `LIMIT` and `OFFSET` SHALL
apply to the repeated rows; `ORDER BY` may name an `unnest` item by alias
or position. The result type is the element type; the column name is the
call's text. This follows DuckDB 2.0.1 and PostgreSQL 18 (tested for
DuckDB; PostgreSQL's set-returning functions in a select list work the
same way since version 10, from documentation).

`unnest` SHALL fail with category `binding` and a message containing
`unnest` in `WHERE`, `GROUP BY`, `HAVING`, `QUALIFY`, `ORDER BY`
expressions, join conditions, `VALUES`, inside an aggregate's or window
function's arguments, inside another `unnest`, and outside a select list
in general; an argument that is not a list SHALL fail with category `type`.

#### Scenario: Several lists side by side
- **WHEN** `SELECT unnest([1, 2]) AS a, unnest(['x', 'y', 'z']) AS b, 7 AS c` is executed
- **THEN** the rows are `(1, 'x', 7)`, `(2, 'y', 7)`, `(NULL, 'z', 7)` in that order

#### Scenario: Rows repeated, empty lists dropped
- **WHEN** `SELECT x, unnest(l) + 1 AS e FROM (VALUES (1, [1, 2]), (2, []), (3, NULL)) AS t(x, l)` is executed
- **THEN** the rows are `(1, 2)`, `(1, 3)` in that order

#### Scenario: After grouping, with ORDER BY and DISTINCT
- **WHEN** `SELECT g, unnest(array_agg(x ORDER BY x)) AS e FROM (VALUES (1, 2), (1, 1), (2, 5)) AS t(g, x) GROUP BY g ORDER BY g, e`, `SELECT DISTINCT unnest([3, 1, 3]) AS u ORDER BY u` and `SELECT unnest([3, 1, 2]) AS u ORDER BY 1 LIMIT 2` are executed
- **THEN** the first returns `(1, 1)`, `(1, 2)`, `(2, 5)` in that order; the second `(1)`, `(3)`; the third `(1)`, `(2)`

#### Scenario: With window functions and in a correlated subquery
- **WHEN** `SELECT n, unnest(i) AS e, row_number() OVER (ORDER BY n) AS r FROM 'testdata/lists.parquet' ORDER BY n, e` and `SELECT x, (SELECT max(u) FROM (SELECT unnest(t.l) AS u) AS s) AS m FROM (VALUES (1, [1, 7]), (2, [5])) AS t(x, l) ORDER BY x` are executed
- **THEN** the first returns `(1, 1, 1)`, `(1, 2, 1)`, `(1, 3, 1)`, `(4, -5, 4)`, `(4, NULL, 4)` in that order; the second `(1, 7)`, `(2, 5)` in that order

#### Scenario: unnest where it is not allowed
- **WHEN** `SELECT 1 WHERE unnest([1]) = 1`, `SELECT count(unnest([1, 2]))`, `SELECT unnest(unnest([[1], [2]]))`, `SELECT unnest([1]) AS u GROUP BY u`, `SELECT 1 ORDER BY unnest([1])` and `SELECT unnest(1)` are executed
- **THEN** the first five fail with category `binding` and a message containing `unnest`; the last with category `type`

## MODIFIED Requirements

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
NULL in the rows it does not match. A `LATERAL` derived table with no
`FROM` item before it SHALL behave as one without `LATERAL`: it may
reference queries further out, as any derived table may. `LATERAL` SHALL
also be accepted before a table function call (`LATERAL unnest(l)`),
which is lateral anyway (see "Table functions"). `LATERAL` before anything
else but a parenthesized query SHALL fail with category `syntax`.
`LATERAL` SHALL be a keyword only at the start of a `FROM` item before
`(`, before a quoted path, or before a name followed by `(`; elsewhere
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

#### Scenario: LATERAL as the first item of a subquery
- **WHEN** the query `SELECT x, (SELECT sum(y) FROM LATERAL (SELECT t.x * 2 AS y) AS s) AS s FROM (VALUES (1), (2)) AS t(x) ORDER BY x` is executed
- **THEN** the rows are `(1, 2)`, `(2, 4)` in that order
