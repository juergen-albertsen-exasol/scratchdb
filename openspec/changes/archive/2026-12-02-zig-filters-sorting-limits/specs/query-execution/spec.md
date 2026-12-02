## MODIFIED Requirements

### Requirement: Execute SQL queries without tables
The system SHALL execute `SELECT` and `VALUES` statements that do not
reference a stored table and SHALL return every result as named, typed
columns and rows. A `SELECT` SHALL consist of `SELECT`, optionally `DISTINCT` or `ALL` (see
"SELECT DISTINCT"), a select list (expressions, `*`, `t.*`, each expression
optionally aliased with or without `AS`), an optional `FROM` with exactly one
table reference, and an optional `WHERE`. A `SELECT` or `VALUES` query,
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

### Requirement: Comparison, boolean logic and NULL semantics
The comparison operators `=`, `<>`, `!=`, `<`, `<=`, `>`, `>=` SHALL compare
numeric values numerically across `INTEGER`, `BIGINT`, `DECIMAL` and
`DOUBLE` (where NaN, which a Parquet file can hold, SHALL equal NaN and
compare greater than every other `DOUBLE` value, and -0.0 SHALL equal 0.0),
`VARCHAR` values by byte order of their UTF-8 encoding (Unicode
code point order), and `BOOLEAN` values with `false < true`. The system SHALL
apply SQL three-valued logic: comparisons and arithmetic with NULL yield
NULL; `IS NULL` and `IS NOT NULL` yield `true` or `false`; `AND`, `OR` and
`NOT` follow the SQL truth tables; `WHERE` keeps only rows whose condition is
`true`. Operator precedence SHALL be, from tightest: `::`, unary `-`/`+`,
`* / // %`, `+ -`, `||`, `[NOT] BETWEEN` and `[NOT] IN` (see "BETWEEN
and IN lists"), comparisons, `IS [NOT] NULL`, `NOT`, `AND`, `OR`.
A `WHERE` condition that is not `BOOLEAN` SHALL fail with category `type`.

#### Scenario: Comparison with NULL
- **WHEN** the query `SELECT NULL = NULL AS eq, NULL IS NULL AS isnull, 1 + NULL AS sum` is executed
- **THEN** the result is one row with `eq = NULL`, `isnull = true`, `sum = NULL`

#### Scenario: Three-valued logic
- **WHEN** `SELECT NULL AND false AS a, NULL AND true AS b, NULL OR true AS c, NULL OR false AS d, NOT CAST(NULL AS BOOLEAN) AS e` is executed
- **THEN** the row is `(false, NULL, true, NULL, NULL)`

#### Scenario: WHERE drops NULL conditions
- **WHEN** `SELECT x FROM (VALUES (1), (NULL), (3)) AS t(x) WHERE x <> 3` is executed
- **THEN** the only row is `1`

#### Scenario: Numbers compare numerically across types
- **WHEN** `SELECT 1.50 = 1.5 AS a, 2 < 2.5 AS b, CAST(0.5 AS DOUBLE) = 0.5 AS c` is executed
- **THEN** the row is `(true, true, true)`

#### Scenario: Strings compare by code point
- **WHEN** `SELECT 'B' < 'a' AS a, 'abc' < 'abd' AS b, 'ab' < 'abc' AS c` is executed
- **THEN** the row is `(true, true, true)`

#### Scenario: Precedence
- **WHEN** `SELECT 1 + 2 * 3 AS a, -2 * 3 AS b, 'x' || 1 + 2 AS c, NOT 1 = 2 AND 2 = 2 AS d` is executed
- **THEN** the row is `(7, -6, 'x3', true)`

#### Scenario: Precedence of BETWEEN and IN
- **WHEN** `SELECT 1 BETWEEN 0 AND 2 = true AS a, 'x' || 'a' IN ('xa') AS b, NOT 5 IN (1, 2) AS c, 2 BETWEEN 1 AND 3 AND false AS d` is executed
- **THEN** the row is `(true, true, true, false)`

#### Scenario: Non-boolean WHERE
- **WHEN** `SELECT 1 WHERE 1` is executed
- **THEN** an error with category `type` is returned

#### Scenario: NaN equals itself and sorts above every number
- **WHEN** `SELECT id, d = d AS self, d > 100 AS big, d <> 1.5 AS ne FROM 'testdata/nan.parquet'` is executed, where `d` holds 1.5, NaN and NULL and the file's statistics for `d` say min = max = 1.5 (writers leave NaN out)
- **THEN** the rows are `(1, true, false, false)`, `(2, true, true, true)`, `(3, NULL, NULL, NULL)`

## ADDED Requirements

### Requirement: BETWEEN and IN lists
`x BETWEEN a AND b` SHALL mean `x >= a AND x <= b`, and `x NOT BETWEEN a AND
b` SHALL mean `NOT (x BETWEEN a AND b)`, with the types, conversions and
NULL semantics of those comparisons; a lower bound above the upper bound
matches nothing (`BETWEEN SYMMETRIC` is not supported and fails with
category `syntax`). `x IN (e1, ..., en)` SHALL be `true` when `x = ei` is
`true` for some item, otherwise NULL when `x` or any item is NULL, otherwise
`false`; `x NOT IN (...)` SHALL be its negation, so a NULL among the items
makes `NOT IN` NULL for every value not in the list. Each item SHALL be
compared as `x = ei` would compare it (literals adapt, numbers widen, other
type mixes fail with category `type`). Items MAY be any expressions. An empty
list `IN ()` SHALL fail with category `syntax`.

#### Scenario: BETWEEN includes its bounds
- **WHEN** `SELECT x FROM (VALUES (1), (2), (3), (4), (NULL)) AS t(x) WHERE x BETWEEN 2 AND 3` and the same query with `NOT BETWEEN` are executed
- **THEN** the first returns `(2)`, `(3)` and the second `(1)`, `(4)`, each in that order

#### Scenario: BETWEEN with NULL and reversed bounds
- **WHEN** `SELECT 2 BETWEEN 3 AND 1 AS a, NULL BETWEEN 1 AND 2 AS b, 1 BETWEEN NULL AND 0 AS c, 1 BETWEEN NULL AND 2 AS d` is executed
- **THEN** the row is `(false, NULL, false, NULL)`

#### Scenario: IN with NULLs
- **WHEN** `SELECT 2 IN (1, NULL) AS a, 1 IN (1, NULL) AS b, 2 NOT IN (1, NULL) AS c, NULL IN (1) AS d, 3 NOT IN (1, 2) AS e` is executed
- **THEN** the row is `(NULL, true, NULL, NULL, true)`

#### Scenario: IN items are compared like =
- **WHEN** `SELECT 1 IN (1.0, 2) AS a, x IN ('2', '3') AS b FROM (VALUES (2)) AS t(x)` is executed
- **THEN** the row is `(true, true)`

#### Scenario: IN items are expressions
- **WHEN** `SELECT x FROM (VALUES (1, 2), (3, 5)) AS t(x, y) WHERE x + 1 IN (y, 10)` is executed
- **THEN** the only row is `(1)`

#### Scenario: Long IN lists
- **WHEN** `SELECT x FROM (VALUES (5), (17), (40), (NULL)) AS t(x) WHERE x IN (1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 17, 18, 19, 20)` and the same query with `NOT IN` and a `NULL` added to the list are executed
- **THEN** the first returns `(5)`, `(17)` in that order, and the second zero rows

#### Scenario: Invalid IN and BETWEEN
- **WHEN** `SELECT 1 IN ()`, `SELECT 1 BETWEEN SYMMETRIC 2 AND 0` and `SELECT x IN (1, 'abc') FROM (VALUES (1)) AS t(x)` are executed
- **THEN** the first two fail with category `syntax`, and the third with category `type` and a message containing `abc`

### Requirement: ORDER BY
`ORDER BY key [ASC | DESC] [NULLS FIRST | NULLS LAST], ...` SHALL return the
rows sorted by the keys from left to right; `ASC` is the default. Values
SHALL be ordered as the comparison operators order them (numbers
numerically, NaN above every other `DOUBLE` and equal to NaN, `VARCHAR` by
Unicode code point, `false` before `true`). NULLs SHALL sort after all
values in both directions unless `NULLS FIRST` is given (a deliberate
deviation from PostgreSQL, which puts NULLs first for `DESC`; DuckDB and
ClickHouse do the same as scratchdb). Rows equal in every key come in an
unspecified order. A key SHALL be resolved as:
- a bare integer literal: the output column at that position (1-based); a
  position outside the select list fails with category `binding` and a
  message containing the position;
- a bare name equal to an output column's name (see "Name matching"): that
  output column; a name matching several output columns that are not the
  same expression fails with category `binding` and a message containing
  `ambiguous`;
- otherwise an expression over the input columns and the select list's
  aliases, where an input column wins over an alias of the same name (a
  deliberate extension of PostgreSQL, which accepts aliases only as bare
  keys; DuckDB and SQLite do the same as scratchdb). Keys need not appear
  in the select list.
Any other constant key that is not an integer literal (`ORDER BY 'a'`)
SHALL fail with category `binding` and a message containing `ORDER BY`. An
error while evaluating a key SHALL fail the statement without a partial
result. The rows of a query without `ORDER BY` whose `FROM` is a sorted
derived table come in an unspecified order.

#### Scenario: NULLs sort last in both directions
- **WHEN** `SELECT x FROM (VALUES (2), (NULL), (1)) AS t(x) ORDER BY x` and the same query with `ORDER BY x DESC` are executed
- **THEN** the first returns `(1)`, `(2)`, `(NULL)` and the second `(2)`, `(1)`, `(NULL)`, each in that order

#### Scenario: NULLS FIRST and NULLS LAST
- **WHEN** the query `SELECT x FROM (VALUES (2), (NULL), (1)) AS t(x)` is executed with `ORDER BY x NULLS FIRST`, `ORDER BY x DESC NULLS FIRST` and `ORDER BY x ASC NULLS LAST`
- **THEN** they return `(NULL)`, `(1)`, `(2)`; `(NULL)`, `(2)`, `(1)`; and `(1)`, `(2)`, `(NULL)`, each in that order

#### Scenario: Several keys
- **WHEN** `SELECT x, y FROM (VALUES (1, 'b'), (2, 'a'), (1, 'a')) AS t(x, y) ORDER BY x DESC, y` is executed
- **THEN** the rows are `(2, 'a')`, `(1, 'a')`, `(1, 'b')` in that order

#### Scenario: Order of each type
- **WHEN** `SELECT s FROM (VALUES ('b'), ('B'), ('a'), ('ä'), ('10'), ('9')) AS t(s) ORDER BY s`, `VALUES (true), (NULL), (false) ORDER BY 1` and `SELECT id FROM 'testdata/nan.parquet' ORDER BY d DESC` are executed
- **THEN** they return `'10'`, `'9'`, `'B'`, `'a'`, `'b'`, `'ä'`; `false`, `true`, `NULL`; and `(2)`, `(1)`, `(3)`, each in that order

#### Scenario: Positions and output names
- **WHEN** `SELECT x AS k, y FROM (VALUES (1, 'b'), (2, 'a')) AS t(x, y) ORDER BY 2` and the same query with `ORDER BY k DESC` are executed
- **THEN** each returns `(2, 'a')`, `(1, 'b')` in that order

#### Scenario: Aliases inside key expressions
- **WHEN** `SELECT x * 10 AS r FROM (VALUES (1), (3), (2)) AS t(x) ORDER BY r % 3` is executed
- **THEN** the rows are `(30)`, `(10)`, `(20)` in that order

#### Scenario: An alias and an input column of the same name
- **WHEN** `SELECT -x AS x FROM (VALUES (1), (2), (3)) AS t(x) ORDER BY x` and the same query with `ORDER BY x + 0` are executed
- **THEN** the first returns `(-3)`, `(-2)`, `(-1)` (the output column) and the second `(-1)`, `(-2)`, `(-3)` (the input column), each in that order

#### Scenario: Keys outside the select list
- **WHEN** `SELECT x FROM (VALUES (1, 'b'), (2, 'a')) AS t(x, y) ORDER BY y` is executed
- **THEN** the result has the single column `x` and the rows `(2)`, `(1)` in that order

#### Scenario: Repeated output names
- **WHEN** `SELECT x, x FROM (VALUES (1), (2)) AS t(x) ORDER BY x DESC` and `SELECT x AS a, y AS a FROM (VALUES (1, 2)) AS t(x, y) ORDER BY a` are executed
- **THEN** the first returns `(2, 2)`, `(1, 1)` in that order, and the second fails with category `binding` and a message containing `ambiguous`

#### Scenario: Invalid keys
- **WHEN** `SELECT x FROM (VALUES (1)) AS t(x) ORDER BY 3`, `SELECT x FROM (VALUES (1)) AS t(x) ORDER BY 'a'` and `SELECT x FROM (VALUES (1)) AS t(x) ORDER BY nope` are executed
- **THEN** each fails with category `binding`, with messages containing `3`, `ORDER BY` and `nope` respectively

#### Scenario: A failing key
- **WHEN** `SELECT x FROM (VALUES (1), (2)) AS t(x) ORDER BY 10 / (x - 1)` is executed
- **THEN** an error with category `execution` is returned and no rows are returned

#### Scenario: Sorting VALUES and derived tables
- **WHEN** `VALUES (2), (1) ORDER BY 1` and `SELECT column1 * 10 AS y FROM (VALUES (3), (1), (2) ORDER BY 1 DESC LIMIT 2) AS t ORDER BY y` are executed
- **THEN** the first returns `(1)`, `(2)` and the second `(20)`, `(30)`, each in that order

#### Scenario: Sorting across batches and row groups
- **WHEN** `SELECT n FROM 'testdata/many_rows.parquet' ORDER BY n % 2500 DESC, n LIMIT 4` is executed, and a sort without `LIMIT` over more rows than one batch is run
- **THEN** the query returns `(2499)`, `(4999)`, `(2498)`, `(4998)` in that order, and the full sort returns every row in key order

### Requirement: LIMIT and OFFSET
A query SHALL accept, at its end, `LIMIT n`, `OFFSET m`, both in either order, or the
standard `OFFSET m {ROW | ROWS} FETCH {FIRST | NEXT} [n] {ROW | ROWS} ONLY`
(`n` defaults to 1). The query SHALL skip the first `m` rows of its result
(after `ORDER BY`, if any) and return at most `n` of the rest. `n` and `m`
SHALL be constant expressions, converted as by `CAST(... AS BIGINT)` (so
`2.5` means 3 and `'2'` means 2); `LIMIT ALL` and a NULL limit mean no
limit, a NULL offset means 0. A negative value SHALL fail with category
`binding` and a message containing `LIMIT` or `OFFSET`; a column reference
SHALL fail with category `binding`; text that is not a number SHALL fail
with category `type`. MySQL's `LIMIT m, n` SHALL fail with category
`syntax` and a hint containing `OFFSET`; `LIMIT n%`, `FETCH ... WITH TIES`,
and combining `LIMIT` with `FETCH` SHALL fail with category `syntax`.

#### Scenario: Limits and offsets
- **WHEN** `SELECT x FROM (VALUES (1), (2), (3), (4)) AS t(x) ORDER BY x` is executed with `LIMIT 2`, `LIMIT 2 OFFSET 1`, `OFFSET 1 LIMIT 2`, `OFFSET 3`, `OFFSET 1 ROWS FETCH FIRST 2 ROWS ONLY` and `FETCH NEXT ROW ONLY`
- **THEN** they return `(1)`, `(2)`; `(2)`, `(3)`; `(2)`, `(3)`; `(4)`; `(2)`, `(3)`; and `(1)`, each in that order

#### Scenario: No limit and empty results
- **WHEN** `SELECT x FROM (VALUES (1), (2)) AS t(x)` is executed with `LIMIT ALL`, `LIMIT NULL`, `LIMIT 0` and `OFFSET 5`
- **THEN** the first two return `(1)`, `(2)` in that order, and the last two return zero rows with the column `x`

#### Scenario: Limits are constant expressions
- **WHEN** `SELECT x FROM (VALUES (1), (2), (3), (4)) AS t(x) ORDER BY x` is executed with `LIMIT 1 + 1`, `LIMIT 2.5` and `LIMIT '2'`
- **THEN** they return `(1)`, `(2)`; `(1)`, `(2)`, `(3)`; and `(1)`, `(2)`, each in that order

#### Scenario: LIMIT without ORDER BY keeps input order
- **WHEN** `VALUES (3), (1), (2) LIMIT 2` is executed
- **THEN** the rows are `(3)`, `(1)` in that order

#### Scenario: LIMIT in a derived table
- **WHEN** `SELECT x * 10 AS y FROM (SELECT x FROM (VALUES (3), (1), (2)) AS t(x) ORDER BY x DESC LIMIT 2) AS s ORDER BY y` is executed
- **THEN** the rows are `(20)`, `(30)` in that order

#### Scenario: Invalid limits
- **WHEN** the query `SELECT x FROM (VALUES (1)) AS t(x)` is executed with `LIMIT -1`, `OFFSET -1`, `LIMIT x`, `LIMIT 'abc'`, `LIMIT 1, 2`, `LIMIT 50%` and `LIMIT 1 FETCH FIRST 1 ROW ONLY`
- **THEN** they fail with category `binding` (message containing `LIMIT`), `binding` (message containing `OFFSET`), `binding` (message containing `x`), `type` (message containing `abc`), `syntax` (hint containing `OFFSET`), `syntax` and `syntax` respectively

### Requirement: SELECT DISTINCT
`SELECT DISTINCT` SHALL return each distinct row of the select list once;
`SELECT ALL` (the default) keeps duplicates. Two rows SHALL be duplicates
when every column is not distinct: NULL equals NULL, NaN equals NaN, -0.0
equals 0.0. Without `ORDER BY` the rows come in an unspecified order. With
`DISTINCT`, every `ORDER BY` key SHALL be an output column by position or
name, or an expression identical to a select-list expression; any other key
SHALL fail with category `binding` and a message containing `DISTINCT`
(as PostgreSQL; DuckDB instead sorts by an arbitrary row's value).

#### Scenario: Duplicates and NULLs
- **WHEN** `SELECT DISTINCT x FROM (VALUES (1), (NULL), (1), (NULL), (2)) AS t(x) ORDER BY x` is executed
- **THEN** the rows are `(1)`, `(2)`, `(NULL)` in that order

#### Scenario: Several columns
- **WHEN** `SELECT DISTINCT x, y FROM (VALUES (1, 'a'), (1, 'b'), (1, 'a')) AS t(x, y) ORDER BY y` and `SELECT ALL x FROM (VALUES (1), (1)) AS t(x)` are executed
- **THEN** the first returns `(1, 'a')`, `(1, 'b')` in that order, and the second `(1)`, `(1)`

#### Scenario: Zeros of both signs are one row
- **WHEN** `SELECT x = 0 AS z FROM (SELECT DISTINCT x FROM (VALUES (CAST('0' AS DOUBLE)), (CAST('-0' AS DOUBLE))) AS t(x)) AS s` is executed
- **THEN** the only row is `(true)`

#### Scenario: NaN rows are one row
- **WHEN** a `DISTINCT` over several NaN values of a `DOUBLE` column is run
- **THEN** one NaN row is returned

#### Scenario: ORDER BY with DISTINCT
- **WHEN** `SELECT DISTINCT x + 1 AS a FROM (VALUES (1), (2), (1)) AS t(x) ORDER BY x + 1 DESC` and `SELECT DISTINCT x FROM (VALUES (1, 3), (2, 2), (1, 1)) AS t(x, y) ORDER BY y` are executed
- **THEN** the first returns `(3)`, `(2)` in that order, and the second fails with category `binding` and a message containing `DISTINCT`
