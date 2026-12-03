## MODIFIED Requirements

### Requirement: Aggregate functions from extensions
An extension SHALL be able to register aggregate functions in addition to
scalar functions. Such a function SHALL be callable wherever a built-in
aggregate is. That includes `DISTINCT` before its argument (the function
then sees each distinct value once). It follows the rules of the
`query-execution` requirements "Aggregate functions", "GROUP BY", "HAVING"
and "Grouped queries". Followed by `OVER`, it SHALL be a window function
(`query-execution` requirement "Aggregate window functions") over every
frame, also with `DISTINCT`. Over a frame that only grows the host asks for
the function's result after each group of peers and then keeps adding rows
to the same state, so an extension's result callback (`finalize`) SHALL
leave the states it reads unchanged, as PostgreSQL requires of an
aggregate's final function (from documentation). Over sliding frames the
host merges states of parts of the partition, so every extension aggregate
SHALL provide a `combine` callback that merges one state into another and
leaves the merged-in state unchanged; DuckDB requires `combine` of every
aggregate and ClickHouse `merge` (from documentation). Registering an
aggregate without `combine` SHALL fail `LOAD` with category `binding` and
a message containing the function's name and `combine`, and register
nothing, like the other checks of a registration. The result over a frame SHALL be the same as
over a group of the frame's rows. Like a built-in aggregate, it SHALL NOT see rows
whose argument is NULL, unless the extension asks to receive them when it
registers the function. Then it SHALL see every row, and with `DISTINCT`,
NULL once as one of the distinct values. Its name follows "Function name conflicts" and matches
case-insensitively. Its arguments are checked like those of extension
scalar functions (`VARCHAR` only in this version). A result over a group
without rows SHALL be whatever the function returns for a group it has
seen nothing of. An error the function reports SHALL fail the statement
with category `execution`, a message that contains the function's name and
its own message, and no partial result.

The test extension `hello.sdbx` also registers the aggregate
`longest(VARCHAR) -> VARCHAR`. It returns the longest non-NULL string of
the group; among strings of the same length it returns the smallest by
code point. It returns NULL when the group has no non-NULL string, and
reports the error `value must not be empty` for an empty string. It does
not ask for NULL rows. `hello.sdbx` also registers
`null_count(VARCHAR) -> VARCHAR`, which asks for NULL rows and returns the
number of NULL arguments in the group as text (`'0'` for none).

#### Scenario: Aggregate over rows and groups
- **WHEN** after loading `hello.sdbx`, `SELECT longest(x) AS l FROM (VALUES ('a'), ('ccc'), (NULL), ('bb')) AS t(x)` and `SELECT k, LONGEST(s) AS l FROM (VALUES (1, 'ab'), (1, 'b'), (2, 'zz'), (2, 'yy'), (3, NULL)) AS t(k, s) GROUP BY k ORDER BY k` are executed
- **THEN** the first returns `ccc`, and the second the rows `(1, 'ab')`, `(2, 'yy')`, `(3, NULL)` in that order

#### Scenario: No rows, DISTINCT and HAVING
- **WHEN** after loading `hello.sdbx`, `SELECT longest(x) AS l FROM (VALUES ('a')) AS t(x) WHERE x = 'b'`, `SELECT longest(DISTINCT x) AS l FROM (VALUES ('a'), ('a'), ('bb')) AS t(x)` and `SELECT k FROM (VALUES (1, 'a'), (2, 'bbb')) AS t(k, s) GROUP BY k HAVING longest(s) = 'bbb'` are executed
- **THEN** they return `NULL`, `bb` and `2`

#### Scenario: An aggregate that asks for NULL rows
- **WHEN** after loading `hello.sdbx`, `SELECT k, null_count(s) AS n FROM (VALUES (1, 'a'), (1, NULL), (1, NULL), (2, 'b')) AS t(k, s) GROUP BY k ORDER BY k` and `SELECT null_count(DISTINCT s) AS n FROM (VALUES (NULL), (NULL), ('a')) AS t(s)` are executed
- **THEN** the first returns `(1, '2')`, `(2, '0')` in that order, and the second `'1'`

#### Scenario: Long strings across batches
- **WHEN** after loading `hello.sdbx`, `SELECT longest(s) AS l, count(*) AS n FROM 'testdata/many_rows.parquet'` is executed
- **THEN** the row is `('value 1002 with a long tail', 5000)`

