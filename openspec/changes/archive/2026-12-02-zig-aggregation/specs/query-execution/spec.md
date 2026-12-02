## MODIFIED Requirements

### Requirement: Execute SQL queries without tables
The system SHALL execute `SELECT` and `VALUES` statements that do not
reference a stored table and SHALL return every result as named, typed
columns and rows. A `SELECT` SHALL consist of `SELECT`, optionally `DISTINCT` or `ALL` (see
"SELECT DISTINCT"), a select list (expressions, `*`, `t.*`, each expression
optionally aliased with or without `AS`), an optional `FROM` with exactly one
table reference, an optional `WHERE`, an optional `GROUP BY` (see "GROUP
BY") and an optional `HAVING` (see "HAVING"). A `SELECT` or `VALUES` query,
also as a derived table, MAY be followed by `ORDER BY` (see "ORDER BY") and
then by `LIMIT`/`OFFSET` or `OFFSET`/`FETCH` (see "LIMIT and OFFSET"). A table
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

#### Scenario: All clauses together
- **WHEN** `SELECT x % 2 AS p, count(*) AS n FROM (VALUES (1), (2), (3), (4), (5)) AS t(x) WHERE x > 1 GROUP BY p HAVING count(*) > 1 ORDER BY p DESC LIMIT 1` is executed
- **THEN** the only row is `(1, 2)`

## ADDED Requirements

### Requirement: Aggregate functions
The system SHALL provide the aggregate functions `count`, `sum`, `avg`,
`min` and `max`. Their names SHALL match case-insensitively. An aggregate
call SHALL compute one value per group of rows (see "GROUP BY"; without
`GROUP BY`, all rows of the query form one group). The functions are:
- `count(*)`: the number of rows, as `BIGINT`;
- `count(x)`: the number of rows where `x` is not NULL, as `BIGINT`, for
  an argument of any type;
- `sum(x)`: the sum of the non-NULL values. Its type widens so that it
  cannot overflow its input type: `sum(INTEGER)` is `BIGINT`,
  `sum(BIGINT)` is `DECIMAL(38,0)`, `sum(DECIMAL(p,s))` is
  `DECIMAL(38,s)`, and `sum(DOUBLE)` is `DOUBLE`. PostgreSQL gives
  `numeric` for `BIGINT` and `DECIMAL`, and DuckDB gives `HUGEINT` for
  integers;
- `avg(x)`: the arithmetic mean of the non-NULL values, as `DOUBLE` for
  every numeric argument, as in DuckDB and ClickHouse (a deliberate
  deviation from PostgreSQL, which gives `numeric` for integers and
  decimals);
- `min(x)` and `max(x)`: the smallest and the largest non-NULL value, of
  the argument's type, ordered as the comparison operators order them.
  They accept numbers, `VARCHAR` and `BOOLEAN`; PostgreSQL has no
  `min(boolean)`, DuckDB does.

Rows whose argument is NULL SHALL be ignored. Over a group without non-NULL
arguments, `count` SHALL give 0 and the other functions SHALL give NULL.
`DISTINCT` before the argument (`count(DISTINCT x)`, `sum(DISTINCT x)`,
...) SHALL make the function see each distinct non-NULL value once, with
values compared as `SELECT DISTINCT` compares them. `ALL` SHALL be accepted
and is the default. A `sum` beyond 38 digits, or a `DOUBLE` sum that becomes
infinite, SHALL fail with category `execution` and a message containing
`overflow` and `sum`; an `avg` whose `DOUBLE` sum becomes infinite SHALL
fail the same way, with `avg` in the message.

Argument errors:
- `sum` or `avg` of a `VARCHAR` or `BOOLEAN` argument, including a quoted
  literal, SHALL fail with category `type` and a message containing the
  function name and the type;
- a call with the wrong number of arguments, `*` in any function other
  than `count`, and `count()` SHALL fail with category `binding` and a
  message containing the function name;
- `count(DISTINCT *)` SHALL fail with category `syntax`;
- `DISTINCT` or `ALL` in a call of a scalar function SHALL fail with
  category `binding` and a message containing the function name and
  `DISTINCT` (or `ALL`).

An error while evaluating an argument SHALL fail the statement without a
partial result.

#### Scenario: Aggregates ignore NULL
- **WHEN** the query `SELECT COUNT(x) AS c, COUNT(*) AS n, SUM(x) AS s FROM (VALUES (1), (NULL), (2)) AS t(x)` is executed
- **THEN** the result is one row with `c = 2`, `n = 3`, `s = 3`

#### Scenario: Aggregate over only NULLs
- **WHEN** the query `SELECT SUM(x) AS s FROM (VALUES (CAST(NULL AS INTEGER))) AS t(x)` is executed
- **THEN** the result is one row with `s = NULL`

#### Scenario: Aggregates over no rows
- **WHEN** `SELECT count(*) AS n, count(x) AS c, sum(x) AS s, avg(x) AS a, min(x) AS lo, max(x) AS hi FROM (VALUES (1)) AS t(x) WHERE x > 5` is executed
- **THEN** the result is exactly one row `(0, 0, NULL, NULL, NULL, NULL)`

#### Scenario: Result types
- **WHEN** `SELECT typeof(count(*)), typeof(sum(i)), typeof(sum(b)), typeof(sum(d)), typeof(sum(f)), typeof(avg(i)), typeof(avg(d)), typeof(min(d)), typeof(max(s)) FROM (VALUES (CAST(1 AS INTEGER), CAST(1 AS BIGINT), CAST(1.5 AS DECIMAL(5,1)), CAST(1 AS DOUBLE), 'a')) AS t(i, b, d, f, s)` is executed
- **THEN** the row is `('BIGINT', 'BIGINT', 'DECIMAL(38,0)', 'DECIMAL(38,1)', 'DOUBLE', 'DOUBLE', 'DOUBLE', 'DECIMAL(5,1)', 'VARCHAR')`

#### Scenario: sum widens beyond BIGINT
- **WHEN** `SELECT sum(x) AS s FROM (VALUES (9223372036854775807), (1)) AS t(x)` is executed
- **THEN** the single value is `9223372036854775808`

#### Scenario: sum overflow
- **WHEN** `SELECT sum(x) FROM (VALUES (CAST('99999999999999999999999999999999999999' AS DECIMAL(38,0))), (1)) AS t(x)` and `SELECT sum(x) FROM (VALUES (CAST('1e308' AS DOUBLE)), (CAST('1e308' AS DOUBLE))) AS t(x)` are executed
- **THEN** each fails with category `execution` and a message containing `overflow` and `sum`; `avg` over the same `DOUBLE` values fails with a message containing `overflow` and `avg`

#### Scenario: avg is DOUBLE
- **WHEN** `SELECT avg(x) AS a FROM (VALUES (1), (2)) AS t(x)` and `SELECT avg(x) AS a FROM (VALUES (1.5), (2.0)) AS t(x)` are executed
- **THEN** they return `1.5` and `1.75`

#### Scenario: min and max of each type
- **WHEN** `SELECT min(s), max(s), min(b), max(b), min(n), max(n) FROM (VALUES ('b', true, 2.5), ('a', false, NULL), ('B', NULL, -1.5)) AS t(s, b, n)` is executed
- **THEN** the row is `('B', 'b', false, true, -1.5, 2.5)`

#### Scenario: DISTINCT and ALL inside aggregates
- **WHEN** `SELECT count(DISTINCT x), sum(DISTINCT x), avg(DISTINCT x), count(ALL x), min(DISTINCT x) FROM (VALUES (1), (1), (2), (NULL)) AS t(x)` is executed
- **THEN** the row is `(2, 3, 1.5, 3, 1)`

#### Scenario: Aggregate columns are named after their text
- **WHEN** `SELECT 1 + 2, upper('a'), count(*) FROM (VALUES (1)) AS t(x)` is executed
- **THEN** the result columns are named `1 + 2`, `upper('a')`, `count(*)` and the row is `(3, 'A', 1)`

#### Scenario: Aggregates over a Parquet file
- **WHEN** `SELECT count(*), count(age), sum(age), avg(age), min(name), max(name) FROM 'testdata/people.parquet'` is executed
- **THEN** the row is `(3, 2, 61, 30.5, 'alice', 'carol')`

#### Scenario: Aggregates across batches
- **WHEN** `SELECT count(*), sum(n), count(s), count(DISTINCT n % 7), min(s), max(s) FROM 'testdata/many_rows.parquet'` is executed (5,000 rows in two row groups)
- **THEN** the row is `(5000, 12497500, 4285, 7, 'value 1', 'value 999 with a long tail')`

#### Scenario: Wrong argument types
- **WHEN** `SELECT sum(s) FROM (VALUES ('1')) AS t(s)`, `SELECT avg(b) FROM (VALUES (true)) AS t(b)` and `SELECT sum('1')` are executed
- **THEN** each fails with category `type`; the messages contain `sum` and `VARCHAR`, `avg` and `BOOLEAN`, and `sum` respectively

#### Scenario: Wrong calls
- **WHEN** `SELECT count(x, x) FROM (VALUES (1)) AS t(x)`, `SELECT sum(*) FROM (VALUES (1)) AS t(x)`, `SELECT count() FROM (VALUES (1)) AS t(x)`, `SELECT upper(DISTINCT 'a')` and `SELECT count(DISTINCT *) FROM (VALUES (1)) AS t(x)` are executed
- **THEN** the first four fail with category `binding` and messages containing `count`, `sum`, `count`, and `upper` and `DISTINCT`; the last fails with category `syntax`

#### Scenario: An error inside an argument
- **WHEN** `SELECT sum(10 / (x - 1)) FROM (VALUES (1), (2)) AS t(x)` is executed
- **THEN** an error with category `execution` is returned and no rows are returned

### Requirement: GROUP BY
`GROUP BY key, ...` SHALL divide the rows that pass `WHERE` into groups of
rows whose keys are all not distinct (NULL equals NULL, NaN equals NaN,
-0.0 equals 0.0, as in `SELECT DISTINCT`), and SHALL return one row per
group. Without `ORDER BY`, the groups come in an unspecified order. A query
with `GROUP BY` over no rows SHALL return no rows. A key SHALL be resolved
as:
- a bare integer literal: the select-list expression at that position
  (1-based). A position outside the select list fails with category
  `binding` and a message containing the position. A position whose
  expression contains an aggregate fails with category `binding` and a
  message containing `GROUP BY`;
- a bare name: the input column of that name if there is one (see "Name
  matching"), otherwise the select-list expression with that alias. This
  is the rule PostgreSQL and DuckDB follow (tested);
- otherwise an expression over the input columns. A name inside it that
  is only a select-list alias fails with category `binding` and a message
  containing the name, as in PostgreSQL and DuckDB (tested).

An aggregate inside a key SHALL fail with category `binding` and a message
containing `GROUP BY`.

#### Scenario: Grouping and ordering by expressions still work
- **WHEN** `SELECT x % 2, count(*) FROM (VALUES (1), (2), (3)) AS t(x) GROUP BY x % 2 ORDER BY x % 2` is executed
- **THEN** the result columns are named `x % 2`, `count(*)` and the rows are `(0, 1)`, `(1, 2)`

#### Scenario: NULL keys form one group
- **WHEN** `SELECT x, count(*) AS n FROM (VALUES (1), (NULL), (NULL)) AS t(x) GROUP BY x ORDER BY x` is executed
- **THEN** the rows are `(1, 1)`, `(NULL, 2)` in that order

#### Scenario: Zeros of both signs are one group
- **WHEN** `SELECT count(*) AS n FROM (VALUES (CAST('0' AS DOUBLE)), (CAST('-0' AS DOUBLE))) AS t(x) GROUP BY x` is executed
- **THEN** the only row is `(2)`

#### Scenario: Several keys
- **WHEN** `SELECT x, y, sum(z) AS s FROM (VALUES (1, 'a', 10), (1, 'a', 5), (1, 'b', 1), (2, 'a', 7)) AS t(x, y, z) GROUP BY x, y ORDER BY x, y` is executed
- **THEN** the rows are `(1, 'a', 15)`, `(1, 'b', 1)`, `(2, 'a', 7)` in that order

#### Scenario: Positions and aliases
- **WHEN** `SELECT x % 2 AS p, count(*) AS n FROM (VALUES (1), (2), (3)) AS t(x)` is executed with `GROUP BY 1 ORDER BY 1` and with `GROUP BY p ORDER BY p`
- **THEN** each returns `(0, 1)`, `(1, 2)` in that order

#### Scenario: An input column wins over an alias
- **WHEN** `SELECT -x AS x, count(*) AS n FROM (VALUES (1), (2), (2)) AS t(x) GROUP BY x ORDER BY 1` is executed
- **THEN** the rows are `(-2, 2)`, `(-1, 1)` in that order

#### Scenario: GROUP BY over no rows
- **WHEN** `SELECT x, count(*) FROM (VALUES (1)) AS t(x) WHERE x > 5 GROUP BY x` is executed
- **THEN** the result has the columns `x` and `count(*)` and zero rows

#### Scenario: Many groups across batches
- **WHEN** `SELECT n % 3 AS k, count(*), min(n), max(n) FROM 'testdata/many_rows.parquet' GROUP BY k ORDER BY k`, `SELECT count(*) AS g FROM (SELECT n % 2500 AS k, count(*) AS c FROM 'testdata/many_rows.parquet' GROUP BY k) AS t WHERE c = 2` and `SELECT count(*) AS g FROM (SELECT s FROM 'testdata/many_rows.parquet' GROUP BY s) AS t` are executed
- **THEN** the first returns `(0, 1667, 0, 4998)`, `(1, 1667, 1, 4999)`, `(2, 1666, 2, 4997)` in that order, the second `(2500)`, and the third `(4286)` (4,285 distinct strings and one NULL group)

#### Scenario: Invalid keys
- **WHEN** `SELECT x FROM (VALUES (1)) AS t(x) GROUP BY 3`, `SELECT count(*) FROM (VALUES (1)) AS t(x) GROUP BY 1`, `SELECT x FROM (VALUES (1)) AS t(x) GROUP BY count(*)`, `SELECT x % 2 AS p FROM (VALUES (1)) AS t(x) GROUP BY p + 0` and `SELECT x FROM (VALUES (1)) AS t(x) GROUP BY nope` are executed
- **THEN** each fails with category `binding`, with messages containing `3`, `GROUP BY`, `GROUP BY`, `p` and `nope` respectively

### Requirement: HAVING
`HAVING condition` SHALL keep only the groups for which the condition is
`true`; NULL and `false` drop the group. The condition SHALL be `BOOLEAN`,
otherwise the statement fails with category `type`. It is evaluated per
group (see "Grouped queries") and MAY use select-list aliases: a name that
is an input column means the input column, otherwise an alias of the
select list. PostgreSQL does not accept aliases in `HAVING`; DuckDB and
SQLite do (tested). A query with `HAVING` and without `GROUP BY` is grouped
into one group, so it returns one row or none.

#### Scenario: HAVING filters groups
- **WHEN** `SELECT x, count(*) AS n FROM (VALUES (1), (2), (2)) AS t(x) GROUP BY x HAVING count(*) > 1` and the same query with `HAVING n > 1` are executed
- **THEN** each returns the single row `(2, 2)`

#### Scenario: An input column wins over an alias in HAVING
- **WHEN** `SELECT count(*) AS x FROM (VALUES (5), (5), (7)) AS t(x) GROUP BY x HAVING x > 5` is executed
- **THEN** the only row is `(1)` (the group of input value 7)

#### Scenario: NULL conditions drop groups
- **WHEN** `SELECT x FROM (VALUES (1), (NULL)) AS t(x) GROUP BY x HAVING x > 0` is executed
- **THEN** the only row is `(1)`

#### Scenario: HAVING without GROUP BY
- **WHEN** `SELECT count(*) AS n FROM (VALUES (1), (2)) AS t(x) HAVING count(*) > 5` and the same query with `HAVING true` are executed
- **THEN** the first returns zero rows and the second the single row `(2)`

#### Scenario: Invalid HAVING
- **WHEN** `SELECT count(*) FROM (VALUES (1)) AS t(x) HAVING count(*)` and `SELECT count(*) FROM (VALUES (1), (2)) AS t(x) HAVING x > 0` are executed
- **THEN** the first fails with category `type`, and the second with category `binding` and a message containing `x` and `GROUP BY`

### Requirement: Grouped queries
A `SELECT` SHALL be grouped when it has `GROUP BY` or `HAVING`, or an
aggregate call in its select list or `ORDER BY`. In a grouped query, the
select list, `HAVING` and `ORDER BY` SHALL be evaluated once per group, and
an input column SHALL be referenced only inside an aggregate's argument, or
as part of an expression identical to a `GROUP BY` key (an expression made
of keys, aggregates and constants is allowed). Any other reference to an
input column SHALL fail with category `binding` and a message containing
the column's name and `GROUP BY`; `*` expands to every input column, so the
same applies to it. `ORDER BY` in a grouped query MAY use aggregates that
are not in the select list. `SELECT DISTINCT` applies to the grouped rows.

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
