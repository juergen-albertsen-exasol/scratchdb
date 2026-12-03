## MODIFIED Requirements

### Requirement: Aggregate functions from extensions
An extension SHALL be able to register aggregate functions in addition to
scalar functions. Such a function SHALL be callable wherever a built-in
aggregate is. That includes `DISTINCT` before its argument (the function
then sees each distinct value once). It follows the rules of the
`query-execution` requirements "Aggregate functions", "GROUP BY", "HAVING"
and "Grouped queries". Followed by `OVER`, it SHALL be a window function
(`query-execution` requirement "Aggregate window functions"), over whole
partitions and over the default frame, also with `DISTINCT`. Over the
default frame the host asks for the function's result after each group of
peers and then keeps adding rows to the same state, so an extension's
result callback (`finalize`) SHALL leave the states it reads unchanged, as
PostgreSQL requires of an aggregate's final function (from
documentation). Like a built-in aggregate, it SHALL NOT see rows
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