#### Scenario: Wrong arguments
- **WHEN** after loading `hello.sdbx`, `SELECT longest(1)` and `SELECT longest('a', 'b')` are executed
- **THEN** the first fails with category `type` and a message containing `longest` and `BIGINT`, the second with category `binding` and a message containing `longest`

#### Scenario: Error reported by an aggregate
- **WHEN** after loading `hello.sdbx`, `SELECT longest(x) FROM (VALUES ('a'), ('')) AS t(x)` is executed
- **THEN** an error with category `execution` is returned, its message contains `longest` and `value must not be empty`, and no rows are returned

#### Scenario: Extension aggregates are grouped queries
- **WHEN** after loading `hello.sdbx`, `SELECT x FROM (VALUES ('a')) AS t(x) WHERE longest(x) = 'a'` and `SELECT longest(x), x FROM (VALUES ('a')) AS t(x)` are executed
- **THEN** the first fails with category `binding` and a message containing `WHERE`, the second with category `binding` and a message containing `x` and `GROUP BY`

#### Scenario: Extension aggregates as window functions
- **WHEN** after loading `hello.sdbx`, `SELECT k, s, longest(s) OVER (PARTITION BY k ORDER BY s) AS r, longest(s) OVER (PARTITION BY k) AS w FROM (VALUES (1, 'a'), (1, 'ccc'), (1, 'bb'), (2, NULL)) AS t(k, s) ORDER BY k, s`, `SELECT null_count(DISTINCT s) OVER () AS n FROM (VALUES (NULL), (NULL), ('a')) AS t(s)` and `SELECT longest(x) OVER (ORDER BY x) FROM (VALUES ('a'), ('')) AS t(x)` are executed
- **THEN** the first returns `(1, 'a', 'a', 'ccc')`, `(1, 'bb', 'bb', 'ccc')`, `(1, 'ccc', 'ccc', 'ccc')`, `(2, NULL, NULL, NULL)` in that order; the second three rows `('1')`; the third fails with category `execution` and a message containing `longest` and `value must not be empty`

#### Scenario: Extension scalar functions are not window functions
- **WHEN** after loading `hello.sdbx`, `SELECT hello('a') OVER ()` is executed
- **THEN** an error with category `binding` is returned whose message contains `hello` and `OVER`

#### Scenario: Extension aggregates over sliding frames
- **WHEN** after loading `hello.sdbx`, `SELECT i, longest(s) OVER (ORDER BY i ROWS BETWEEN 1 PRECEDING AND 1 FOLLOWING) AS a, null_count(s) OVER (ORDER BY i ROWS BETWEEN CURRENT ROW AND 1 FOLLOWING) AS b, longest(DISTINCT s) OVER (ORDER BY i ROWS 1 PRECEDING EXCLUDE CURRENT ROW) AS c FROM (VALUES (1, 'a'), (2, 'ccc'), (3, NULL), (4, 'bb'), (5, 'd')) AS t(i, s) ORDER BY i` is executed
- **THEN** the rows are `(1, 'ccc', '0', NULL)`, `(2, 'ccc', '1', 'a')`, `(3, 'ccc', '1', 'ccc')`, `(4, 'bb', '0', NULL)`, `(5, 'bb', '0', 'bb')` in that order

#### Scenario: Extension aggregates over sliding frames across batches
- **WHEN** after loading `hello.sdbx`, `SELECT count(DISTINCT v) AS d, count(v) AS c FROM (SELECT longest(s) OVER (ORDER BY n ROWS BETWEEN 100 PRECEDING AND 100 FOLLOWING) AS v FROM 'testdata/many_rows.parquet') AS t` and `SELECT count(*) FROM (SELECT longest(s) OVER (ORDER BY n ROWS BETWEEN 100 PRECEDING AND 100 FOLLOWING) AS v FROM 'testdata/many_rows.parquet') AS t WHERE v = 'value 1002 with a long tail'` are executed
- **THEN** they return `(1315, 5000)` and `(201)`

#### Scenario: An aggregate without combine
- **WHEN** an extension whose init registers the scalar function `nc_hello` and then the aggregate `nc_agg` without `combine` is loaded
- **THEN** `LOAD` fails with category `binding` and a message containing `nc_agg` and `combine`, and afterwards `nc_hello` is not registered
