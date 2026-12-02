## ADDED Requirements

### Requirement: Aggregate functions from extensions
An extension SHALL be able to register aggregate functions in addition to
scalar functions. Such a function SHALL be callable wherever a built-in
aggregate is. That includes `DISTINCT` before its argument (the function
then sees each distinct value once, NULL included). It follows the rules of
the `query-execution` requirements "Aggregate functions", "GROUP BY",
"HAVING" and "Grouped queries", except one: unlike the built-in aggregates,
it SHALL receive rows whose argument is NULL and decides itself what they
mean. Its name follows "Function name conflicts" and matches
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
reports the error `value must not be empty` for an empty string.

#### Scenario: Aggregate over rows and groups
- **WHEN** after loading `hello.sdbx`, `SELECT longest(x) AS l FROM (VALUES ('a'), ('ccc'), (NULL), ('bb')) AS t(x)` and `SELECT k, LONGEST(s) AS l FROM (VALUES (1, 'ab'), (1, 'b'), (2, 'zz'), (2, 'yy'), (3, NULL)) AS t(k, s) GROUP BY k ORDER BY k` are executed
- **THEN** the first returns `ccc`, and the second the rows `(1, 'ab')`, `(2, 'yy')`, `(3, NULL)` in that order

#### Scenario: No rows, DISTINCT and HAVING
- **WHEN** after loading `hello.sdbx`, `SELECT longest(x) AS l FROM (VALUES ('a')) AS t(x) WHERE x = 'b'`, `SELECT longest(DISTINCT x) AS l FROM (VALUES ('a'), ('a'), ('bb')) AS t(x)` and `SELECT k FROM (VALUES (1, 'a'), (2, 'bbb')) AS t(k, s) GROUP BY k HAVING longest(s) = 'bbb'` are executed
- **THEN** they return `NULL`, `bb` and `2`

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
