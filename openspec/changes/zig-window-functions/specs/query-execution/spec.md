## ADDED Requirements

### Requirement: Window functions
The system SHALL treat a call followed by `OVER (...)` as a window function
call, for window functions and for aggregate functions (built-in or from an
extension):

```
f(args) OVER ( [PARTITION BY expr, ...] [ORDER BY key [ASC | DESC] [NULLS FIRST | NULLS LAST], ...] )
```

For every row it SHALL compute `f` over the row's partition: the rows
whose `PARTITION BY` values are all not distinct from the row's (NULL
equals NULL, NaN equals NaN, -0.0 equals 0.0, as in `GROUP BY`). Without
`PARTITION BY`, all rows form one partition. The window's `ORDER BY`
SHALL order the rows within the partition as the query's `ORDER BY` orders
rows (see "ORDER BY"): `ASC` by default, NULLs after all values in both
directions unless `NULLS FIRST` is given. PostgreSQL puts NULLs first for
`DESC`, and DuckDB does what scratchdb does. Rows of a partition that are
equal in every window `ORDER BY` key SHALL be peers. Without a window
`ORDER BY`, all rows of the partition are peers.

The window functions are `row_number`, `rank`, `dense_rank` (see "Ranking
window functions") and `lag`, `lead` (see "lag and lead"). Aggregates are
described in "Aggregate window functions". Function names SHALL match
case-insensitively.

Window function calls SHALL be allowed only in the select list and in the
query's `ORDER BY` of a `SELECT` (see "Misplaced window functions"). They
SHALL be computed over the rows that remain after `WHERE`, or, in a
grouped query, over the groups that remain after `HAVING` (see "Window
functions in grouped queries"). `SELECT DISTINCT`, `ORDER BY`, `LIMIT` and
`OFFSET` SHALL apply to the rows with their window results. A query over
no rows SHALL return no rows.

In `PARTITION BY` and the window's `ORDER BY`:
- an expression SHALL be over the input columns, as a `GROUP BY` key is;
- a bare name SHALL be the input column of that name if there is one,
  otherwise the select-list expression with that alias, as in `GROUP BY`.
  PostgreSQL refuses aliases there, and DuckDB accepts them (tested);
- an integer literal SHALL be a constant, not a position, as in
  PostgreSQL and DuckDB (tested). A constant key has the same value in
  every row.

The order in which a query returns its rows without an `ORDER BY` of its
own SHALL be unspecified, also when it has window functions. A window
function call is named after its text like any other expression (see
"Result column names").

`OVER` SHALL be a reserved word: `SELECT 1 over` fails with category
`syntax`, as in PostgreSQL and DuckDB (tested). The quoted name `"over"`
remains a valid name.

#### Scenario: CTE with window function
- **WHEN** the query `WITH t(x) AS (VALUES (1), (2), (3)) SELECT x, SUM(x) OVER (ORDER BY x) AS running FROM t ORDER BY x` is executed
- **THEN** the result rows are `(1, 1)`, `(2, 3)`, `(3, 6)` in that order

#### Scenario: Partitions, with NULL as one partition
- **WHEN** `SELECT g, x, sum(x) OVER (PARTITION BY g) AS s FROM (VALUES ('a', 1), ('a', 2), ('b', 5), (NULL, 7), (NULL, 8)) AS t(g, x) ORDER BY g, x` is executed
- **THEN** the rows are `('a', 1, 3)`, `('a', 2, 3)`, `('b', 5, 5)`, `(NULL, 7, 15)`, `(NULL, 8, 15)` in that order

#### Scenario: An empty window is one partition
- **WHEN** `SELECT x, count(*) OVER () AS n, sum(x) OVER () AS s FROM (VALUES (1), (2), (NULL)) AS t(x) ORDER BY x` is executed
- **THEN** the rows are `(1, 3, 3)`, `(2, 3, 3)`, `(NULL, 3, 3)` in that order

#### Scenario: Peers share the running value
- **WHEN** `SELECT x, sum(x) OVER (ORDER BY x) AS s FROM (VALUES (1), (2), (2), (3)) AS t(x) ORDER BY x` is executed
- **THEN** the rows are `(1, 1)`, `(2, 5)`, `(2, 5)`, `(3, 8)` in that order

#### Scenario: Direction and NULL placement of the window order
- **WHEN** `SELECT x, row_number() OVER (ORDER BY x DESC) AS a, row_number() OVER (ORDER BY x NULLS FIRST) AS b FROM (VALUES (1), (NULL), (2)) AS t(x) ORDER BY x` is executed
- **THEN** the rows are `(1, 2, 2)`, `(2, 1, 3)`, `(NULL, 3, 1)` in that order

#### Scenario: Aliases, input columns and constants in OVER
- **WHEN** `SELECT x % 2 AS p, sum(x) OVER (PARTITION BY p) AS s FROM (VALUES (1), (2), (3)) AS t(x) ORDER BY x`, `SELECT -x AS x, row_number() OVER (ORDER BY x) AS rn FROM (VALUES (1), (2)) AS t(x) ORDER BY rn` and `SELECT x, sum(x) OVER (ORDER BY 1) AS s FROM (VALUES (1), (2)) AS t(x) ORDER BY x` are executed
- **THEN** the first returns `(1, 4)`, `(0, 2)`, `(1, 4)`; the second `(-1, 1)`, `(-2, 2)` (the input column `x` wins over the alias); the third `(1, 3)`, `(2, 3)` (the constant makes all rows peers), each in that order

#### Scenario: WHERE before, DISTINCT, ORDER BY and LIMIT after
- **WHEN** `SELECT x, row_number() OVER (ORDER BY x) AS rn FROM (VALUES (1), (2), (3), (4)) AS t(x) WHERE x > 1 ORDER BY rn DESC LIMIT 2`, `SELECT DISTINCT count(*) OVER (PARTITION BY g) AS n FROM (VALUES ('a'), ('a'), ('b')) AS t(g) ORDER BY n` and `SELECT x FROM (VALUES (3), (1), (2)) AS t(x) ORDER BY row_number() OVER (ORDER BY x DESC)` are executed
- **THEN** the first returns `(4, 3)`, `(3, 2)`; the second `(1)`, `(2)`; the third `(3)`, `(2)`, `(1)`, each in that order

#### Scenario: Top rows per group in a derived table
- **WHEN** `SELECT g, x FROM (SELECT g, x, row_number() OVER (PARTITION BY g ORDER BY x DESC) AS rn FROM (VALUES ('a', 1), ('a', 3), ('a', 2), ('b', 5)) AS t(g, x)) AS s WHERE rn <= 2 ORDER BY g, x` is executed
- **THEN** the rows are `('a', 2)`, `('a', 3)`, `('b', 5)` in that order

#### Scenario: Several windows and their column names
- **WHEN** `SELECT x, row_number() OVER (ORDER BY x), row_number() OVER (ORDER BY x DESC) FROM (VALUES (1), (2)) AS t(x) ORDER BY x` is executed
- **THEN** the columns are named `x`, `row_number() OVER (ORDER BY x)`, `row_number() OVER (ORDER BY x DESC)` and the rows are `(1, 1, 2)`, `(2, 2, 1)` in that order

#### Scenario: No rows
- **WHEN** `SELECT x, row_number() OVER (ORDER BY x) AS rn FROM (VALUES (1)) AS t(x) WHERE x > 5` and `SELECT count(*) OVER () AS n FROM (VALUES (1)) AS t(x) WHERE x > 5` are executed
- **THEN** each returns zero rows, the first with the columns `x` and `rn`

#### Scenario: Windows over a Parquet file
- **WHEN** `SELECT name, rank() OVER (ORDER BY age DESC) AS r FROM 'testdata/people.parquet' ORDER BY name` is executed
- **THEN** the rows are `('alice', 1)`, `('bob', 3)`, `('carol', 2)` in that order

#### Scenario: Windows across batches
- **WHEN** over `testdata/many_rows.parquet` (5,000 rows, `n` from 0 to 4999, `s` with 4,285 distinct strings and 715 NULLs), `SELECT count(*) FROM (SELECT n, row_number() OVER (ORDER BY n DESC) AS rn FROM 'testdata/many_rows.parquet') AS t WHERE rn = 5000 - n`, `SELECT min(c), max(c) FROM (SELECT count(*) OVER (PARTITION BY n % 7) AS c FROM 'testdata/many_rows.parquet') AS t`, `SELECT n, sum(n) OVER (ORDER BY n) FROM 'testdata/many_rows.parquet' ORDER BY n DESC LIMIT 1`, `SELECT count(*) FROM (SELECT n, lag(n) OVER (ORDER BY n) AS p, lead(n, 2048) OVER (ORDER BY n) AS q FROM 'testdata/many_rows.parquet') AS t WHERE p = n - 1 AND q = n + 2048` and `SELECT max(d) FROM (SELECT dense_rank() OVER (ORDER BY s) AS d FROM 'testdata/many_rows.parquet') AS t` are executed
- **THEN** they return `(5000)`, `(714, 715)`, `(4999, 12497500)`, `(2951)`, and `4286` as the largest `dense_rank` (the NULLs rank last)

#### Scenario: OVER is reserved
- **WHEN** `SELECT 1 over` and `SELECT 1 AS "over"` are executed
- **THEN** the first fails with category `syntax`; the second returns one column named `over` with the value `1`

### Requirement: Ranking window functions
`row_number()`, `rank()` and `dense_rank()` SHALL take no arguments and
SHALL return `BIGINT`:
- `row_number()`: the row's position in its partition in the window
  order, from 1. Peers get distinct numbers in an unspecified order;
- `rank()`: 1 plus the number of rows of the partition that come before
  the row's peers (so ranks have gaps after ties);
- `dense_rank()`: 1 plus the number of distinct peer groups that come
  before the row's peers (no gaps).

Without a window `ORDER BY`, `rank()` and `dense_rank()` SHALL be 1 for
every row, and `row_number()` numbers the rows in an unspecified order.
A call with arguments, with `*`, or with `DISTINCT` or `ALL` SHALL fail
with category `binding` and a message containing the function name. A call
without `OVER` SHALL fail with category `binding` and a message containing
the function name and `OVER`.

#### Scenario: Ranks with ties, NULLs and partitions
- **WHEN** `SELECT g, x, row_number() OVER (PARTITION BY g ORDER BY x) AS rn, rank() OVER (PARTITION BY g ORDER BY x) AS r, dense_rank() OVER (PARTITION BY g ORDER BY x) AS dr FROM (VALUES ('a', 1), ('a', 2), ('a', 2), ('a', NULL), ('b', 5), (NULL, 7), (NULL, 8)) AS t(g, x) ORDER BY g, x, rn` is executed
- **THEN** the rows are `('a', 1, 1, 1, 1)`, `('a', 2, 2, 2, 2)`, `('a', 2, 3, 2, 2)`, `('a', NULL, 4, 4, 3)`, `('b', 5, 1, 1, 1)`, `(NULL, 7, 1, 1, 1)`, `(NULL, 8, 2, 2, 2)` in that order

#### Scenario: Ranking without a window order
- **WHEN** `SELECT sum(r), sum(d), sum(n), min(n), max(n) FROM (SELECT rank() OVER () AS r, dense_rank() OVER () AS d, row_number() OVER () AS n FROM (VALUES (5), (5), (6)) AS t(x)) AS s` is executed
- **THEN** the row is `(3, 3, 6, 1, 3)`

#### Scenario: Ranking types
- **WHEN** `SELECT typeof(row_number() OVER ()), typeof(rank() OVER ()), typeof(dense_rank() OVER ())` is executed
- **THEN** the row is `('BIGINT', 'BIGINT', 'BIGINT')`

#### Scenario: Wrong ranking calls
- **WHEN** `SELECT row_number(1) OVER ()`, `SELECT rank(*) OVER ()`, `SELECT dense_rank(DISTINCT x) OVER () FROM (VALUES (1)) AS t(x)` and `SELECT row_number()` are executed
- **THEN** each fails with category `binding`; the messages contain `row_number`, `rank`, `dense_rank`, and `row_number` and `OVER` respectively

### Requirement: lag and lead
`lag(x [, offset [, default]])` SHALL return the value of `x` in the row
`offset` rows before the current row in its partition, in the window
order; `lead(...)` the row `offset` rows after it. `offset` SHALL default
to 1 and `default` to NULL. Where that row does not exist in the
partition, the result SHALL be `default`; a NULL value of `x` in an
existing row is returned as NULL, not replaced by `default`.

`offset` SHALL be an expression of an integer type, evaluated for each
row: `0` is the current row, a negative offset looks the other way
(`lag(x, -1)` is `lead(x)`), a NULL offset gives NULL, and an offset beyond
the partition in either direction gives `default`. `default` SHALL be an
expression evaluated for the current row. PostgreSQL also evaluates both
per row and DuckDB does too (tested).

The result type SHALL be that of `coalesce(x, default)` (see "CASE and
conditional functions"); without `default`, the type of `x`. So `lag(x,
1, 1.5)` over an integer `x` is a `DECIMAL` and returns `1.5`, as in
PostgreSQL; DuckDB converts the default to `x`'s type (tested). An untyped
literal adapts as it does in `coalesce`.

A call with no argument, more than three, or `*` SHALL fail with category
`binding` and a message containing the function name; `DISTINCT` or `ALL`
SHALL fail the same way. An `offset` that is not of an integer type SHALL
fail with category `type` and a message containing the function name; a
quoted literal as `offset` adapts to `BIGINT` and fails with category `type`
when it is not an integer. A `default` without a common type with `x`
SHALL fail with category `type`. A call without `OVER` SHALL fail with
category `binding` and a message containing the function name and `OVER`.

#### Scenario: Offsets
- **WHEN** `SELECT x, lag(x) OVER (ORDER BY x), lead(x, 2) OVER (ORDER BY x), lag(x, -1) OVER (ORDER BY x), lag(x, 0) OVER (ORDER BY x) FROM (VALUES (1), (2), (3)) AS t(x) ORDER BY x` is executed
- **THEN** the rows are `(1, NULL, 3, 2, 1)`, `(2, 1, NULL, 3, 2)`, `(3, 2, NULL, NULL, 3)` in that order

#### Scenario: Partitions and a default
- **WHEN** `SELECT x, lead(x, 1, -1) OVER (PARTITION BY x % 2 ORDER BY x) AS nx FROM (VALUES (1), (2), (3), (4)) AS t(x) ORDER BY x` is executed
- **THEN** the rows are `(1, 3)`, `(2, 4)`, `(3, -1)`, `(4, -1)` in that order

#### Scenario: Offset and default per row
- **WHEN** `SELECT x, lag(x, x - 1) OVER (ORDER BY x) AS a, lag(x, 1, x * 10) OVER (ORDER BY x) AS b, lag(x, CAST(NULL AS INTEGER)) OVER (ORDER BY x) AS c FROM (VALUES (1), (2), (3)) AS t(x) ORDER BY x` is executed
- **THEN** the rows are `(1, 1, 10, NULL)`, `(2, 1, 1, NULL)`, `(3, 1, 2, NULL)` in that order

#### Scenario: NULL values are not defaults
- **WHEN** `SELECT k, lag(x, 1, 0) OVER (ORDER BY k) AS p FROM (VALUES (1, 1), (2, NULL), (3, 3)) AS t(k, x) ORDER BY k` is executed
- **THEN** the rows are `(1, 0)`, `(2, 1)`, `(3, NULL)` in that order

#### Scenario: Extreme offsets
- **WHEN** `SELECT x, lag(x, 9223372036854775807, 0) OVER (ORDER BY x) AS a, lag(x, CAST('-9223372036854775808' AS BIGINT), 0) OVER (ORDER BY x) AS b FROM (VALUES (1), (2)) AS t(x) ORDER BY x` is executed
- **THEN** the rows are `(1, 0, 0)`, `(2, 0, 0)` in that order

#### Scenario: Result types
- **WHEN** `SELECT x, lag(x, 1, 1.5) OVER (ORDER BY x) AS a, typeof(lag(x, 1, 1.5) OVER (ORDER BY x)) AS ta, typeof(lead(x) OVER ()) AS tb FROM (VALUES (1), (2)) AS t(x) ORDER BY x` and `SELECT s, lag(s, 1, 'z') OVER (ORDER BY s) AS p FROM (VALUES ('a'), ('b')) AS t(s) ORDER BY s` are executed
- **THEN** the first returns `(1, 1.5, 'DECIMAL(20,1)', 'BIGINT')`, `(2, 1.0, 'DECIMAL(20,1)', 'BIGINT')`; the second `('a', 'z')`, `('b', 'a')`, each in that order

#### Scenario: Wrong lag and lead calls
- **WHEN** `SELECT lag() OVER ()`, `SELECT lead(x, 1, 2, 3) OVER () FROM (VALUES (1)) AS t(x)`, `SELECT lag(*) OVER ()`, `SELECT lag(DISTINCT x) OVER () FROM (VALUES (1)) AS t(x)` and `SELECT lead(x) FROM (VALUES (1)) AS t(x)` are executed
- **THEN** each fails with category `binding`; the messages contain `lag`, `lead`, `lag`, `lag` and `DISTINCT`, and `lead` and `OVER` respectively

#### Scenario: Wrong offset and default types
- **WHEN** `SELECT lag(x, 1.5) OVER () FROM (VALUES (1)) AS t(x)`, `SELECT lag(x, 'a') OVER () FROM (VALUES (1)) AS t(x)`, `SELECT lag(x, 1, 'a') OVER () FROM (VALUES (true)) AS t(x)` and `SELECT lead(x, 1, s) OVER () FROM (VALUES (1, 'a')) AS t(x, s)` are executed
- **THEN** each fails with category `type`; the first and the last messages contain `lag` and `lead` respectively

### Requirement: Aggregate window functions
Aggregate functions SHALL be window functions when followed by `OVER`:
`count`, `sum`, `avg`, `min`, `max` and aggregate functions from extensions. Their arguments, result
types, NULL rules, `DISTINCT`, `ALL` and errors SHALL be those of "Aggregate
functions" (and, for extension aggregates, of the `extensions` requirement
"Aggregate functions from extensions"), computed over a set of rows per
row instead of per group:
- without a window `ORDER BY`: all rows of the row's partition;
- with a window `ORDER BY`: the rows of the partition from its first row
  through the last peer of the current row (the default frame, `RANGE
  BETWEEN UNBOUNDED PRECEDING AND CURRENT ROW`). Peers therefore share a
  value, as in PostgreSQL and DuckDB (tested).

`DISTINCT` SHALL be allowed in both cases: the function sees each distinct
non-NULL value of the set once. DuckDB does the same; PostgreSQL refuses
`DISTINCT` in window functions (tested), SQL Server refuses it, and
Snowflake and Oracle allow it only without a window `ORDER BY` (from
documentation). An overflow or an error while evaluating an argument SHALL
fail the statement without a partial result, as for aggregates.

#### Scenario: Running counts with NULLs
- **WHEN** `SELECT x, count(x) OVER (ORDER BY x) AS c, count(*) OVER (ORDER BY x) AS n FROM (VALUES (NULL), (NULL), (1)) AS t(x) ORDER BY x` is executed
- **THEN** the rows are `(1, 1, 1)`, `(NULL, 1, 3)`, `(NULL, 1, 3)` in that order

#### Scenario: avg, min and max
- **WHEN** `SELECT x, avg(x) OVER (ORDER BY x DESC NULLS FIRST) AS a, min(x) OVER (ORDER BY x) AS lo, max(x) OVER (PARTITION BY x IS NULL) AS hi FROM (VALUES (1), (NULL), (3)) AS t(x) ORDER BY x` is executed
- **THEN** the rows are `(1, 2.0, 1, 3)`, `(3, 3.0, 1, 3)`, `(NULL, NULL, 1, NULL)` in that order

#### Scenario: DISTINCT over partitions and running frames
- **WHEN** `SELECT count(DISTINCT x) OVER (PARTITION BY g) AS c FROM (VALUES ('a', 1), ('a', 1), ('a', 2)) AS t(g, x)`, `SELECT x, count(DISTINCT x) OVER (ORDER BY x) AS c FROM (VALUES (1), (1), (2)) AS t(x) ORDER BY x` and `SELECT sum(DISTINCT x) OVER () AS s, avg(DISTINCT x) OVER () AS a FROM (VALUES (1), (1), (2)) AS t(x)` are executed
- **THEN** the first returns three rows `(2)`; the second `(1, 1)`, `(1, 1)`, `(2, 2)` in that order; the third three rows `(3, 1.5)`

#### Scenario: Decimals and widening
- **WHEN** `SELECT x, sum(x) OVER (PARTITION BY g ORDER BY x) AS s FROM (VALUES ('a', 1.5), ('a', 2.0), ('b', 0.5)) AS t(g, x) ORDER BY g, x` and `SELECT x, sum(x) OVER (ORDER BY x) AS s, typeof(sum(x) OVER ()) AS t FROM (VALUES (9223372036854775807), (1)) AS t(x) ORDER BY x` are executed
- **THEN** the first returns `(1.5, 1.5)`, `(2.0, 3.5)`, `(0.5, 0.5)`; the second `(1, 1, 'DECIMAL(38,0)')`, `(9223372036854775807, 9223372036854775808, 'DECIMAL(38,0)')`, each in that order

#### Scenario: Errors in window aggregates
- **WHEN** `SELECT sum(x) OVER (ORDER BY x) FROM (VALUES (CAST('1e308' AS DOUBLE)), (CAST('1e308' AS DOUBLE))) AS t(x)`, `SELECT x, sum(10 / (x - 1)) OVER () FROM (VALUES (1), (2)) AS t(x)` and `SELECT sum(s) OVER () FROM (VALUES ('1')) AS t(s)` are executed
- **THEN** the first fails with category `execution` and a message containing `overflow` and `sum`, the second with category `execution` and no rows, the third with category `type` and a message containing `sum` and `VARCHAR`

### Requirement: Window functions in grouped queries
In a grouped query (see "Grouped queries"), window functions SHALL be
computed over the grouped rows, one per group that passes `HAVING`. Their
arguments, `PARTITION BY` and `ORDER BY` SHALL follow the rules of the
select list of a grouped query: they MAY use `GROUP BY` keys, aggregates
(also as the argument of an aggregate window function, as in `sum(sum(x))
OVER ()`) and select-list aliases of either; any other input column SHALL
fail with category `binding` and a message containing the column's name
and `GROUP BY`. An aggregate call followed by `OVER` is a window function,
not an aggregate, so on its own it does not make the query grouped.

#### Scenario: Ranking groups by an aggregate
- **WHEN** `SELECT g, sum(x) AS s, sum(sum(x)) OVER () AS total, rank() OVER (ORDER BY sum(x) DESC) AS r FROM (VALUES ('a', 1), ('a', 2), ('b', 5)) AS t(g, x) GROUP BY g ORDER BY g` and the same query with `rank() OVER (ORDER BY s DESC)` are executed
- **THEN** each returns `('a', 3, 8, 2)`, `('b', 5, 8, 1)` in that order

#### Scenario: Windows after HAVING
- **WHEN** `SELECT g, row_number() OVER (ORDER BY g) AS rn FROM (VALUES ('a'), ('a'), ('b'), ('c'), ('c')) AS t(g) GROUP BY g HAVING count(*) > 1 ORDER BY g` is executed
- **THEN** the rows are `('a', 1)`, `('c', 2)` in that order

#### Scenario: A window aggregate does not group
- **WHEN** `SELECT x, count(*) OVER () AS n FROM (VALUES (1), (2)) AS t(x) ORDER BY x` is executed
- **THEN** the rows are `(1, 2)`, `(2, 2)` in that order

#### Scenario: Ungrouped columns in windows
- **WHEN** `SELECT x, sum(y) OVER (PARTITION BY x) FROM (VALUES (1, 2)) AS t(x, y) GROUP BY x`, `SELECT x, rank() OVER (ORDER BY y) FROM (VALUES (1, 2)) AS t(x, y) GROUP BY x` and `SELECT sum(x) OVER (), count(*) FROM (VALUES (1), (2)) AS t(x)` are executed
- **THEN** each fails with category `binding`; the messages contain `y` and `GROUP BY`, `y` and `GROUP BY`, and `x` and `GROUP BY` respectively

### Requirement: Window functions in subqueries
Window functions SHALL work in derived tables, common table expressions
and subqueries in expressions, including correlated subqueries and
`LATERAL` derived tables (see "Correlated subqueries" and "LATERAL derived
tables"). In a correlated subquery or `LATERAL` derived table, they SHALL
be computed for each row of the query around it over the subquery's rows
for that row only. An aggregate followed by `OVER` whose arguments
reference only columns of an outer query SHALL be a window function of the
subquery it is written in, not an outer aggregate (see "Outer
aggregates"), as in PostgreSQL and DuckDB (tested).

#### Scenario: Correlated subquery with a window
- **WHEN** `SELECT o.x, (SELECT max(rn) FROM (SELECT row_number() OVER () AS rn FROM (VALUES (1), (2), (3)) AS i(y) WHERE i.y >= o.x) AS s) AS m FROM (VALUES (1), (2), (5)) AS o(x) ORDER BY o.x` is executed
- **THEN** the rows are `(1, 3)`, `(2, 2)`, `(5, NULL)` in that order

#### Scenario: LATERAL with a window
- **WHEN** `SELECT l.x, s.rn FROM (VALUES (1), (2)) AS l(x), LATERAL (SELECT row_number() OVER (ORDER BY y DESC) AS rn FROM (VALUES (1), (2), (3)) AS i(y) WHERE i.y > l.x) AS s ORDER BY 1, 2` is executed
- **THEN** the rows are `(1, 1)`, `(1, 2)`, `(2, 1)` in that order

#### Scenario: Outer columns in a window aggregate
- **WHEN** `SELECT (SELECT sum(o.x) OVER ()) AS s FROM (VALUES (10), (20)) AS o(x) ORDER BY s` is executed
- **THEN** the rows are `(10)`, `(20)` in that order

#### Scenario: A CTE with a window used twice
- **WHEN** `WITH r AS (SELECT x, rank() OVER (ORDER BY x) AS k FROM (VALUES (1), (1), (2)) AS t(x)) SELECT (SELECT count(*) FROM r WHERE k = 1) AS a, (SELECT max(k) FROM r) AS b` is executed
- **THEN** the only row is `(2, 3)`

### Requirement: Misplaced window functions
A window function call SHALL fail with category `binding` and a message
containing the clause's name when it appears in `WHERE`, `GROUP BY`,
`HAVING`, a `JOIN` condition, a `VALUES` row, or `LIMIT`/`OFFSET`, as in
PostgreSQL and DuckDB (tested). One inside an aggregate's argument
(without `OVER`) SHALL fail with category `binding` and a message
containing `aggregate`. One inside another window function call (its
arguments, `PARTITION BY` or `ORDER BY`, also through a select-list alias)
SHALL fail with category `binding` and a message containing `nested`.

`OVER` after a function that is neither a window nor an aggregate function
(built-in or from an extension) SHALL fail with category `binding` and a
message containing the function name and `OVER`.

Parts of window syntax that step 4.5.2 adds SHALL fail as not supported
yet: a frame clause (`ROWS`, `RANGE` or `GROUPS` after the window's `ORDER
BY` or in an empty window), a named window (`OVER w`) and the `WINDOW`
clause with category `syntax`, and the functions `first_value`,
`last_value`, `nth_value`, `ntile`, `percent_rank` and `cume_dist` with
category `binding`; each message contains `not supported yet`.

#### Scenario: Window functions outside the select list and ORDER BY
- **WHEN** `SELECT x FROM (VALUES (1)) AS t(x) WHERE row_number() OVER () = 1`, `SELECT x FROM (VALUES (1)) AS t(x) GROUP BY row_number() OVER ()`, `SELECT count(*) FROM (VALUES (1)) AS t(x) HAVING sum(x) OVER () > 0`, `SELECT a.x FROM (VALUES (1)) AS a(x) JOIN (VALUES (1)) AS b(y) ON row_number() OVER () = 1`, `VALUES (row_number() OVER ())` and `SELECT 1 LIMIT row_number() OVER ()` are executed
- **THEN** each fails with category `binding`; the messages contain `WHERE`, `GROUP BY`, `HAVING`, `JOIN`, `VALUES` and `LIMIT` respectively

#### Scenario: Window functions inside aggregates and windows
- **WHEN** `SELECT sum(row_number() OVER ()) FROM (VALUES (1)) AS t(x)`, `SELECT sum(x) OVER (ORDER BY row_number() OVER ()) FROM (VALUES (1)) AS t(x)`, `SELECT sum(row_number() OVER ()) OVER () FROM (VALUES (1)) AS t(x)` and `SELECT row_number() OVER () AS r, sum(x) OVER (ORDER BY r) FROM (VALUES (1)) AS t(x)` are executed
- **THEN** each fails with category `binding`; the first message contains `aggregate`, the others `nested`

#### Scenario: OVER after a scalar function
- **WHEN** `SELECT upper('a') OVER ()` is executed
- **THEN** an error with category `binding` is returned whose message contains `upper` and `OVER`

#### Scenario: Window syntax of a later step
- **WHEN** `SELECT x, sum(x) OVER (ORDER BY x ROWS BETWEEN 1 PRECEDING AND CURRENT ROW) FROM (VALUES (1)) AS t(x)`, `SELECT sum(x) OVER (RANGE UNBOUNDED PRECEDING) FROM (VALUES (1)) AS t(x)`, `SELECT sum(x) OVER w FROM (VALUES (1)) AS t(x)`, `SELECT sum(x) OVER w FROM (VALUES (1)) AS t(x) WINDOW w AS ()` and `SELECT first_value(x) OVER (ORDER BY x) FROM (VALUES (1)) AS t(x)` are executed
- **THEN** the first four fail with category `syntax` and the last with category `binding`; every message contains `not supported yet`

## MODIFIED Requirements

### Requirement: Grouped queries
A `SELECT` SHALL be grouped when it has `GROUP BY` or `HAVING`, or an
aggregate call in its select list or `ORDER BY`. An aggregate call followed
by `OVER` is a window function (see "Aggregate window functions"), not an
aggregate call in this sense; an aggregate call inside a window function's
arguments, `PARTITION BY` or `ORDER BY` is one. In a grouped query, the
select list, `HAVING` and `ORDER BY` SHALL be evaluated once per group, and
an input column SHALL be referenced only inside an aggregate's argument, or
as part of an expression identical to a `GROUP BY` key (an expression made
of keys, aggregates and constants is allowed). This includes the
arguments, `PARTITION BY` and `ORDER BY` of window functions (see "Window
functions in grouped queries"). Any other reference to an input column
SHALL fail with category `binding` and a message containing the column's
name and `GROUP BY`; `*` expands to every input column, so the same
applies to it. `ORDER BY` in a grouped query MAY use aggregates that are
not in the select list. `SELECT DISTINCT` applies to the grouped rows.

Aggregate calls SHALL NOT appear in `WHERE` (category `binding`, message
containing `WHERE`), in the arguments of another aggregate (category
`binding`, message containing `nested`), in `VALUES` rows, or in `LIMIT` or
`OFFSET` (category `binding`, message containing `aggregate`).

#### Scenario: Expressions over keys and aggregates
- **WHEN** `SELECT x + 1 AS y, x % 2 * 10 AS z, count(*) * 100 AS c FROM (VALUES (1), (2), (2)) AS t(x) GROUP BY x, x % 2 ORDER BY 1` is executed
- **THEN** the rows are `(2, 10, 100)`, `(3, 0, 200)` in that order

#### Scenario: Grouping without aggregates
- **WHEN** `SELECT x FROM (VALUES (2), (1), (2)) AS t(x) GROUP BY x ORDER BY x` is executed
- **THEN** the rows are `(1)`, `(2)` in that order

#### Scenario: Ordering by an aggregate outside the select list
- **WHEN** `SELECT x FROM (VALUES (1), (2), (2)) AS t(x) GROUP BY x ORDER BY count(*) DESC` is executed
- **THEN** the rows are `(2)`, `(1)` in that order

#### Scenario: DISTINCT, LIMIT and derived tables
- **WHEN** `SELECT DISTINCT count(*) AS n FROM (VALUES (1), (2), (2), (3), (3)) AS t(x) GROUP BY x ORDER BY n`, `SELECT x, count(*) FROM (VALUES (1), (2), (2)) AS t(x) GROUP BY x ORDER BY x LIMIT 1` and `SELECT max(n) AS m FROM (SELECT x, count(*) AS n FROM (VALUES (1), (2), (2)) AS t(x) GROUP BY x) AS g` are executed
- **THEN** the first returns `(1)`, `(2)` in that order, the second `(1, 1)`, and the third `(2)`

#### Scenario: Columns that are not grouped
- **WHEN** `SELECT x, y FROM (VALUES (1, 2), (1, 3)) AS t(x, y) GROUP BY x`, `SELECT count(*), x FROM (VALUES (1)) AS t(x)` and `SELECT * FROM (VALUES (1, 2)) AS t(x, y) GROUP BY x` are executed
- **THEN** each fails with category `binding`; the messages contain `y` and `GROUP BY`, `x` and `GROUP BY`, and `y` and `GROUP BY` respectively

#### Scenario: Misplaced aggregates
- **WHEN** `SELECT x FROM (VALUES (1)) AS t(x) WHERE count(*) > 0`, `SELECT sum(count(*)) FROM (VALUES (1)) AS t(x)`, `VALUES (count(*))` and `SELECT 1 LIMIT count(*)` are executed
- **THEN** each fails with category `binding`; the messages contain `WHERE`, `nested`, `aggregate` and `aggregate` respectively

#### Scenario: Aggregates with OVER do not group
- **WHEN** `SELECT x, sum(x) OVER () AS s FROM (VALUES (1), (2)) AS t(x) ORDER BY x` and `SELECT x, sum(sum(x)) OVER () AS s FROM (VALUES (1), (2)) AS t(x) GROUP BY x ORDER BY x` are executed
- **THEN** each returns `(1, 3)`, `(2, 3)` in that order
