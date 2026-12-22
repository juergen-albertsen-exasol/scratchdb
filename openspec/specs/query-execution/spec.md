# query-execution Specification

## Purpose
How SQL statements execute through the shared session layer: results as
named, typed columns and rows; literals, types and their conversions;
arithmetic, comparison and SQL NULL semantics; the dialect rules (exact
decimals, `/` that never truncates, 64-bit integer arithmetic, quoted
literals that adapt to their context, case-insensitive names); and errors
with a stable category (`syntax`, `binding`, `type`, `execution`, `io`,
`constraint`, `resources`, `internal`) and an optional hint, reported the
same way by every interface. Queries read literals, derived tables,
Parquet files (capability `parquet-reader`) and tables (capability
`table-storage`), also joined to each other;
`openspec/reference/query-execution` holds the rest of the target.
## Requirements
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

### Requirement: Literals and their types
The system SHALL support the types `BOOLEAN`, the numeric types of the
`sql-types` spec ("Numeric types": `TINYINT`, `SMALLINT`, `INTEGER`,
`BIGINT`, `REAL`, `DOUBLE`, `DECIMAL(p,s)`), `VARCHAR` (UTF-8 text), `BYTEA`
(binary strings, see the `sql-types` spec, "Binary strings"), `UUID`
(see the `sql-types` spec, "UUID type"), list types
`T[]` (see the `sql-types` spec, "List values" and "List literals"), the
date and time types of the `sql-types` spec (`DATE`, `TIME`, `TIMESTAMP`,
`INTERVAL`), and the type `NULL` of the `NULL` literal; `typeof(expr)`
reports their names (see the `sql-types` spec, "typeof function").
Literals SHALL have these types:
- an integer literal is `BIGINT`; if it does not fit in 64 bits, it is
  `DECIMAL(p,0)` with p its number of digits; more than 38 digits is an
  error with category `type` containing the literal;
- a literal with a decimal point is `DECIMAL(p,s)`, with s the digits after
  the point and p = s + the digits before the point (at least 1, leading
  zeros ignored); more than 38 digits is an error with category `type`;
- a literal with an exponent (`1e20`, `2.5E-3`) is `DOUBLE`;
- `TRUE` and `FALSE` are `BOOLEAN`; `NULL` has the type `NULL`;
- a quoted string literal (`'it''s'`, with `''` for a quote) is `VARCHAR`
  unless its context gives it another type (see "Literals adapt to their
  context");
- `X'...'` (the letter in either case, directly before the quote) is a
  `BYTEA` of the bytes its hexadecimal digits give, two digits per byte,
  digits in either case (`X'AB01'`, `x'ab01'`); an odd number of digits
  or another character between the quotes SHALL fail with category
  `syntax` (decided 2026-12-04: the SQL standard's binary literal, read as
  binary by DuckDB 2.0.1 and SQLite (tested) and MySQL (from
  documentation); **deviation**: PostgreSQL 18 reads it as a `BIT`
  string, tested, a type scratchdb does not have);
- `DATE '...'`, `TIME '...'` and `TIMESTAMP '...'` are constants of that
  type (see the `sql-types` spec, "Date and time text"), and the forms of
  "Interval literals" in the `sql-types` spec are `INTERVAL`.
SQL text SHALL be valid UTF-8; otherwise the statement fails with category
`syntax`.

#### Scenario: Numeric literal types
- **WHEN** `SELECT typeof(1), typeof(9223372036854775808), typeof(1.5), typeof(0.3), typeof(123.456), typeof(1e20)` is executed
- **THEN** the row is `('BIGINT', 'DECIMAL(19,0)', 'DECIMAL(2,1)', 'DECIMAL(2,1)', 'DECIMAL(6,3)', 'DOUBLE')`

#### Scenario: Other literal types
- **WHEN** `SELECT typeof(true), typeof('a'), typeof(NULL), typeof(CAST(1 AS INTEGER))` is executed
- **THEN** the row is `('BOOLEAN', 'VARCHAR', 'NULL', 'INTEGER')`

#### Scenario: Decimal literals are exact
- **WHEN** `SELECT 0.1 + 0.2 = 0.3 AS eq, 0.1 + 0.2 AS s` is executed
- **THEN** the row is `(true, 0.3)`

#### Scenario: Literal with too many digits
- **WHEN** `SELECT 123456789012345678901234567890123456789` (39 digits) is executed
- **THEN** an error with category `type` is returned and its message contains `123456789012345678901234567890123456789`

#### Scenario: Date and time literal types
- **WHEN** `SELECT typeof(DATE '2024-01-01'), typeof(TIME '10:00'), typeof(TIMESTAMP '2024-01-01 10:00'), typeof(INTERVAL '1 day'), typeof(INTERVAL 1 DAY), typeof(INTERVAL '1' DAY)` is executed
- **THEN** the row is `('DATE', 'TIME', 'TIMESTAMP', 'INTERVAL', 'INTERVAL', 'INTERVAL')`

#### Scenario: Quotes inside strings
- **WHEN** `SELECT 'it''s' AS s, length('it''s') AS n` is executed
- **THEN** the row is `('it''s', 4)`, i.e. the text `it's` and `4`

#### Scenario: Binary literals
- **WHEN** `SELECT X'AB01' AS a, x'ab01' AS b, X'' AS c, typeof(X'00') AS t` is executed, and then `SELECT X'ABC'` and `SELECT X'GG'`
- **THEN** the row is `('\xab01', '\xab01', '\x', 'BYTEA')`, and the other two fail with category `syntax`

#### Scenario: X is still a name before a space
- **WHEN** `SELECT x 'a' FROM (VALUES (1)) AS t(x)` is executed
- **THEN** an error with category `syntax` is returned, and `SELECT x FROM (VALUES (X'01')) AS t(x)` returns `('\x01')`

### Requirement: Arithmetic
The operators `+`, `-`, `*`, `/`, `//`, `%` and unary `-`/`+` SHALL apply to
numeric types with these result types, where `TINYINT` counts as
`DECIMAL(3,0)`, `SMALLINT` as `DECIMAL(5,0)`, `INTEGER` as `DECIMAL(10,0)`
and `BIGINT` as `DECIMAL(19,0)` in decimal rules:
- integer operands (`TINYINT`, `SMALLINT`, `INTEGER`, `BIGINT`) of
  `+ - * %` and of unary `-` give `BIGINT` (64-bit arithmetic; narrower
  integers widen), where PostgreSQL and DuckDB keep the operands' type
  (tested);
- if either operand is `REAL` or `DOUBLE`, `+ - * / %` give `DOUBLE`: a
  `REAL` widens (decided 2026-12-03). PostgreSQL keeps `REAL + REAL` as
  `REAL`, and DuckDB keeps `REAL` with integers and decimals too (tested);
- otherwise, with a `DECIMAL` operand: `+` and `-` give scale
  s = max(s1, s2) and precision max(p1 − s1, p2 − s2) + s + 1; `*` gives
  scale s1 + s2 and precision p1 + p2; `%` gives scale max(s1, s2);
- `/` never truncates: for integer and decimal operands it gives `DECIMAL`
  with scale s = max(s1, min(s1 + 6, 12)) and precision (p1 − s1) + s2 + s,
  rounding the last digit half away from zero;
- `//` is truncating integer division (toward zero) and accepts only
  integer operands, giving `BIGINT`; other operands fail with category
  `type` and a message containing `//`;
- `%` takes the sign of the dividend.
Precision is capped at 38; a scale above 38 fails with category `type`. A
result that does not fit its type (beyond 64 bits for `BIGINT`, beyond 38
digits for `DECIMAL`, infinite for `DOUBLE`) SHALL fail with category
`execution`, a message containing `overflow` and the expression, and a hint
containing `CAST`. Division (`/`, `//`, `%`) by zero, for every numeric type,
SHALL fail with category `execution`, a message containing `division by
zero` and the expression, and a hint containing `NULLIF`. Arithmetic on a
non-numeric typed operand SHALL fail with category `type` and a message
containing the operator and both type names, except for the operators on
dates, times and intervals in the `sql-types` spec ("Date and time
arithmetic").

#### Scenario: Division never truncates
- **WHEN** `SELECT 7 / 2 AS a, 7.0 / 2 AS b, 1.0 / 3 AS c, 0.3 / 3 = 0.1 AS d, typeof(7 / 2) AS t` is executed
- **THEN** the row is `(3.500000, 3.5000000, 0.3333333, true, 'DECIMAL(25,6)')`

#### Scenario: Integer division and remainder
- **WHEN** `SELECT 7 // 2 AS a, -7 // 2 AS b, -7 % 2 AS c, 7.5 % 2 AS d` is executed
- **THEN** the row is `(3, -3, -1, 1.5)`

#### Scenario: Integer arithmetic is 64-bit
- **WHEN** `SELECT CAST(2147483647 AS INTEGER) + CAST(1 AS INTEGER) AS a, typeof(CAST(1 AS INTEGER) * 2) AS t` is executed
- **THEN** the row is `(2147483648, 'BIGINT')`

#### Scenario: Decimal result types
- **WHEN** `SELECT 1.5 * 2.25 AS a, typeof(1.5 * 2.25) AS t, 1.50 + 1 AS b, typeof(0.1 + 0.2) AS u` is executed
- **THEN** the row is `(3.375, 'DECIMAL(5,3)', 2.50, 'DECIMAL(3,1)')`

#### Scenario: DOUBLE operands give DOUBLE
- **WHEN** `SELECT CAST(1 AS DOUBLE) / 4 AS a, typeof(1.5 + CAST(1 AS DOUBLE)) AS t` is executed
- **THEN** the row is `(0.25, 'DOUBLE')`

#### Scenario: Integer overflow
- **WHEN** `SELECT 9223372036854775807 + 1` is executed
- **THEN** an error with category `execution` is returned and its message contains `overflow` and `CAST`

#### Scenario: Division by zero
- **WHEN** `SELECT x / 0 FROM (VALUES (1)) AS t(x)` is executed, and then `SELECT 1.5 // 0`, `SELECT 5 % 0` and `SELECT CAST(1 AS DOUBLE) / 0`
- **THEN** the first fails with category `execution` and a message containing `division by zero` (case-insensitive) and `NULLIF`; `1.5 // 0` fails with category `type` (`//` needs integers); `5 % 0` and the `DOUBLE` division fail like the first

#### Scenario: NULLIF avoids the error
- **WHEN** `SELECT x / NULLIF(y, 0) AS q FROM (VALUES (1, 0), (4, 2)) AS t(x, y)` is executed
- **THEN** the rows are `NULL` and `2.000000`

#### Scenario: Arithmetic on text
- **WHEN** `SELECT x + 1 FROM (VALUES ('a')) AS t(x)` is executed
- **THEN** an error with category `type` is returned and its message contains `+`, `VARCHAR` and `BIGINT`

#### Scenario: Small integers and REAL widen
- **WHEN** `SELECT CAST(127 AS TINYINT) + CAST(1 AS TINYINT) AS a, typeof(CAST(1 AS SMALLINT) * CAST(2 AS SMALLINT)) AS b, typeof(-CAST(1 AS TINYINT)) AS c, typeof(CAST(1 AS REAL) + CAST(1 AS REAL)) AS d, CAST(0.1 AS REAL) * 3 AS e, typeof(CAST(7 AS TINYINT) / CAST(2 AS TINYINT)) AS f, CAST(7 AS SMALLINT) // 2 AS g` is executed
- **THEN** the row is `(128, 'BIGINT', 'BIGINT', 'DOUBLE', 0.30000000447034836, 'DECIMAL(9,6)', 3)`

#### Scenario: Arithmetic on a date with a number
- **WHEN** `SELECT DATE '2024-01-01' * 2` is executed
- **THEN** an error with category `type` is returned and its message contains `*`, `DATE` and `BIGINT`

#### Scenario: REAL division by zero
- **WHEN** `SELECT CAST(1 AS REAL) / 0` is executed
- **THEN** an error with category `execution` is returned and its message contains `division by zero` (case-insensitive)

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

### Requirement: Literals adapt to their context
A quoted string literal SHALL take the type its context needs, in
comparisons, arithmetic, `CASE` branches and function arguments alike: next
to an operand of type T it is read as a T literal, and if its text is not a
valid T value the statement fails with category `type` and a message
containing the text. `NULL` likewise takes the type its context needs. The
values of one `VALUES` column are each other's context: their common type
decides, and a column of only quoted literals is `VARCHAR`. A literal whose
context gives no type (`SELECT '5'`) is `VARCHAR`. Next to a
`DATE`, `TIME`, `TIMESTAMP` or `INTERVAL` it is read as a literal of that
type, except as an operand of `+` or `-` next to a `DATE`, `TIMESTAMP` or
`TIME`, where it is an `INTERVAL` (see the `sql-types` spec, "Date and time
arithmetic"). Typed
values SHALL never convert implicitly between type families (numbers,
`VARCHAR`, `BOOLEAN`, dates and timestamps, `TIME`, `INTERVAL`): such a mix
fails with category `type`, with a message containing both type names and
the hint `CAST`; `BYTEA`, `UUID` and each list type are families of their
own (see the `sql-types` spec, "Binary strings", "UUID type" and "List
values"). Next to a `BYTEA` a quoted literal is read as `BYTEA` text (see
the `sql-types` spec, "Binary string text"), next to a `UUID` as `UUID`
text (see the `sql-types` spec, "UUID text"). Within the numbers, values
widen to their common type (see the `sql-types` spec, "Numeric types"):
`TINYINT` to `SMALLINT` to `INTEGER` to `BIGINT` to `DECIMAL` to `DOUBLE`,
and `REAL` to `DOUBLE`; a `DATE` widens to `TIMESTAMP`. `||` of two `BYTEA` operands (a quoted literal next to a `BYTEA` is one)
SHALL concatenate their bytes into a `BYTEA`. Otherwise `||` SHALL accept
one non-`VARCHAR` operand and use its value text (a typed `VARCHAR` next
to a `BYTEA` gives text with the hex text of the bytes); `||` with no
`VARCHAR` operand fails with category `type`. `||` of two lists SHALL
concatenate them (see "List functions"); `||` of a list and anything but
a list or `NULL` SHALL fail with category `type` and a hint naming
`list_append`.

#### Scenario: Literal adapts in comparison and arithmetic
- **WHEN** `SELECT 1 = '1' AS a, 1 + '5' AS b, 1.5 + '2.25' AS c, true = 'yes' AS d` is executed
- **THEN** the row is `(true, 6, 3.75, true)`

#### Scenario: Literals in a VALUES column
- **WHEN** `SELECT x + 1 AS y, typeof(x) AS t FROM (VALUES (1), ('2')) AS t(x)` is executed
- **THEN** the rows are `(2, 'BIGINT')` and `(3, 'BIGINT')`

#### Scenario: Invalid literal for its context
- **WHEN** `SELECT 1 = 'abc'` is executed
- **THEN** an error with category `type` is returned and its message contains `abc`

#### Scenario: Typed values do not convert
- **WHEN** `SELECT x = s FROM (VALUES (1, '1')) AS t(x, s)` is executed
- **THEN** an error with category `type` is returned and its message contains `BIGINT`, `VARCHAR` and `CAST`

#### Scenario: Concatenation with a number
- **WHEN** `SELECT 'a' || 1 AS a, 'v' || 1.50 AS b, NULL || 'x' AS c` is executed
- **THEN** the row is `('a1', 'v1.50', NULL)`

#### Scenario: Literals adapt to dates and times
- **WHEN** `SELECT d FROM (VALUES (DATE '2024-01-01'), (DATE '2024-02-01')) AS t(d) WHERE d >= '2024-01-15'`, `SELECT typeof(x) AS t FROM (VALUES ('2024-01-01'), (DATE '2024-02-01')) AS v(x) LIMIT 1`, `SELECT i FROM (VALUES (INTERVAL '1 day'), (INTERVAL '2 days')) AS t(i) WHERE i IN ('48 hours')` and `SELECT TIME '10:00' < '9:30' AS a` are executed
- **THEN** they return `('2024-02-01')`; `('DATE')`; `('2 days')`; and `(false)`

#### Scenario: Dates and text do not mix
- **WHEN** `SELECT DATE '2024-01-01' = 'yesterday'` and `SELECT d = s FROM (VALUES (DATE '2024-01-01', '2024-01-01')) AS t(d, s)` are executed
- **THEN** the first fails with category `type` and a message containing `yesterday`, and the second with category `type` and a message containing `DATE`, `VARCHAR` and `CAST`

#### Scenario: Literals adapt to the small types
- **WHEN** `SELECT CAST(1 AS TINYINT) = '1' AS a, CAST(1.1 AS REAL) = '1.1' AS b, CAST(1.1 AS REAL) = 1.1 AS c, typeof(coalesce(CAST(1 AS SMALLINT), '2')) AS d` is executed, and then `SELECT CAST(1 AS TINYINT) = '300'`
- **THEN** the row is `(true, true, false, 'SMALLINT')`, and the second fails with category `type` and a message containing `300`

#### Scenario: Literals adapt to UUIDs
- **WHEN** `SELECT u FROM (VALUES (CAST('00000000-0000-0000-0000-000000000002' AS UUID)), ('00000000-0000-0000-0000-000000000001')) AS t(u) ORDER BY u` and `SELECT typeof(x) FROM (VALUES (CAST(NULL AS UUID)), ('00000000-0000-0000-0000-000000000001')) AS t(x) LIMIT 1` are executed
- **THEN** the first returns `('00000000-0000-0000-0000-000000000001')`, `('00000000-0000-0000-0000-000000000002')` in that order, and the second `('UUID')`

#### Scenario: Literals adapt to binary strings
- **WHEN** `SELECT b FROM (VALUES (X'01'), (X'AB')) AS t(b) WHERE b = '\xab'`, `SELECT typeof(x) AS t FROM (VALUES ('abc'), (X'01')) AS v(x) LIMIT 1` and `SELECT s || X'AB' AS c FROM (VALUES ('id: ')) AS t(s)` are executed
- **THEN** they return `('\xab')`; `('BYTEA')`; and `('id: \xab')`

#### Scenario: Concatenation of lists
- **WHEN** `SELECT [1, 2] || [3] AS a, [1] || NULL AS b` and then `SELECT [1] || 2` and `SELECT 'a' || [1]` are executed
- **THEN** the row is `([1, 2, 3], NULL)`, and the other two fail with category `type` and a hint containing `list_append`

### Requirement: CASE and conditional functions
A `CASE` expression SHALL return, for `CASE WHEN c THEN v ... [ELSE e] END`
and `CASE x WHEN w THEN v ... [ELSE e] END`, the value of the first branch whose condition is `true`
(simple `CASE` compares with `=`), or the `ELSE` value, or NULL without
`ELSE`. Their result type, and the result types of `coalesce` and `nullif`,
SHALL be the common type of the branch values by the rules of "Literals adapt
to their context"; branch values of different type families fail with
category `type`. A searched `CASE` condition that is not `BOOLEAN` SHALL fail
with category `type`. `coalesce(a, b, ...)` (at least one argument) SHALL
return its first non-NULL argument; `nullif(a, b)` SHALL return NULL if
`a = b` is `true`, otherwise `a`.

#### Scenario: Searched and simple CASE
- **WHEN** `SELECT CASE WHEN x > 1 THEN 'big' ELSE 'small' END AS a, CASE x WHEN 1 THEN 'one' END AS b FROM (VALUES (1), (2)) AS t(x)` is executed
- **THEN** the rows are `('small', 'one')` and `('big', NULL)`

#### Scenario: CASE result type is the common type
- **WHEN** `SELECT typeof(CASE WHEN true THEN 1 ELSE 2.5 END) AS t, CASE WHEN true THEN 1 ELSE 2.5 END AS v` is executed
- **THEN** the row is `('DECIMAL(20,1)', 1.0)`

#### Scenario: coalesce and nullif
- **WHEN** `SELECT coalesce(NULL, NULL, 3) AS a, coalesce(NULL, 'x') AS b, nullif(1, 1) AS c, nullif(1, 2) AS d` is executed
- **THEN** the row is `(3, 'x', NULL, 1)`

#### Scenario: Branches of different type families
- **WHEN** `SELECT CASE WHEN true THEN 1 ELSE x END FROM (VALUES ('a')) AS t(x)` is executed
- **THEN** an error with category `type` is returned

### Requirement: Casts
`CAST(x AS t)` and `x::t` SHALL convert between all supported types, with
these type names: `BOOLEAN` (`BOOL`), the names of the numeric types in the
`sql-types` spec ("Numeric types"), where `DECIMAL(p,s)` and `NUMERIC(p,s)`
take their parameters as follows (`DECIMAL(p)` means scale 0; `DECIMAL`
alone means `DECIMAL(18,3)`), `VARCHAR` (`TEXT`, `STRING`), `BYTEA` (`BLOB`, `VARBINARY`, `BINARY`), `UUID`, and
the names of the date and time types in the `sql-types` spec ("Date and
time types"), and list type names `T[]` for any of them (see the `sql-types`
spec, "List type names and casts").
Conversions:
- between `VARCHAR` and `BYTEA`: as the `sql-types` spec says ("Binary
  string text"); surrounding whitespace is part of the text;
- from a list type to `VARCHAR`: the list text (see the `sql-types` spec,
  "List text"); from `VARCHAR` to a list type and between list types: as
  the `sql-types` spec says ("List type names and casts");
- between `VARCHAR` and `UUID`: as the `sql-types` spec says ("UUID
  text"); surrounding whitespace is refused;
- `BYTEA` and `UUID` convert to and from no other type, and list types to
  and from no other type than `VARCHAR` and list types, so such a cast
  SHALL fail with category `type` and a message containing both type
  names;
- from `VARCHAR` to the other types: surrounding whitespace is ignored; numbers are read in
  decimal or exponent notation; `BOOLEAN` accepts `true`, `false`, `t`, `f`,
  `yes`, `no`, `on`, `off`, `1`, `0` in any case;
- to `VARCHAR`: the value text (see "Value text");
- `REAL` and `DOUBLE` to an integer type round half to even; `DECIMAL` to
  an integer type or to a smaller scale rounds half away from zero;
  integers, decimals, `DOUBLE` and text to `REAL` round to the nearest
  `REAL`; integers to `BOOLEAN` give `false` for 0 and `true` otherwise,
  and back 0 and 1;
- from and to `DATE`, `TIME`, `TIMESTAMP` and `INTERVAL`: as the
  `sql-types` spec says ("Date and time text", "Interval type"); no
  conversions exist between them and numbers or `BOOLEAN`, so such a cast
  SHALL fail with category `type` and a message containing both type
  names;
- NULL converts to NULL of the target type.
Text that is not a valid value, and values out of the target type's range
(a finite value beyond the largest `REAL` included, as in PostgreSQL and
DuckDB, tested), SHALL fail with category `type` and a message containing
the value. An
unknown type name SHALL fail with category `binding` and a message containing
the name; `DECIMAL(p,s)` outside 1 ≤ p ≤ 38, 0 ≤ s ≤ p SHALL fail with
category `type`.

#### Scenario: Casts from text
- **WHEN** `SELECT CAST(' 42 ' AS INTEGER) AS a, '2.50'::DECIMAL(4,2) AS b, CAST('1e3' AS DOUBLE) AS c, CAST('Yes' AS BOOLEAN) AS d` is executed
- **THEN** the row is `(42, 2.50, 1000.0, true)`

#### Scenario: Rounding casts
- **WHEN** `SELECT CAST(CAST(2.5 AS DOUBLE) AS INTEGER) AS a, CAST(CAST(3.5 AS DOUBLE) AS INTEGER) AS b, CAST(2.5 AS INTEGER) AS c, CAST(-2.5 AS INTEGER) AS d, CAST(1.25 AS DECIMAL(3,1)) AS e` is executed
- **THEN** the row is `(2, 4, 3, -3, 1.3)`

#### Scenario: Invalid cast
- **WHEN** the query `SELECT CAST('abc' AS INTEGER)` is executed
- **THEN** an error with category `type` is returned and its message contains `abc`

#### Scenario: Out of range
- **WHEN** `SELECT CAST(3000000000 AS INTEGER)` is executed
- **THEN** an error with category `type` is returned and its message contains `3000000000`

#### Scenario: NULL casts and DECIMAL default
- **WHEN** `SELECT CAST(NULL AS INTEGER) AS a, typeof(CAST(NULL AS INTEGER)) AS t, typeof(CAST(1 AS DECIMAL)) AS u` is executed
- **THEN** the row is `(NULL, 'INTEGER', 'DECIMAL(18,3)')`

#### Scenario: Unknown type
- **WHEN** `SELECT CAST(1 AS WHATEVER)` is executed
- **THEN** an error with category `binding` is returned and its message contains `WHATEVER`

#### Scenario: Casts between numeric types
- **WHEN** `SELECT CAST(CAST(2.5 AS REAL) AS SMALLINT) AS a, CAST(CAST(3.5 AS REAL) AS TINYINT) AS b, CAST(' -128 ' AS TINYINT) AS c, CAST(1.1 AS REAL) AS d, CAST(CAST(16777217 AS BIGINT) AS REAL) AS e, CAST(CAST(1 AS TINYINT) AS BOOLEAN) AS f, CAST(true AS SMALLINT) AS g, CAST(CAST(-7 AS TINYINT) AS DECIMAL(4,1)) AS h` is executed
- **THEN** the row is `(2, 4, -128, 1.1, 16777216.0, true, 1, -7.0)`

#### Scenario: Casts of dates and times
- **WHEN** `SELECT CAST('2024-01-05' AS DATE) AS a, '1 day'::INTERVAL AS b, CAST(TIMESTAMP '2024-01-05 10:00' AS DATE) AS c, CAST(CAST(NULL AS DATE) AS TIMESTAMP) AS d, CAST(TIME '10:00' AS VARCHAR) AS e` is executed, and then `SELECT CAST(1 AS DATE)` and `SELECT CAST(true AS INTERVAL)`
- **THEN** the row is `('2024-01-05', '1 day', '2024-01-05', NULL, '10:00:00')`, and the other two fail with category `type`, with messages containing `BIGINT` and `DATE`, and `BOOLEAN` and `INTERVAL`

#### Scenario: Narrowing out of range
- **WHEN** `SELECT CAST(128 AS TINYINT)`, `SELECT CAST(CAST(40000 AS INTEGER) AS SMALLINT)`, `SELECT CAST('1e39' AS REAL)` and `SELECT CAST(CAST('1e300' AS DOUBLE) AS REAL)` are executed
- **THEN** each fails with category `type`, with messages containing `128`, `40000`, `1e39` and `1e+300` respectively

#### Scenario: UUID casts in both directions
- **WHEN** `SELECT CAST(CAST('{A0EEBC99-9C0B-4EF8-BB6D-6BB9BD380A11}' AS UUID) AS VARCHAR) AS a, 'a0eebc99-9c0b-4ef8-bb6d-6bb9bd380a11'::UUID AS b` is executed, and then `SELECT CAST(CAST('a0eebc99-9c0b-4ef8-bb6d-6bb9bd380a11' AS UUID) AS INTEGER)`
- **THEN** the row is `('a0eebc99-9c0b-4ef8-bb6d-6bb9bd380a11', 'a0eebc99-9c0b-4ef8-bb6d-6bb9bd380a11')`, and the second fails with category `type` and a message containing `UUID` and `INTEGER`

#### Scenario: Binary casts
- **WHEN** `SELECT CAST(CAST(X'6869' AS VARCHAR) AS BYTEA) AS a, 'ff'::BLOB AS b` is executed, and then `SELECT CAST(X'01' AS INTEGER)` and `SELECT CAST(1 AS BYTEA)`
- **THEN** the row is `('\x6869', '\x6666')`, and the other two fail with category `type`, with messages containing `BYTEA` and `INTEGER`, and `BIGINT` and `BYTEA`

### Requirement: String functions
`upper(s)` and `lower(s)` SHALL change every character that has a simple
case mapping in the Unicode Character Database (`UnicodeData.txt`, one
character to one character) and leave all other characters unchanged, so
`ß` stays `ß` and the result may have a different number of bytes than the
argument; `length(s)` SHALL return the number of Unicode
code points as `BIGINT`, and for a `BYTEA` argument the number of bytes.
All three SHALL return NULL for NULL and accept a `VARCHAR` argument or a
literal (`length` also a `BYTEA`); another typed argument fails with
category `type`. Function names SHALL match case-insensitively. An unknown function
SHALL fail with category `binding` and a message containing its name; a wrong
number of arguments SHALL fail with category `binding` and a message
containing the function name.

#### Scenario: Case and length
- **WHEN** `SELECT upper('aBc') AS u, LOWER('aBc') AS l, length('héllo') AS n, upper(NULL) AS z` is executed
- **THEN** the row is `('ABC', 'abc', 5, NULL)`

#### Scenario: Non-ASCII letters change case
- **WHEN** `SELECT upper('é') AS a, lower('ÉTÉ') AS b, upper('ß') AS c, lower('İ') AS d, upper('ǆ') AS e, lower('ǅ') AS f, upper('日本') AS g` is executed
- **THEN** the row is `('É', 'été', 'ß', 'i', 'Ǆ', 'ǆ', '日本')`

#### Scenario: Case mapping may change the byte length
- **WHEN** `SELECT upper('ı') AS a, octet_length('ı') AS b, octet_length(upper('ı')) AS c` is executed
- **THEN** the row is `('I', 2, 1)`

#### Scenario: Unknown function and wrong arguments
- **WHEN** `SELECT nosuchfn(1)`, then `SELECT upper('a', 'b')`, then `SELECT upper(1)` is executed
- **THEN** the first fails with category `binding` containing `nosuchfn`, the second with category `binding` containing `upper`, the third with category `type`

#### Scenario: Length of binary strings
- **WHEN** `SELECT length(X'C3A9') AS a, length(CAST(X'C3A9' AS VARCHAR)) AS b, length(CAST(NULL AS BYTEA)) AS c` is executed
- **THEN** the row is `(2, 6, NULL)`

### Requirement: Value text
A value shown as text SHALL be written as follows, wherever it is shown
(`CAST(... AS VARCHAR)`, `||`, and every interface's output):
- integers: decimal digits with a leading `-` when negative;
- `DECIMAL(p,s)`: exactly s digits after the point, at least one digit
  before it (`0.50`, `-1.50`, `3.500000`); s = 0 has no point;
- `DOUBLE`: the shortest digits that read back to the same value; plain
  notation with at least one digit after the point (`3.0`, `0.25`) when
  1e-4 ≤ |x| < 1e16, otherwise exponent notation with a sign and at least two
  exponent digits (`1e+16`, `1e-05`, `1.2345678901234568e+17`); zero is `0.0`;
- `REAL`: the shortest digits that read back to the same `REAL` value, in
  the notation of `DOUBLE` (`1.1`, `16777216.0`), as DuckDB prints it
  (tested);
- `BOOLEAN`: `true` or `false`;
- `DATE`, `TIME`, `TIMESTAMP`: as the `sql-types` spec says ("Date and
  time text": `2024-01-05`, `10:00:01.5`, `2024-01-05 10:00:00`);
- `INTERVAL`: as the `sql-types` spec says ("Interval type": `1 year 2
  months 3 days 04:05:06.5`);
- `VARCHAR`: the text itself;
- `BYTEA`: `\x` and two lower-case hexadecimal digits per byte, as the
  `sql-types` spec says ("Binary string text");
- `UUID`: 32 lower-case hexadecimal digits grouped 8-4-4-4-12 by hyphens,
  as the `sql-types` spec says ("UUID text");
- list types: the SQL literal form, as the `sql-types` spec says ("List
  text").
NULL has no text: `CAST(NULL AS VARCHAR)` is NULL, and each interface shows
NULL in its own way.

#### Scenario: Numbers as text
- **WHEN** `SELECT CAST(1.50 AS VARCHAR) AS a, CAST(-0.5 AS VARCHAR) AS b, CAST(CAST(3 AS DOUBLE) AS VARCHAR) AS c, CAST(CAST(0.1 AS DOUBLE) + CAST(0.2 AS DOUBLE) AS VARCHAR) AS d` is executed
- **THEN** the row is `('1.50', '-0.5', '3.0', '0.30000000000000004')`

#### Scenario: Exponent notation
- **WHEN** `SELECT CAST(1e15 AS VARCHAR) AS a, CAST(1e16 AS VARCHAR) AS b, CAST(0.0001e0 AS VARCHAR) AS c, CAST(1e-5 AS VARCHAR) AS d` is executed
- **THEN** the row is `('1000000000000000.0', '1e+16', '0.0001', '1e-05')`

#### Scenario: Booleans as text
- **WHEN** `SELECT CAST(true AS VARCHAR) AS a, 'is ' || false AS b` is executed
- **THEN** the row is `('true', 'is false')`

#### Scenario: Dates, times and intervals as text
- **WHEN** `SELECT CAST(DATE '2024-01-05' AS VARCHAR) AS a, 'at ' || TIME '10:00:01.50' AS b, CAST(TIMESTAMP '2024-01-05 10:00' AS VARCHAR) AS c, 'took ' || INTERVAL '1 day 2 hours' AS d` is executed
- **THEN** the row is `('2024-01-05', 'at 10:00:01.5', '2024-01-05 10:00:00', 'took 1 day 02:00:00')`

#### Scenario: REAL values as text
- **WHEN** `SELECT CAST(CAST(1.1 AS REAL) AS VARCHAR) AS a, CAST(CAST(3 AS REAL) AS VARCHAR) AS b, CAST(CAST(1e-5 AS REAL) AS VARCHAR) AS c, CAST(CAST(1e16 AS REAL) AS VARCHAR) AS d, CAST(CAST(16777217 AS REAL) AS VARCHAR) AS e, 'x' || CAST(-0.5 AS REAL) AS f, CAST(CAST(-128 AS TINYINT) AS VARCHAR) AS g` is executed
- **THEN** the row is `('1.1', '3.0', '1e-05', '1e+16', '16777216.0', 'x-0.5', '-128')`

#### Scenario: UUIDs as text
- **WHEN** `SELECT CAST(u AS VARCHAR) AS a, u AS b FROM 'testdata/uuid.parquet' WHERE n IN (1, 3)` is executed
- **THEN** the rows are `('a0eebc99-9c0b-4ef8-bb6d-6bb9bd380a11', 'a0eebc99-9c0b-4ef8-bb6d-6bb9bd380a11')`, `('ffffffff-ffff-ffff-ffff-ffffffffffff', 'ffffffff-ffff-ffff-ffff-ffffffffffff')` in that order

#### Scenario: Binary strings and lists as text
- **WHEN** `SELECT 'b=' || CAST(X'00FF' AS VARCHAR) AS a, CAST(s AS VARCHAR) AS b FROM 'testdata/lists.parquet' WHERE n = 1` is executed
- **THEN** the row is `('b=\x00ff', '[''a'', ''b c'']')`, i.e. the texts `b=\x00ff` and `['a', 'b c']`

### Requirement: Categorized errors
Every failed statement SHALL produce an error with exactly one category from
`syntax`, `binding`, `type`, `execution`, `io`, `constraint`, `conflict`,
`permission`, `cancelled`, `resources`, `internal`, and a message, and MAY carry a hint that says how to avoid the
error. Messages that concern a named object (table, column, function, type)
SHALL contain that name. A failed statement SHALL NOT
return a partial result. Running out of memory, and reaching the memory limit (capability
`memory-management`), SHALL fail with category `resources`; a defect in scratchdb itself SHALL be reported with category
`internal` rather than ending the process where it can be caught. A
transaction that cannot commit because of a concurrent transaction's change
SHALL fail with category `conflict` (capability `transactions`), which means
that retrying the transaction may succeed. A statement that needs a
privilege, ownership or the admin attribute the session's user lacks
SHALL fail with category `permission` (capability `privileges`). A
statement stopped while it runs (see "Cancelling statements") SHALL
fail with category `cancelled`.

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

#### Scenario: Conflict
- **WHEN** session A executes `BEGIN` and `CREATE TABLE c (a INTEGER)`, session B executes `CREATE TABLE c (b INTEGER)`, and session A executes `COMMIT`
- **THEN** the commit fails with category `conflict` and a message containing `c`

#### Scenario: Memory limit exceeded
- **WHEN** `SET GLOBAL memory_limit = '8MiB'` and `SELECT array_length(array_agg(generate_series)) FROM generate_series(1, 5000000)` are executed
- **THEN** the query fails with category `resources` and a message containing `memory limit`

#### Scenario: Permission
- **WHEN** the local CLI executes `CREATE USER alice PASSWORD 'pw'` and `CREATE TABLE t (a INTEGER)`, and a session signed in as `alice` executes `SELECT * FROM t`
- **THEN** it fails with category `permission` and a message containing `t`

#### Scenario: Cancelled
- **WHEN** `SET statement_timeout = '50ms'` and `SELECT count(*) FROM range(10000000000)` are executed
- **THEN** the query fails with category `cancelled` and a message containing `statement timeout`

### Requirement: Shared session layer
All interfaces SHALL execute SQL through one session layer, so that the same
SQL text produces the same result, column names, types and error categories
on every interface.

#### Scenario: Same result through library and CLI
- **WHEN** `SELECT 1 + 2 AS three` is executed through the session layer API and through `scratchdb -c` with `--format csv`
- **THEN** both return a single column `three` with the single value `3`

### Requirement: Result column names
Every result column SHALL have a name. A column produced by an alias takes the
alias as written; a plain column reference takes the column's name as it was
defined. Any other select-list expression SHALL be named after its SQL text
exactly as written, with each run of whitespace collapsed to one space. If a
name produced this way repeats an earlier output name in the same select list,
it SHALL get the suffix `_1`, the next repeat `_2`, and so on. These rules
apply to every `SELECT`, including subqueries.

#### Scenario: Expressions are named after their text
- **WHEN** `SELECT 1 + 2, upper('a'), x * 2 FROM (VALUES (1)) AS t(x)` is executed
- **THEN** the result columns are named `1 + 2`, `upper('a')`, `x * 2` and the row is `(3, 'A', 2)`

#### Scenario: Text is kept as written, whitespace collapsed
- **WHEN** the text `SELECT UPPER(  'a'  ),  1`, a line break, and `+   2` is executed as one statement
- **THEN** the result columns are named `UPPER( 'a' )` and `1 + 2`

#### Scenario: Aliases and column references keep their names
- **WHEN** `SELECT x, t.y, x + 1 AS z FROM (VALUES (1, 2)) AS t(x, y)` is executed
- **THEN** the result columns are named `x`, `y`, `z`

#### Scenario: Repeated expression names get suffixes
- **WHEN** `SELECT 1 + 1, 1 + 1, 1 + 1` is executed
- **THEN** the result columns are named `1 + 1`, `1 + 1_1`, `1 + 1_2`

#### Scenario: Inner names can be referenced
- **WHEN** `SELECT "x + 1" FROM (SELECT x + 1 FROM (VALUES (1)) AS t(x)) AS s` is executed
- **THEN** the result is one column named `x + 1` with the single value `2`

### Requirement: Name matching
Names (columns, derived-table aliases, functions) SHALL match
case-insensitively, quoted (`"Name"`) or not, and SHALL keep their spelling as
written in results. If a reference matches several names that differ only in
case, the name with exactly the same spelling SHALL win; if none has exactly
the same spelling, the statement SHALL fail with category `binding` and a
message containing the candidates. A name that matches columns of the same
spelling more than once SHALL fail with category `binding` and a message
containing `ambiguous`.

#### Scenario: Case-insensitive match keeps the spelling
- **WHEN** `SELECT customerid, CUSTOMERID AS c FROM (SELECT 1 AS CustomerID) AS t` is executed
- **THEN** the result columns are named `CustomerID` and `c`, and the row is `(1, 1)`

#### Scenario: Exact spelling wins
- **WHEN** `SELECT a, "A" FROM (SELECT 1 AS a, 2 AS "A") AS t` is executed
- **THEN** the row is `(1, 2)`

#### Scenario: No exact match among case variants
- **WHEN** `SELECT aA FROM (SELECT 1 AS "Aa", 2 AS "AA") AS t` is executed
- **THEN** an error with category `binding` is returned and its message contains `Aa` and `AA`

#### Scenario: Ambiguous name
- **WHEN** `SELECT x FROM (SELECT 1 AS x, 2 AS x) AS t` is executed
- **THEN** an error with category `binding` is returned and its message contains `ambiguous`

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

### Requirement: Aggregate functions
The system SHALL provide the aggregate functions `count`, `sum`, `avg`,
`min` and `max`. Their names SHALL match case-insensitively. An aggregate
call SHALL compute one value per group of rows (see "GROUP BY"; without
`GROUP BY`, all rows of the query form one group). The functions are:
- `count(*)`: the number of rows, as `BIGINT`;
- `count(x)`: the number of rows where `x` is not NULL, as `BIGINT`, for
  an argument of any type;
- `sum(x)`: the sum of the non-NULL values. Its type widens so that it
  cannot overflow its input type: `sum` of `TINYINT`, `SMALLINT` or
  `INTEGER` is `BIGINT`, `sum(BIGINT)` is `DECIMAL(38,0)`,
  `sum(DECIMAL(p,s))` is `DECIMAL(38,s)`, and `sum` of `REAL` or `DOUBLE`
  is `DOUBLE` (as in DuckDB, tested; PostgreSQL gives `real`). PostgreSQL gives
  `numeric` for `BIGINT` and `DECIMAL`, and DuckDB gives `HUGEINT` for
  integers;
- `avg(x)`: the arithmetic mean of the non-NULL values, as `DOUBLE` for
  every numeric argument, as in DuckDB and ClickHouse (a deliberate
  deviation from PostgreSQL, which gives `numeric` for integers and
  decimals);
- `sum(x)` and `avg(x)` of an `INTERVAL` argument: an `INTERVAL`, summing
  each part, and for `avg` dividing the sum by the count as `INTERVAL /
  number` does (see the `sql-types` spec, "Date and time arithmetic"), as
  in PostgreSQL (DuckDB 2.0.1 has neither, tested);
- `min(x)` and `max(x)`: the smallest and the largest non-NULL value, of
  the argument's type, ordered as the comparison operators order them.
  They accept numbers, `VARCHAR`, `BOOLEAN`, `DATE`, `TIME`, `TIMESTAMP`
  and `INTERVAL` (intervals ordered by length); PostgreSQL has no
  `min(boolean)`, DuckDB does.

Rows whose argument is NULL SHALL be ignored. Over a group without non-NULL
arguments, `count` SHALL give 0 and the other functions SHALL give NULL.
`DISTINCT` before the argument (`count(DISTINCT x)`, `sum(DISTINCT x)`,
...) SHALL make the function see each distinct non-NULL value once, with
values compared as `SELECT DISTINCT` compares them. `ALL` SHALL be accepted
and is the default. A `sum` beyond 38 digits, a `DOUBLE` sum that becomes
infinite, or an `INTERVAL` sum with a part beyond its range, SHALL fail
with category `execution` and a message containing `overflow` and `sum`; an `avg` whose `DOUBLE` sum becomes infinite SHALL
fail the same way, with `avg` in the message.

Argument errors:
- `sum` or `avg` of a `VARCHAR`, `BOOLEAN`, `DATE`, `TIME` or `TIMESTAMP`
  argument, including a quoted literal, SHALL fail with category `type`
  and a message containing the function name and the type (PostgreSQL
  refuses dates too; DuckDB 2.0.1 averages timestamps, tested);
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

#### Scenario: Aggregates over dates and intervals
- **WHEN** `SELECT min(d) AS a, max(d) AS b, min(i) AS c, max(i) AS e, sum(i) AS f, avg(i) AS g, count(DISTINCT i) AS h, max(t) AS k FROM (VALUES (DATE '2024-03-01', INTERVAL '1 month', TIME '10:00'), (DATE '2024-01-15', INTERVAL '1 day', NULL), (NULL, INTERVAL '2 hours', TIME '09:00'), (DATE '2024-02-10', NULL, NULL)) AS t(d, i, t)` is executed, and then `SELECT sum(d) FROM (VALUES (DATE '2024-01-01')) AS t(d)` and `SELECT avg(ts) FROM (VALUES (TIMESTAMP '2024-01-01 10:00')) AS t(ts)`
- **THEN** the row is `('2024-01-15', '2024-03-01', '02:00:00', '1 month', '1 month 1 day 02:00:00', '10 days 08:40:00', 3, '10:00:00')`, and the other two fail with category `type`, with messages containing `sum` and `DATE`, and `avg` and `TIMESTAMP`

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

#### Scenario: Result types of the small types
- **WHEN** `SELECT typeof(sum(t)), typeof(sum(s)), typeof(sum(r)), typeof(avg(r)), typeof(min(t)), typeof(max(r)), sum(t), sum(r) FROM (VALUES (CAST(100 AS TINYINT), CAST(30000 AS SMALLINT), CAST(0.5 AS REAL)), (CAST(100 AS TINYINT), CAST(30000 AS SMALLINT), CAST(0.25 AS REAL))) AS v(t, s, r)` is executed
- **THEN** the row is `('BIGINT', 'BIGINT', 'DOUBLE', 'DOUBLE', 'TINYINT', 'REAL', 200, 0.75)`

### Requirement: GROUP BY
`GROUP BY key, ...` SHALL divide the rows that pass `WHERE` into groups of
rows whose keys are all not distinct (NULL equals NULL, NaN equals NaN,
-0.0 equals 0.0, as in `SELECT DISTINCT`), and SHALL return one row per
group. Without `ORDER BY`, the groups come in an unspecified order. A query
with `GROUP BY` over no rows SHALL return no rows, except one row for each
empty grouping set (`GROUP BY ()`, the last set of `ROLLUP`, see "Grouping
sets"). A key SHALL be resolved as:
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

These rules also apply to the keys inside `GROUPING SETS`, `ROLLUP` and
`CUBE`. An aggregate or `grouping()` inside a key SHALL fail with category
`binding` and a message containing `GROUP BY`.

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

#### Scenario: The empty grouping set over no rows
- **WHEN** `SELECT count(*) AS c FROM (VALUES (1)) AS t(x) WHERE x > 5 GROUP BY ()` and `SELECT count(*) AS c FROM (VALUES (1)) AS t(x) WHERE x > 5 GROUP BY ROLLUP (x)` are executed
- **THEN** each returns the single row `(0)`

#### Scenario: Many groups across batches
- **WHEN** `SELECT n % 3 AS k, count(*), min(n), max(n) FROM 'testdata/many_rows.parquet' GROUP BY k ORDER BY k`, `SELECT count(*) AS g FROM (SELECT n % 2500 AS k, count(*) AS c FROM 'testdata/many_rows.parquet' GROUP BY k) AS t WHERE c = 2` and `SELECT count(*) AS g FROM (SELECT s FROM 'testdata/many_rows.parquet' GROUP BY s) AS t` are executed
- **THEN** the first returns `(0, 1667, 0, 4998)`, `(1, 1667, 1, 4999)`, `(2, 1666, 2, 4997)` in that order, the second `(2500)`, and the third `(4286)` (4,285 distinct strings and one NULL group)

#### Scenario: Invalid keys
- **WHEN** `SELECT x FROM (VALUES (1)) AS t(x) GROUP BY 3`, `SELECT count(*) FROM (VALUES (1)) AS t(x) GROUP BY 1`, `SELECT x FROM (VALUES (1)) AS t(x) GROUP BY count(*)`, `SELECT x % 2 AS p FROM (VALUES (1)) AS t(x) GROUP BY p + 0`, `SELECT x FROM (VALUES (1)) AS t(x) GROUP BY nope`, `SELECT x FROM (VALUES (1)) AS t(x) GROUP BY ROLLUP (x, count(*))` and `SELECT x FROM (VALUES (1)) AS t(x) GROUP BY grouping(x)` are executed
- **THEN** each fails with category `binding`, with messages containing `3`, `GROUP BY`, `GROUP BY`, `p`, `nope`, `GROUP BY` and `GROUP BY` respectively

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

### Requirement: Joins
A join SHALL combine two table references or joins, `left JOIN right`, and
SHALL be written as `[INNER] JOIN ... ON condition`, `LEFT [OUTER] JOIN
... ON condition`, `RIGHT [OUTER] JOIN ... ON condition`, `FULL [OUTER]
JOIN ... ON condition`, any of these with `USING (...)` or `NATURAL`
instead of `ON` (see "USING and NATURAL joins"), or `CROSS JOIN` (no
condition). Joins SHALL associate left to right; a join in parentheses
SHALL be one operand. The condition SHALL be a `BOOLEAN` expression,
otherwise the statement SHALL fail with category `type` and a message
containing `ON`. A pair of a left row and a right row SHALL match when
the condition is true for it; false and NULL SHALL NOT match, so rows
with NULL keys never match an equality. An inner join SHALL return every
matching pair; a left join SHALL also return each left row without a
match, with NULL for every right column; a right join SHALL also return
each right row without a match, with NULL for every left column; a full
join SHALL do both; a cross join SHALL return every pair. A row SHALL
appear once per matching pair, so duplicate keys multiply. Rows of a join
SHALL come in no specified order. The columns of a join SHALL be the left
columns followed by the right columns (except for `USING` and `NATURAL`).
Every join type SHALL accept every condition: equalities between an
expression over the left side and one over the right, any other
comparison, `OR`, constants, and conditions on one side only. A condition
on one side only SHALL decide whether pairs match, and SHALL NOT remove
rows of the preserved side of an outer join. The join's inputs SHALL be any
table reference (derived tables, `VALUES`, Parquet paths and
`read_parquet(...)`), and a query over a join SHALL support every other
clause of a `SELECT` (`WHERE`, `GROUP BY` and aggregates, `HAVING`,
`DISTINCT`, `ORDER BY`, `LIMIT`/`OFFSET`), also inside a derived table. An
aggregate function in a join condition SHALL fail with category `binding`
and a message containing `JOIN`.

In the scenarios of this requirement, `L` stands for `(VALUES (1, 'a'),
(2, 'b'), (NULL, 'n')) AS l(k, x)` and `R` for `(VALUES (2, 'c'), (3,
'd'), (NULL, 'm')) AS r(k, y)`.

#### Scenario: Inner join
- **WHEN** the queries `SELECT * FROM L JOIN R ON l.k = r.k` and `SELECT * FROM L INNER JOIN R ON l.k = r.k` are executed
- **THEN** each returns columns `k`, `x`, `k`, `y` and the single row `(2, 'b', 2, 'c')`

#### Scenario: Left join
- **WHEN** the queries `SELECT * FROM L LEFT JOIN R ON l.k = r.k` and `SELECT * FROM L LEFT OUTER JOIN R ON l.k = r.k` are executed
- **THEN** each returns the rows `(1, 'a', NULL, NULL)`, `(2, 'b', 2, 'c')`, `(NULL, 'n', NULL, NULL)` in any order

#### Scenario: Right join
- **WHEN** the query `SELECT * FROM L RIGHT JOIN R ON l.k = r.k` is executed
- **THEN** the rows are `(2, 'b', 2, 'c')`, `(NULL, NULL, 3, 'd')`, `(NULL, NULL, NULL, 'm')` in any order

#### Scenario: Full join
- **WHEN** the query `SELECT * FROM L FULL OUTER JOIN R ON l.k = r.k` is executed
- **THEN** the rows are `(1, 'a', NULL, NULL)`, `(2, 'b', 2, 'c')`, `(NULL, 'n', NULL, NULL)`, `(NULL, NULL, 3, 'd')`, `(NULL, NULL, NULL, 'm')` in any order

#### Scenario: Cross join
- **WHEN** the queries `SELECT count(*) FROM L CROSS JOIN R` and `SELECT l.x, r.y FROM L CROSS JOIN R WHERE l.k = 1 AND r.k = 3` are executed
- **THEN** the first returns `(9)`, the second `('a', 'd')`

#### Scenario: Duplicate keys multiply
- **WHEN** the query `SELECT count(*) FROM (VALUES (1), (1)) AS a(k) JOIN (VALUES (1), (1), (1), (2)) AS b(k) ON a.k = b.k` is executed
- **THEN** the result is `(6)`

#### Scenario: An empty side
- **WHEN** the queries `SELECT count(*) FROM L JOIN (SELECT 1 AS k WHERE false) AS e ON l.k = e.k` and `SELECT l.x, e.k FROM L LEFT JOIN (SELECT 1 AS k WHERE false) AS e ON l.k = e.k` are executed
- **THEN** the first returns `(0)`; the second returns `('a', NULL)`, `('b', NULL)`, `('n', NULL)` in any order

#### Scenario: Keys of different numeric types
- **WHEN** the query `SELECT a.k, b.k FROM (VALUES (1), (2)) AS a(k) JOIN (VALUES (2.0), (2.5)) AS b(k) ON a.k = b.k` is executed
- **THEN** the single row is `(2, 2.0)`

#### Scenario: Keys that cannot be compared
- **WHEN** the query `SELECT * FROM (VALUES (1)) AS a(k) JOIN (VALUES ('1')) AS b(k) ON a.k = b.k` is executed
- **THEN** an error with category `type` is returned and its message contains `BIGINT` and `VARCHAR`

#### Scenario: Range condition
- **WHEN** the query `SELECT ts, name FROM (VALUES (1), (5), (9)) AS e(ts) LEFT JOIN (VALUES (0, 4, 'p1'), (4, 8, 'p2')) AS p(lo, hi, name) ON ts BETWEEN lo AND hi` is executed
- **THEN** the rows are `(1, 'p1')`, `(5, 'p2')`, `(9, NULL)` in any order

#### Scenario: Equality with a further condition
- **WHEN** the query `SELECT l.k, l.v, r.v FROM (VALUES (1, 10), (2, 20)) AS l(k, v) JOIN (VALUES (1, 5), (1, 15), (2, 25)) AS r(k, v) ON l.k = r.k AND r.v > l.v` is executed
- **THEN** the rows are `(1, 10, 15)`, `(2, 20, 25)` in any order

#### Scenario: OR of equalities
- **WHEN** the query `SELECT a.x, b.y FROM (VALUES (1, 2)) AS a(x, z) JOIN (VALUES (2), (3)) AS b(y) ON a.x = b.y OR a.z = b.y` is executed
- **THEN** the single row is `(1, 2)`

#### Scenario: A left-side condition keeps left rows
- **WHEN** the query `SELECT * FROM L LEFT JOIN R ON l.k = r.k AND l.x = 'a'` is executed
- **THEN** the rows are `(1, 'a', NULL, NULL)`, `(2, 'b', NULL, NULL)`, `(NULL, 'n', NULL, NULL)` in any order

#### Scenario: ON and WHERE differ for outer joins
- **WHEN** the query `SELECT l.k, l.x FROM L LEFT JOIN R ON l.k = r.k WHERE r.k IS NULL` is executed
- **THEN** the rows are `(1, 'a')`, `(NULL, 'n')` in any order

#### Scenario: Constant conditions
- **WHEN** the queries `SELECT count(*) FROM L JOIN R ON true`, `SELECT count(*) FROM L JOIN R ON false` and `SELECT count(*) FROM L FULL JOIN R ON NULL` are executed
- **THEN** they return `(9)`, `(0)` and `(6)` respectively

#### Scenario: Chained joins
- **WHEN** the query `SELECT a.v, b.v, c.v FROM (VALUES (1, 'a1'), (2, 'a2')) AS a(k, v) JOIN (VALUES (1, 'b1'), (2, 'b2')) AS b(k, v) ON a.k = b.k LEFT JOIN (VALUES (2, 'c2')) AS c(k, v) ON b.k = c.k` is executed
- **THEN** the rows are `('a1', 'b1', NULL)`, `('a2', 'b2', 'c2')` in any order

#### Scenario: Parenthesized join
- **WHEN** the query `SELECT a.k, b.k, c.k FROM (VALUES (1), (2)) AS a(k) LEFT JOIN ((VALUES (1), (2)) AS b(k) JOIN (VALUES (2)) AS c(k) ON b.k = c.k) ON a.k = b.k` is executed
- **THEN** the rows are `(1, NULL, NULL)`, `(2, 2, 2)` in any order

#### Scenario: Joining Parquet files
- **WHEN** the queries `SELECT p.name, v.tag FROM 'testdata/people.parquet' AS p JOIN (VALUES (1, 'x'), (3, 'y')) AS v(id, tag) ON p.id = v.id` and `SELECT count(*), count(b.s) FROM 'testdata/many_rows.parquet' AS a JOIN 'testdata/many_rows.parquet' AS b ON a.n = b.n` are executed
- **THEN** the first returns `('alice', 'x')`, `('carol', 'y')` in any order; the second returns `(5000, 4285)`

#### Scenario: Results longer than one batch
- **WHEN** the queries `SELECT count(*), count(b.n) FROM (VALUES (1), (2), (3)) AS a(k) CROSS JOIN 'testdata/many_rows.parquet' AS b` and `SELECT count(*) FROM 'testdata/many_rows.parquet' AS a JOIN 'testdata/many_rows.parquet' AS b ON a.n % 1000 = b.n % 1000` are executed
- **THEN** they return `(15000, 15000)` and `(25000)`

#### Scenario: Queries over joins
- **WHEN** the query `SELECT l.x, count(r.k) AS n FROM L LEFT JOIN R ON r.k >= l.k GROUP BY l.x HAVING count(r.k) > 0 ORDER BY n DESC, l.x LIMIT 5` is executed
- **THEN** the rows are `('a', 2)`, `('b', 2)` in that order

#### Scenario: Join inside a derived table
- **WHEN** the query `SELECT s.x || s.y AS xy FROM (SELECT l.x, r.y FROM L JOIN R ON l.k = r.k) AS s` is executed
- **THEN** the single row is `('bc')`

#### Scenario: Condition that is not BOOLEAN
- **WHEN** the query `SELECT * FROM L JOIN R ON l.k` is executed
- **THEN** an error with category `type` is returned and its message contains `ON`

#### Scenario: Aggregate in a join condition
- **WHEN** the query `SELECT * FROM L JOIN R ON count(*) > 0` is executed
- **THEN** an error with category `binding` is returned and its message contains `JOIN`

#### Scenario: JOIN without a condition
- **WHEN** the queries `SELECT * FROM L JOIN R` and `SELECT * FROM L CROSS JOIN R ON true` are executed
- **THEN** each fails with category `syntax`

### Requirement: USING and NATURAL joins
`JOIN ... USING (c1, c2, ...)` SHALL join on the equality of each named
column of the left side with the same-named column of the right side,
and SHALL merge each pair into one column: it SHALL have the name as
written in `USING`, the type both columns are compared in, and SHALL hold
the left value for inner and left joins, the right value for right
joins, and the first non-NULL of left and right for full joins. `*` SHALL
list the merged columns first, in `USING` order, then the remaining
left columns, then the remaining right columns. An unqualified reference to
the name SHALL mean the merged column; the qualified columns (`l.c`,
`r.c`) SHALL stay addressable with their own values, and `l.*` SHALL
include `l.c`. A `USING` name that is missing on either side SHALL fail
with category `binding` and a message containing the name and `USING`;
a name that matches more than one column of one side, or that appears
twice in the list, SHALL fail with category `binding` and a message
containing the name. Columns whose types cannot be compared SHALL fail
with category `type` as for `=`. `NATURAL [INNER | LEFT | RIGHT | FULL]
JOIN` SHALL be `USING` over every column name both sides have, in the
order of the left side. A `NATURAL JOIN` whose sides share no column name
SHALL fail with category `binding`, a message containing `NATURAL` and a
hint containing `CROSS JOIN` (a deliberate deviation from the SQL
standard, PostgreSQL and SQLite, which return the cross product; DuckDB
fails the same way).

In the scenarios of this requirement, `L` and `R` stand for the same
derived tables as in "Joins".

#### Scenario: USING merges the column
- **WHEN** the query `SELECT * FROM L JOIN R USING (k)` is executed
- **THEN** the result has columns `k`, `x`, `y` and the single row `(2, 'b', 'c')`

#### Scenario: Merged column of a full join
- **WHEN** the query `SELECT * FROM L FULL JOIN R USING (k)` is executed
- **THEN** the rows are `(1, 'a', NULL)`, `(2, 'b', 'c')`, `(3, NULL, 'd')`, `(NULL, 'n', NULL)`, `(NULL, NULL, 'm')` in any order

#### Scenario: Merged column of a right join
- **WHEN** the query `SELECT k, x FROM L RIGHT JOIN R USING (k)` is executed
- **THEN** the rows are `(2, 'b')`, `(3, NULL)`, `(NULL, NULL)` in any order

#### Scenario: Qualified columns stay addressable
- **WHEN** the queries `SELECT l.k, r.k, k FROM L FULL JOIN R USING (k) WHERE k IS NOT NULL` and `SELECT l.* FROM L JOIN R USING (k)` are executed
- **THEN** the first returns `(1, NULL, 1)`, `(2, 2, 2)`, `(NULL, 3, 3)` in any order; the second returns columns `k`, `x` and the row `(2, 'b')`

#### Scenario: Several USING columns
- **WHEN** the query `SELECT * FROM (VALUES (1, 1, 'p'), (1, 2, 'q')) AS l(a, b, x) JOIN (VALUES (2, 1, 'r')) AS r(b, a, y) USING (a, b)` is executed
- **THEN** the result has columns `a`, `b`, `x`, `y` and the single row `(1, 2, 'q', 'r')`

#### Scenario: Type of a merged column
- **WHEN** the query `SELECT k FROM (VALUES (1), (2)) AS l(k) FULL JOIN (VALUES (2.0), (3.5)) AS r(k) USING (k)` is executed
- **THEN** the rows are `(1.0)`, `(2.0)`, `(3.5)` in any order

#### Scenario: Joining Parquet with USING
- **WHEN** the query `SELECT * FROM 'testdata/people.parquet' AS p JOIN (VALUES (1, 'x'), (3, 'y')) AS v(id, tag) USING (id)` is executed
- **THEN** the result has columns `id`, `name`, `age`, `tag` and the rows `(1, 'alice', 34, 'x')`, `(3, 'carol', 27, 'y')` in any order

#### Scenario: USING errors
- **WHEN** the queries `SELECT * FROM L JOIN R USING (x)`, `SELECT * FROM L JOIN R USING (k, k)`, `SELECT * FROM (VALUES (1)) AS a(k) JOIN (VALUES (1)) AS b(k) ON true JOIN (VALUES (1)) AS c(k) USING (k)` and `SELECT * FROM (VALUES (1)) AS a(k) JOIN (VALUES ('1')) AS b(k) USING (k)` are executed
- **THEN** they fail with category `binding` (message containing `x` and `USING`), `binding` (message containing `k`), `binding` (message containing `k`) and `type` respectively

#### Scenario: NATURAL join
- **WHEN** the queries `SELECT * FROM L NATURAL JOIN R` and `SELECT * FROM L NATURAL LEFT JOIN R` are executed
- **THEN** the first returns columns `k`, `x`, `y` and the single row `(2, 'b', 'c')`; the second returns `(1, 'a', NULL)`, `(2, 'b', 'c')`, `(NULL, 'n', NULL)` in any order

#### Scenario: NATURAL join without shared columns
- **WHEN** the query `SELECT * FROM (VALUES (1)) AS a(k) NATURAL JOIN (VALUES (2)) AS b(j)` is executed
- **THEN** an error with category `binding` is returned, its message contains `NATURAL` and its hint contains `CROSS JOIN`

### Requirement: Comma joins
Items of a `FROM` list separated by commas SHALL be combined as a cross
join, left to right, and a join (`JOIN ... ON`, `USING`, `NATURAL`,
`CROSS JOIN`) SHALL bind more tightly than the comma. The condition of a
join that follows a comma MAY also reference the items before that comma
(a deliberate deviation from the SQL standard and PostgreSQL, which refuse
it; DuckDB and SQLite accept it). For an inner or left join such a
condition SHALL be evaluated as if the items before the comma were part of
the join's left side; for a right or full join it SHALL fail with
category `binding` and a message containing the referenced table. Results
SHALL be the same as for the equivalent `CROSS JOIN` with the condition
moved to `WHERE` where that is equivalent, so a `WHERE` equality between
two items SHALL join them.

#### Scenario: Comma list with WHERE
- **WHEN** the query `SELECT x, y FROM (VALUES (1), (2)) AS a(x), (VALUES (2), (3)) AS b(y) WHERE x = y` is executed
- **THEN** the single row is `(2, 2)`

#### Scenario: Three items
- **WHEN** the query `SELECT count(*) FROM (VALUES (1), (2)) AS a(x), (VALUES (1), (2), (3)) AS b(y), (VALUES (1), (2)) AS c(z) WHERE a.x = b.y` is executed
- **THEN** the result is `(4)`

#### Scenario: ON referencing an item before the comma
- **WHEN** the queries `SELECT * FROM (VALUES (1)) AS a(x), (VALUES (1)) AS b(y) JOIN (VALUES (1)) AS c(z) ON a.x = c.z` and `SELECT * FROM (VALUES (1), (2)) AS a(x), (VALUES (10)) AS b(y) LEFT JOIN (VALUES (1)) AS c(z) ON a.x = c.z` are executed
- **THEN** the first returns the single row `(1, 1, 1)`; the second returns `(1, 10, 1)`, `(2, 10, NULL)` in any order

#### Scenario: Join binds more tightly than the comma
- **WHEN** the query `SELECT * FROM (VALUES (1), (2)) AS a(x), (VALUES (10)) AS b(y) RIGHT JOIN (VALUES (10), (20)) AS c(z) ON b.y = c.z` is executed
- **THEN** the rows are `(1, 10, 10)`, `(1, NULL, 20)`, `(2, 10, 10)`, `(2, NULL, 20)` in any order

#### Scenario: Right join referencing an item before the comma
- **WHEN** the query `SELECT * FROM (VALUES (1)) AS a(x), (VALUES (1)) AS b(y) RIGHT JOIN (VALUES (1)) AS c(z) ON a.x = c.z` is executed
- **THEN** an error with category `binding` is returned and its message contains `a`

### Requirement: Names in joins
Columns of every table reference of a `FROM` SHALL be visible in the
select list, `WHERE`, `GROUP BY`, `HAVING` and `ORDER BY`, qualified by the
reference's alias or unqualified (with the rules of "Name matching"); an
unqualified name that more than one table reference has SHALL fail with
category `binding` and a message containing `ambiguous` (except a merged
`USING` column). Two table references of one `FROM` with the same alias,
compared case-insensitively, also the default alias of a Parquet path,
SHALL fail with category `binding`, a message containing the alias and
`more than once`. `*` SHALL list the columns of all table references from
left to right (see "USING and NATURAL joins" for merged columns), `t.*`
those of `t`. A join condition SHALL reference only the table references
of its own two sides (and items before a comma, see "Comma joins");
another table reference of the `FROM` SHALL fail with category `binding`
and a message containing its alias. Duplicate output names SHALL be kept
as they are, as for a single table reference.

#### Scenario: Qualified and unqualified names
- **WHEN** the query `SELECT x, r.y, l.k AS lk FROM (VALUES (1, 'a')) AS l(k, x) JOIN (VALUES (1, 'b')) AS r(k, y) ON l.k = r.k` is executed
- **THEN** the single row is `('a', 'b', 1)`

#### Scenario: Ambiguous column
- **WHEN** the query `SELECT k FROM (VALUES (1)) AS l(k) JOIN (VALUES (1)) AS r(k) ON l.k = r.k` is executed
- **THEN** an error with category `binding` is returned and its message contains `ambiguous`

#### Scenario: Star over a join
- **WHEN** the queries `SELECT * FROM (VALUES (1, 'a')) AS l(k, x) JOIN (VALUES (1, 'b')) AS r(k, y) ON l.k = r.k` and `SELECT r.*, l.x FROM (VALUES (1, 'a')) AS l(k, x) JOIN (VALUES (1, 'b')) AS r(k, y) ON l.k = r.k` are executed
- **THEN** the first returns columns `k`, `x`, `k`, `y` and the row `(1, 'a', 1, 'b')`; the second returns columns `k`, `y`, `x` and the row `(1, 'b', 'a')`

#### Scenario: Same alias twice
- **WHEN** the queries `SELECT * FROM (VALUES (1)) AS a(x), (VALUES (2)) AS A(y)` and `SELECT count(*) FROM 'testdata/people.parquet' JOIN 'testdata/people.parquet' ON true` are executed
- **THEN** the first fails with category `binding` and a message containing `a` and `more than once`; the second fails with category `binding` and a message containing `people` and `more than once`

#### Scenario: Condition referencing a later table
- **WHEN** the query `SELECT * FROM (VALUES (1)) AS a(x) JOIN (VALUES (1)) AS b(y) ON a.x = c.z JOIN (VALUES (1)) AS c(z) ON true` is executed
- **THEN** an error with category `binding` is returned and its message contains `c`

### Requirement: Join pushdown
The system SHALL filter a join input before the join with each `WHERE`
conjunct (`AND`) that references the columns of only that input, unless the input is the NULL-supplying side of an outer join (the
right side of a left join, the left side of a right join, either side of
a full join). A conjunct of an `ON` condition that references only the
NULL-supplying side of a left or right join, or either side of an inner
join, SHALL filter that input likewise. When such an input reads Parquet
files, the condition SHALL skip row groups and files as specified in
"Row-group pruning" and "Skipping files by partition value" (capability
`parquet-reader`). Results SHALL be the same as without pushdown.

The scenarios below use `testdata/pruning.parquet` (capability
`parquet-reader`, "Row-group pruning"), whose second row group cannot be
read: a query that reads it fails with category `io`.

#### Scenario: WHERE prunes one side of a join
- **WHEN** the queries `SELECT p.n, v.t FROM 'testdata/pruning.parquet' AS p JOIN (VALUES (1, 'one')) AS v(n, t) ON p.n = v.n WHERE p.n < 3` and `SELECT p.n, v.t FROM 'testdata/pruning.parquet' AS p, (VALUES (1, 'one')) AS v(n, t) WHERE p.n = v.n AND p.n < 3` are executed
- **THEN** each returns the single row `(1, 'one')`

#### Scenario: ON prunes the NULL-supplying side
- **WHEN** the query `SELECT v.n, p.n FROM (VALUES (1), (2000)) AS v(n) LEFT JOIN 'testdata/pruning.parquet' AS p ON p.n = v.n AND p.n < 3` is executed
- **THEN** the rows are `(1, 1)`, `(2000, NULL)` in any order

#### Scenario: WHERE on the preserved side of an outer join prunes it
- **WHEN** the query `SELECT p.n, v.t FROM 'testdata/pruning.parquet' AS p LEFT JOIN (VALUES (1, 'one')) AS v(n, t) ON p.n = v.n WHERE p.n < 3` is executed
- **THEN** the rows are `(0, NULL)`, `(1, 'one')`, `(2, NULL)` in any order

#### Scenario: ON does not filter the preserved side
- **WHEN** the query `SELECT count(*) FROM 'testdata/pruning.parquet' AS p LEFT JOIN (VALUES (1)) AS v(n) ON p.n = v.n AND p.n < 3` is executed
- **THEN** an error with category `io` is returned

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
the name; this holds also after `WITH RECURSIVE` (see "Recursive CTEs").
A column list naming more columns than the CTE has SHALL fail
with category `binding` and a message containing the name. Every CTE SHALL be bound, also when it is not used, so a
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
- **WHEN** the queries `WITH t AS (SELECT 1 AS x), T AS (SELECT 2 AS x) SELECT * FROM t`, `WITH a AS (SELECT * FROM b), b AS (SELECT 1 AS x) SELECT * FROM a`, `WITH RECURSIVE a AS (SELECT * FROM b), b AS (SELECT 1 AS x) SELECT * FROM a` and `WITH t AS (SELECT 1 AS x) SELECT * FROM t AS a(p, q)` are executed
- **THEN** they fail with category `binding` (message containing `t` and `more than once`), `binding` (message containing `b`), `binding` (message containing `b`) and `binding` (message containing `a`) respectively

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

### Requirement: Window functions
The system SHALL treat a call followed by `OVER (...)` as a window function
call, for window functions and for aggregate functions (built-in or from an
extension):

```
f(args) [IGNORE NULLS | RESPECT NULLS] OVER window
window: name
      | ( [name] [PARTITION BY expr, ...] [ORDER BY key [ASC | DESC] [NULLS FIRST | NULLS LAST], ...] [frame] )
```

A `name` refers to a window of the `SELECT`'s `WINDOW` clause (see "Named
windows"); `frame` is described in "Window frames"; `IGNORE NULLS` and
`RESPECT NULLS`, also written inside the parentheses after the last
argument, in "IGNORE NULLS".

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
window functions"), `lag`, `lead` (see "lag and lead"), `first_value`,
`last_value`, `nth_value` (see "Value window functions") and `ntile`,
`percent_rank`, `cume_dist` (see "Distribution window functions").
Aggregates are described in "Aggregate window functions". Function names
SHALL match case-insensitively. Aggregates and the value window functions
SHALL work over the row's frame (see "Window frames"); the others SHALL
ignore a frame clause, as in PostgreSQL and DuckDB (tested).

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
"Aggregate functions from extensions"), computed over the row's frame (see
"Window frames" and "Frame exclusion") instead of per group. Without a
frame clause:
- without a window `ORDER BY`: all rows of the row's partition;
- with a window `ORDER BY`: the rows of the partition from its first row
  through the last peer of the current row (the default frame, `RANGE
  BETWEEN UNBOUNDED PRECEDING AND CURRENT ROW`). Peers therefore share a
  value, as in PostgreSQL and DuckDB (tested).

Over an empty frame, an aggregate SHALL return what it returns for a group
without rows: `count` 0, the others NULL.

`DISTINCT` SHALL be allowed over every frame, sliding frames included: the
function sees each distinct non-NULL value of the frame once. DuckDB 2.0.1
and ClickHouse do the same (tested); PostgreSQL 18 and SQLite 3.54 refuse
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

#### Scenario: Moving aggregates
- **WHEN** `SELECT i, avg(i) OVER (ORDER BY i ROWS BETWEEN 1 PRECEDING AND 1 FOLLOWING) AS a, min(i) OVER (ORDER BY i ROWS BETWEEN 1 FOLLOWING AND 2 FOLLOWING) AS lo, max(i) OVER (ORDER BY i ROWS BETWEEN 2 PRECEDING AND 1 PRECEDING) AS hi FROM (VALUES (1), (2), (3), (4)) AS t(i) ORDER BY i` is executed
- **THEN** the rows are `(1, 1.5, 2, NULL)`, `(2, 2.0, 3, 1)`, `(3, 3.0, 4, 2)`, `(4, 3.5, NULL, 3)` in that order

#### Scenario: DISTINCT over sliding frames
- **WHEN** `SELECT x, count(DISTINCT x) OVER (ORDER BY i ROWS BETWEEN 1 PRECEDING AND 1 FOLLOWING) AS c, sum(DISTINCT x) OVER (ORDER BY i ROWS BETWEEN 1 PRECEDING AND CURRENT ROW) AS s FROM (VALUES (1, 1), (2, 1), (3, 2), (4, 2), (5, 3)) AS t(i, x) ORDER BY i` is executed
- **THEN** the rows are `(1, 1, 1)`, `(1, 2, 1)`, `(2, 2, 3)`, `(2, 2, 2)`, `(3, 2, 5)` in that order

#### Scenario: Sliding frames across batches
- **WHEN** over `testdata/many_rows.parquet` (5,000 rows, `n` from 0 to 4999, `s` with 4,285 distinct strings and 715 NULLs), `SELECT count(*) FROM (SELECT n, sum(n) OVER (ORDER BY n ROWS BETWEEN 2 PRECEDING AND 2 FOLLOWING) AS s FROM 'testdata/many_rows.parquet') AS t WHERE s = 5 * n` and `SELECT min(c), max(c), sum(c) FROM (SELECT count(DISTINCT s) OVER (ORDER BY n ROWS BETWEEN 1000 PRECEDING AND 1000 FOLLOWING) AS c FROM 'testdata/many_rows.parquet') AS t` are executed
- **THEN** they return `(4996)` and `(858, 1716, 7717000)`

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
Window function calls SHALL be allowed in a `SELECT`'s select list,
`QUALIFY` and `ORDER BY`. A window function call SHALL fail with category
`binding` and a message containing the clause's name when it appears in
`WHERE`, `GROUP BY`, `HAVING`, a `JOIN` condition, a `VALUES` row, or
`LIMIT`/`OFFSET`, as in PostgreSQL and DuckDB (tested). One inside an
aggregate's argument (without `OVER`) SHALL fail with category `binding`
and a message containing `aggregate`. One inside another window function
call (its arguments, `PARTITION BY` or `ORDER BY`, also through a
select-list alias) SHALL fail with category `binding` and a message
containing `nested`.

`OVER` after a function that is neither a window nor an aggregate function
(built-in or from an extension) SHALL fail with category `binding` and a
message containing the function name and `OVER`.

#### Scenario: Window functions outside the select list and ORDER BY
- **WHEN** `SELECT x FROM (VALUES (1)) AS t(x) WHERE row_number() OVER () = 1`, `SELECT x FROM (VALUES (1)) AS t(x) GROUP BY row_number() OVER ()`, `SELECT count(*) FROM (VALUES (1)) AS t(x) HAVING sum(x) OVER () > 0`, `SELECT a.x FROM (VALUES (1)) AS a(x) JOIN (VALUES (1)) AS b(y) ON row_number() OVER () = 1`, `VALUES (row_number() OVER ())` and `SELECT 1 LIMIT row_number() OVER ()` are executed
- **THEN** each fails with category `binding`; the messages contain `WHERE`, `GROUP BY`, `HAVING`, `JOIN`, `VALUES` and `LIMIT` respectively

#### Scenario: Window functions inside aggregates and windows
- **WHEN** `SELECT sum(row_number() OVER ()) FROM (VALUES (1)) AS t(x)`, `SELECT sum(x) OVER (ORDER BY row_number() OVER ()) FROM (VALUES (1)) AS t(x)`, `SELECT sum(row_number() OVER ()) OVER () FROM (VALUES (1)) AS t(x)` and `SELECT row_number() OVER () AS r, sum(x) OVER (ORDER BY r) FROM (VALUES (1)) AS t(x)` are executed
- **THEN** each fails with category `binding`; the first message contains `aggregate`, the others `nested`

#### Scenario: Window functions inside a window function in QUALIFY
- **WHEN** `SELECT x FROM (VALUES (1)) AS t(x) QUALIFY sum(row_number() OVER ()) OVER () > 0` is executed
- **THEN** it fails with category `binding` and a message containing `nested`

#### Scenario: OVER after a scalar function
- **WHEN** `SELECT upper('a') OVER ()` is executed
- **THEN** an error with category `binding` is returned whose message contains `upper` and `OVER`

### Requirement: Window frames
A window SHALL accept a frame clause at its end, after its `ORDER BY` or in
place of it:

```
frame: {ROWS | RANGE | GROUPS} {start | BETWEEN start AND end} [exclusion]
bound: UNBOUNDED PRECEDING | n PRECEDING | CURRENT ROW | n FOLLOWING | UNBOUNDED FOLLOWING
```

For every row the frame SHALL be the rows of its partition, in window
order, from the start bound through the end bound. The short form `start`
SHALL mean `BETWEEN start AND CURRENT ROW`. `exclusion` is described in
"Frame exclusion". The modes differ in what they count:
- `ROWS`: `n PRECEDING`/`FOLLOWING` is the row `n` rows before or after
  the current row, and `CURRENT ROW` is the current row itself.
- `GROUPS`: `n PRECEDING`/`FOLLOWING` is the first row (for a start) or
  the last row (for an end) of the peer group `n` groups before or after
  the current row's peer group, and `CURRENT ROW` is the current row's
  first peer (start) or last peer (end).
- `RANGE`: `CURRENT ROW` is the same as in `GROUPS`. `n PRECEDING` and `n
  FOLLOWING` are rows whose window `ORDER BY` key `k` lies between `x - n`
  and `x + n` for the current row's key `x`. Ascending order looks at
  smaller values for `PRECEDING`, descending order at larger ones. A
  bound that would overflow the key's type SHALL include every row in
  that direction, as in PostgreSQL (tested; DuckDB fails with an overflow
  error). A row with a NULL key SHALL have its NULL peers as the bound,
  and NULL keys are never within an offset of a non-NULL key, as in
  PostgreSQL and DuckDB (tested).

`UNBOUNDED PRECEDING` and `UNBOUNDED FOLLOWING` SHALL be the first and
last row of the partition. Bounds beyond the partition SHALL be clipped to
it, and a start after the end gives an empty frame. Without a window
`ORDER BY`, all rows are peers, and `ROWS` counts rows in an unspecified
order.

An offset `n` SHALL be a constant expression, as in PostgreSQL and the SQL
standard; DuckDB also allows column references (tested, decided
2026-12-03):
- It SHALL NOT reference columns. A column reference SHALL fail with
  category `binding` and a message containing `constant`. An aggregate or
  window function in it SHALL fail with category `binding`. An
  uncorrelated subquery is allowed and evaluated once, as in PostgreSQL
  and DuckDB (tested).
- For `ROWS` and `GROUPS` it SHALL be a number converted as by `CAST(n AS
  BIGINT)`, as `LIMIT` values are (`ROWS 1.5 PRECEDING` is `ROWS 2
  PRECEDING`, as in PostgreSQL and DuckDB, tested).
- For `RANGE` over a numeric key it SHALL be a number. It is added to
  and subtracted from the key as by `+` and `-`, without overflow errors.
  A decimal offset over an integer key is allowed, as in DuckDB;
  PostgreSQL refuses it (tested). A quoted literal adapts to the key's
  type.
- For `RANGE` over a `DATE`, `TIMESTAMP`, `TIME` or `INTERVAL` key it
  SHALL be an `INTERVAL`, added to and subtracted from the key as by `+`
  and `-` (months by the calendar, see the `sql-types` spec, "Date and
  time arithmetic"), without range errors: a bound beyond the years 1 to
  9999 includes every row in that direction. Over a `TIME` key the bound
  does not wrap around midnight. A quoted literal adapts to `INTERVAL`. A
  number SHALL fail with category `type` and a message containing `RANGE`
  and `INTERVAL`, as in PostgreSQL (from documentation).
- Evaluated once when the query starts, a negative offset SHALL fail with
  category `execution` and a message containing `negative`. A NULL offset
  SHALL fail with category `execution` and a message containing `NULL`.
  A NaN offset SHALL fail with category `execution`. An interval offset
  is negative when it is shorter than `INTERVAL '0 days'` (see the
  `sql-types` spec, "Interval type").

These frames SHALL fail with category `syntax`, as in PostgreSQL and DuckDB
(tested):
- a start of `UNBOUNDED FOLLOWING`;
- an end of `UNBOUNDED PRECEDING`;
- a start of `CURRENT ROW` with an end of `n PRECEDING`;
- a start of `n FOLLOWING` with an end of `CURRENT ROW` or `n PRECEDING`.

Each message contains `frame`. `RANGE` with an offset SHALL need exactly
one window `ORDER BY` key, of a numeric type: otherwise it fails with
category `binding` and a message containing `RANGE` and `ORDER BY`, or, for
a key of another type, with category `type` and a message containing
`RANGE`. `GROUPS` SHALL need a window `ORDER BY`, as in PostgreSQL (DuckDB
treats all rows as peers, tested): without one it fails with category
`binding` and a message containing `GROUPS` and `ORDER BY`. `RANGE` and
`ROWS` with only `UNBOUNDED` and `CURRENT ROW` bounds SHALL work with any
window order, including none.

#### Scenario: ROWS frames
- **WHEN** `SELECT i, sum(i) OVER (ORDER BY i ROWS BETWEEN 1 PRECEDING AND 1 FOLLOWING) AS a, sum(i) OVER (ORDER BY i ROWS 1 PRECEDING) AS b, sum(i) OVER (ORDER BY i ROWS BETWEEN CURRENT ROW AND UNBOUNDED FOLLOWING) AS c, count(*) OVER (ORDER BY i ROWS BETWEEN 1 FOLLOWING AND 2 FOLLOWING) AS d FROM (VALUES (1), (2), (3), (4)) AS t(i) ORDER BY i` is executed
- **THEN** the rows are `(1, 3, 1, 10, 2)`, `(2, 6, 3, 9, 2)`, `(3, 9, 5, 7, 1)`, `(4, 7, 7, 4, 0)` in that order

#### Scenario: Frames within partitions
- **WHEN** `SELECT i, sum(i) OVER (PARTITION BY i % 2 ORDER BY i ROWS BETWEEN 1 PRECEDING AND 1 FOLLOWING) AS s FROM (VALUES (1), (2), (3), (4), (5)) AS t(i) ORDER BY i` is executed
- **THEN** the rows are `(1, 4)`, `(2, 6)`, `(3, 9)`, `(4, 6)`, `(5, 8)` in that order

#### Scenario: Empty frames
- **WHEN** `SELECT i, sum(i) OVER (ORDER BY i ROWS BETWEEN 2 FOLLOWING AND 1 FOLLOWING) AS s, count(*) OVER (ORDER BY i ROWS BETWEEN 2 FOLLOWING AND 1 FOLLOWING) AS n FROM (VALUES (1), (2), (3)) AS t(i) ORDER BY i` is executed
- **THEN** the rows are `(1, NULL, 0)`, `(2, NULL, 0)`, `(3, NULL, 0)` in that order

#### Scenario: RANGE frames with peers and NULLs
- **WHEN** `SELECT x, count(*) OVER (ORDER BY x RANGE BETWEEN 1 PRECEDING AND 1 FOLLOWING) AS a, sum(x) OVER (ORDER BY x DESC RANGE BETWEEN CURRENT ROW AND 2 FOLLOWING) AS b, count(*) OVER (ORDER BY x RANGE CURRENT ROW) AS c FROM (VALUES (1), (2), (2), (4), (NULL)) AS t(x) ORDER BY x, a` and `SELECT x, sum(i) OVER (ORDER BY x RANGE BETWEEN UNBOUNDED PRECEDING AND 1 PRECEDING) AS a FROM (VALUES (1, 1), (2, 2), (3, 2), (4, 4), (5, NULL)) AS t(i, x) ORDER BY i` are executed
- **THEN** the first returns `(1, 3, 1, 1)`, `(2, 3, 5, 2)`, `(2, 3, 5, 2)`, `(4, 1, 8, 1)`, `(NULL, 1, NULL, 1)`; the second `(1, NULL)`, `(2, 1)`, `(2, 1)`, `(4, 6)`, `(NULL, 15)`, each in that order

#### Scenario: RANGE offsets of other types and at the edges
- **WHEN** `SELECT x, sum(x) OVER (ORDER BY x RANGE BETWEEN 0.5 PRECEDING AND 0.5 FOLLOWING) AS a, count(*) OVER (ORDER BY x RANGE '1' PRECEDING) AS b FROM (VALUES (1), (2), (2)) AS t(x) ORDER BY x` and `SELECT x, sum(x) OVER (ORDER BY x RANGE BETWEEN 9223372036854775807 PRECEDING AND 9223372036854775807 FOLLOWING) AS b, count(*) OVER (ORDER BY x DESC RANGE BETWEEN 9223372036854775807 PRECEDING AND CURRENT ROW) AS c FROM (VALUES (-9223372036854775807), (2), (9223372036854775806)) AS t(x) ORDER BY x` are executed
- **THEN** the first returns `(1, 1, 1)`, `(2, 4, 3)`, `(2, 4, 3)`; the second `(-9223372036854775807, -9223372036854775807, 1)`, `(2, 9223372036854775808, 2)`, `(9223372036854775806, 9223372036854775808, 1)`, each in that order

#### Scenario: RANGE over dates, times and intervals
- **WHEN** `SELECT d, count(*) OVER (ORDER BY d RANGE BETWEEN INTERVAL '1 day' PRECEDING AND CURRENT ROW) AS a, count(*) OVER (ORDER BY d RANGE BETWEEN CURRENT ROW AND '1 month' FOLLOWING) AS b FROM (VALUES (DATE '2024-01-30'), (DATE '2024-01-31'), (DATE '2024-02-29'), (DATE '2024-03-01'), (NULL)) AS t(d) ORDER BY d`, `SELECT t, count(*) OVER (ORDER BY t RANGE BETWEEN INTERVAL '1 hour' PRECEDING AND INTERVAL '1 hour' FOLLOWING) AS c FROM (VALUES (TIME '00:30'), (TIME '01:00'), (TIME '23:45')) AS v(t) ORDER BY t`, `SELECT ts, sum(v) OVER (ORDER BY ts DESC RANGE BETWEEN INTERVAL '90 minutes' PRECEDING AND CURRENT ROW) AS s FROM (VALUES (TIMESTAMP '9999-12-31 23:00', 1), (TIMESTAMP '9999-12-31 22:00', 2), (TIMESTAMP '9999-12-31 20:00', 4)) AS v(ts, v) ORDER BY ts` and `SELECT i, count(*) OVER (ORDER BY i RANGE INTERVAL '1 day' PRECEDING) AS n FROM (VALUES (INTERVAL '1 day'), (INTERVAL '36 hours'), (INTERVAL '3 days')) AS v(i) ORDER BY i` are executed
- **THEN** the first returns `('2024-01-30', 1, 3)`, `('2024-01-31', 2, 2)`, `('2024-02-29', 1, 2)`, `('2024-03-01', 2, 1)`, `(NULL, 1, 1)`; the second `('00:30:00', 2)`, `('01:00:00', 2)`, `('23:45:00', 1)`; the third `('9999-12-31 20:00:00', 4)`, `('9999-12-31 22:00:00', 3)`, `('9999-12-31 23:00:00', 1)`; and the fourth `('1 day', 1)`, `('36:00:00', 2)`, `('3 days', 1)`, each in that order

#### Scenario: RANGE offsets over dates must be intervals
- **WHEN** `SELECT count(*) OVER (ORDER BY d RANGE 1 PRECEDING) FROM (VALUES (DATE '2024-01-01')) AS t(d)`, `SELECT count(*) OVER (ORDER BY i RANGE INTERVAL '1 day' PRECEDING) FROM (VALUES (1)) AS t(i)` and `SELECT count(*) OVER (ORDER BY d RANGE INTERVAL '-1 day' PRECEDING) FROM (VALUES (DATE '2024-01-01')) AS t(d)` are executed
- **THEN** the first fails with category `type` and a message containing `RANGE` and `INTERVAL`, the second with category `type` and a message containing `RANGE`, and the third with category `execution` and a message containing `negative`

#### Scenario: RANGE over doubles
- **WHEN** over `testdata/nan.parquet` (`(id, d)`: `(1, 1.5)`, `(2, NaN)`, `(3, NULL)`), `SELECT x, count(*) OVER (ORDER BY y RANGE BETWEEN 1 PRECEDING AND CURRENT ROW) AS n FROM (SELECT t.x, CASE WHEN t.x = 3 THEN p.d ELSE CAST(t.x AS DOUBLE) / 2 + 1 END AS y FROM (VALUES (1), (2), (3)) AS t(x), 'testdata/nan.parquet' AS p WHERE p.id = 2) AS s ORDER BY x` is executed (keys 1.5, 2.0 and NaN)
- **THEN** the rows are `(1, 1)`, `(2, 2)`, `(3, 1)` in that order

#### Scenario: GROUPS frames
- **WHEN** `SELECT x, sum(i) OVER (ORDER BY x GROUPS BETWEEN 1 PRECEDING AND CURRENT ROW) AS a, count(*) OVER (ORDER BY x GROUPS BETWEEN 1 FOLLOWING AND UNBOUNDED FOLLOWING) AS b FROM (VALUES (1, 1), (2, 2), (3, 2), (4, 4), (5, NULL)) AS t(i, x) ORDER BY i` is executed
- **THEN** the rows are `(1, 1, 4)`, `(2, 6, 2)`, `(2, 6, 2)`, `(4, 9, 1)`, `(NULL, 9, 0)` in that order

#### Scenario: Frames without a window order
- **WHEN** `SELECT x, sum(x) OVER (ROWS BETWEEN UNBOUNDED PRECEDING AND UNBOUNDED FOLLOWING) AS a, sum(x) OVER (RANGE BETWEEN UNBOUNDED PRECEDING AND CURRENT ROW) AS b FROM (VALUES (1), (2)) AS t(x) ORDER BY x` is executed
- **THEN** the rows are `(1, 3, 3)`, `(2, 3, 3)` in that order

#### Scenario: Frames in a LATERAL derived table
- **WHEN** `SELECT l.x, s.v FROM (VALUES (1), (2)) AS l(x), LATERAL (SELECT sum(y) OVER (ORDER BY y ROWS 1 PRECEDING) AS v FROM (VALUES (1), (2), (3)) AS i(y) WHERE i.y > l.x) AS s ORDER BY 1, 2` is executed
- **THEN** the rows are `(1, 2)`, `(1, 5)`, `(2, 3)` in that order

#### Scenario: Constant offsets
- **WHEN** `SELECT sum(i) OVER (ORDER BY i ROWS 1.5 PRECEDING) AS s FROM (VALUES (1), (2), (3)) AS t(i) ORDER BY s`, `SELECT sum(i) OVER (ORDER BY i ROWS (SELECT 1) PRECEDING) AS s FROM (VALUES (1), (2), (3)) AS t(i) ORDER BY s` and `SELECT sum(i) OVER (ORDER BY i RANGE 1 + 1 PRECEDING) AS s FROM (VALUES (1), (2), (3)) AS t(i) ORDER BY s` are executed
- **THEN** the first returns `(1)`, `(3)`, `(6)`; the second `(1)`, `(3)`, `(5)`; the third `(1)`, `(3)`, `(6)`, each in that order

#### Scenario: Frames are ignored by ranking and offset functions
- **WHEN** `SELECT i, row_number() OVER (ORDER BY i ROWS 1 PRECEDING) AS rn, rank() OVER (ORDER BY i ROWS CURRENT ROW) AS r, lag(i) OVER (ORDER BY i ROWS BETWEEN CURRENT ROW AND CURRENT ROW) AS l, ntile(2) OVER (ORDER BY i ROWS CURRENT ROW) AS n, cume_dist() OVER (ORDER BY i ROWS CURRENT ROW) AS c FROM (VALUES (1), (2)) AS t(i) ORDER BY i` is executed
- **THEN** the rows are `(1, 1, 1, NULL, 1, 0.5)`, `(2, 2, 2, 1, 2, 1.0)` in that order

#### Scenario: Frame bounds in the wrong order
- **WHEN** `SELECT sum(i) OVER (ROWS UNBOUNDED FOLLOWING) FROM (VALUES (1)) AS t(i)`, `SELECT sum(i) OVER (ORDER BY i GROUPS BETWEEN UNBOUNDED PRECEDING AND UNBOUNDED PRECEDING) FROM (VALUES (1)) AS t(i)`, `SELECT sum(i) OVER (ROWS BETWEEN CURRENT ROW AND 1 PRECEDING) FROM (VALUES (1)) AS t(i)`, `SELECT sum(i) OVER (ROWS BETWEEN 1 FOLLOWING AND CURRENT ROW) FROM (VALUES (1)) AS t(i)` and `SELECT sum(i) OVER (ROWS BETWEEN 1 FOLLOWING AND 1 PRECEDING) FROM (VALUES (1)) AS t(i)` are executed
- **THEN** each fails with category `syntax` and a message containing `frame`

#### Scenario: Offsets that are not constants
- **WHEN** `SELECT sum(i) OVER (ORDER BY i ROWS BETWEEN i PRECEDING AND CURRENT ROW) FROM (VALUES (1)) AS t(i)` and `SELECT sum(i) OVER (ORDER BY i ROWS count(*) PRECEDING) FROM (VALUES (1)) AS t(i)` are executed
- **THEN** each fails with category `binding`; the first message contains `constant`

#### Scenario: Negative, NULL and NaN offsets
- **WHEN** `SELECT sum(i) OVER (ORDER BY i ROWS -1 PRECEDING) FROM (VALUES (1)) AS t(i)`, `SELECT sum(i) OVER (ORDER BY i GROUPS BETWEEN CURRENT ROW AND NULL FOLLOWING) FROM (VALUES (1)) AS t(i)` and `SELECT count(*) OVER (ORDER BY y RANGE (SELECT d FROM 'testdata/nan.parquet' WHERE id = 2) PRECEDING) FROM (VALUES (CAST(1 AS DOUBLE))) AS t(y)` (a NaN offset) are executed
- **THEN** each fails with category `execution`; the messages contain `negative`, `NULL`, and `NaN` respectively

#### Scenario: RANGE and GROUPS need a window order
- **WHEN** `SELECT sum(i) OVER (ORDER BY i, i RANGE 1 PRECEDING) FROM (VALUES (1)) AS t(i)`, `SELECT sum(i) OVER (RANGE 1 PRECEDING) FROM (VALUES (1)) AS t(i)`, `SELECT sum(i) OVER (ORDER BY s RANGE 1 PRECEDING) FROM (VALUES (1, 'a')) AS t(i, s)`, `SELECT sum(i) OVER (ORDER BY i RANGE 'a' PRECEDING) FROM (VALUES (1)) AS t(i)` and `SELECT sum(i) OVER (GROUPS 1 PRECEDING) FROM (VALUES (1)) AS t(i)` are executed
- **THEN** the first two fail with category `binding` and a message containing `RANGE` and `ORDER BY`, the third and fourth with category `type` and a message containing `RANGE`, and the last with category `binding` and a message containing `GROUPS` and `ORDER BY`

### Requirement: Frame exclusion
A frame clause SHALL accept an exclusion at its end, which removes rows from
every row's frame after its bounds are applied:
- `EXCLUDE NO OTHERS`: nothing (the default);
- `EXCLUDE CURRENT ROW`: the current row;
- `EXCLUDE GROUP`: the current row and its peers;
- `EXCLUDE TIES`: the current row's peers, but not the current row.

These SHALL apply in every frame mode, as in PostgreSQL and DuckDB (tested).
An exclusion without a frame clause before it SHALL fail with category
`syntax`, as in both (tested).

#### Scenario: The four exclusions
- **WHEN** `SELECT x, sum(i) OVER (ORDER BY x ROWS BETWEEN UNBOUNDED PRECEDING AND UNBOUNDED FOLLOWING EXCLUDE CURRENT ROW) AS a, sum(i) OVER (ORDER BY x ROWS BETWEEN UNBOUNDED PRECEDING AND UNBOUNDED FOLLOWING EXCLUDE GROUP) AS b, sum(i) OVER (ORDER BY x ROWS BETWEEN UNBOUNDED PRECEDING AND UNBOUNDED FOLLOWING EXCLUDE TIES) AS c, sum(i) OVER (ORDER BY x ROWS BETWEEN UNBOUNDED PRECEDING AND UNBOUNDED FOLLOWING EXCLUDE NO OTHERS) AS d FROM (VALUES (1, 1), (2, 2), (3, 2), (4, 4)) AS t(i, x) ORDER BY i` is executed
- **THEN** the rows are `(1, 9, 9, 10, 10)`, `(2, 8, 5, 7, 10)`, `(2, 7, 5, 8, 10)`, `(4, 6, 6, 10, 10)` in that order

#### Scenario: Excluding the whole frame
- **WHEN** `SELECT i, sum(i) OVER (ORDER BY i ROWS CURRENT ROW EXCLUDE CURRENT ROW) AS a, count(i) OVER (ORDER BY i ROWS CURRENT ROW EXCLUDE CURRENT ROW) AS b, sum(i) OVER (ORDER BY i GROUPS 1 PRECEDING EXCLUDE GROUP) AS c FROM (VALUES (1), (2)) AS t(i) ORDER BY i` is executed
- **THEN** the rows are `(1, NULL, 0, NULL)`, `(2, NULL, 0, 1)` in that order

#### Scenario: Exclusion without a frame
- **WHEN** `SELECT sum(i) OVER (ORDER BY i EXCLUDE CURRENT ROW) FROM (VALUES (1)) AS t(i)` is executed
- **THEN** an error with category `syntax` is returned

### Requirement: Value window functions
`first_value(x)`, `last_value(x)` and `nth_value(x, n)` SHALL return the
value of `x` in the first row, the last row, and the `n`-th row (from 1) of
the current row's frame (see "Window frames" and "Frame exclusion"), or
NULL when the frame is empty or has fewer than `n` rows. A NULL value of
`x` in that row is returned as NULL. The result type SHALL be the type of
`x`. With the default frame, `last_value` therefore returns the current
row's last peer, as in PostgreSQL and DuckDB (tested).

`n` SHALL be an expression of an integer type, evaluated per row, as in
PostgreSQL and DuckDB (tested). A NULL `n` gives NULL, and `n < 1` SHALL fail
with category `execution` and a message containing `nth_value`, as in
PostgreSQL (DuckDB returns NULL, tested). A call with a wrong number of
arguments, `*`, `DISTINCT` or `ALL` SHALL fail with category `binding` and a
message containing the function name. An `n` of another type SHALL fail with
category `type` and a message containing `nth_value`. A call without `OVER`
SHALL fail with category `binding` and a message containing the function
name and `OVER`.

#### Scenario: Values over a sliding frame
- **WHEN** `SELECT i, x, first_value(x) OVER w AS f, last_value(x) OVER w AS l, nth_value(x, 2) OVER w AS n FROM (VALUES (1, 'a'), (2, NULL), (3, 'c'), (4, 'd')) AS t(i, x) WINDOW w AS (ORDER BY i ROWS BETWEEN 1 PRECEDING AND 1 FOLLOWING) ORDER BY i` is executed
- **THEN** the rows are `(1, 'a', 'a', NULL, NULL)`, `(2, NULL, 'a', 'c', NULL)`, `(3, 'c', NULL, 'd', 'c')`, `(4, 'd', 'c', 'd', 'd')` in that order

#### Scenario: Values over the default frame
- **WHEN** `SELECT i, first_value(i) OVER (ORDER BY x) AS f, last_value(i) OVER (ORDER BY x) AS l, nth_value(i, 3) OVER (ORDER BY x) AS n FROM (VALUES (1, 1), (2, 2), (3, 2), (4, 4)) AS t(i, x) ORDER BY i` is executed
- **THEN** the rows are `(1, 1, 1, NULL)`, `(2, 1, 3, 3)`, `(3, 1, 3, 3)`, `(4, 1, 4, 3)` in that order

#### Scenario: Positions per row, empty frames and exclusions
- **WHEN** `SELECT i, nth_value(i, i) OVER (ORDER BY i ROWS BETWEEN UNBOUNDED PRECEDING AND UNBOUNDED FOLLOWING) AS a, nth_value(i, NULL) OVER () AS b, first_value(i) OVER (ORDER BY i ROWS BETWEEN 2 FOLLOWING AND 3 FOLLOWING) AS c, first_value(i) OVER (ORDER BY i ROWS 1 PRECEDING EXCLUDE CURRENT ROW) AS d, last_value(i) OVER (ORDER BY i ROWS BETWEEN UNBOUNDED PRECEDING AND UNBOUNDED FOLLOWING EXCLUDE CURRENT ROW) AS e FROM (VALUES (1), (2), (3)) AS t(i) ORDER BY i` is executed
- **THEN** the rows are `(1, 1, NULL, 3, NULL, 3)`, `(2, 2, NULL, NULL, 1, 3)`, `(3, 3, NULL, NULL, 2, 2)` in that order

#### Scenario: Value function types
- **WHEN** `SELECT typeof(first_value(x) OVER ()) AS a, typeof(nth_value(s, 1) OVER ()) AS b FROM (VALUES (1.5, 'a')) AS t(x, s)` is executed
- **THEN** the row is `('DECIMAL(2,1)', 'VARCHAR')`

#### Scenario: Wrong value function calls
- **WHEN** `SELECT first_value() OVER ()`, `SELECT last_value(x, 1) OVER () FROM (VALUES (1)) AS t(x)`, `SELECT nth_value(x) OVER () FROM (VALUES (1)) AS t(x)`, `SELECT first_value(DISTINCT x) OVER () FROM (VALUES (1)) AS t(x)` and `SELECT last_value(x) FROM (VALUES (1)) AS t(x)` are executed
- **THEN** each fails with category `binding`; the messages contain `first_value`, `last_value`, `nth_value`, `first_value`, and `last_value` and `OVER` respectively

#### Scenario: Wrong nth_value positions
- **WHEN** `SELECT nth_value(x, 0) OVER () FROM (VALUES (1)) AS t(x)` and `SELECT nth_value(x, 1.5) OVER () FROM (VALUES (1)) AS t(x)` are executed
- **THEN** the first fails with category `execution`, the second with category `type`; both messages contain `nth_value`

### Requirement: Distribution window functions
- `ntile(n)` SHALL divide the rows of the partition, in window order, into
  `n` buckets numbered from 1 and return the row's bucket as `BIGINT`. The
  bucket sizes differ by at most one, and the larger buckets come first.
  With more buckets than rows, row `k` gets bucket `k`.
- `percent_rank()` SHALL return `(rank - 1) / (rows in the partition - 1)`
  as `DOUBLE`, or 0 for a partition of one row.
- `cume_dist()` SHALL return the number of rows of the partition up to and
  including the current row's last peer, divided by the number of rows in
  the partition, as `DOUBLE`.

Without a window `ORDER BY` all rows are peers: `percent_rank()` is 0 and
`cume_dist()` is 1. `n` SHALL be an expression of an integer type, evaluated
per row, as in DuckDB (decided 2026-12-03; tested, PostgreSQL takes the value
of the partition's first row). A NULL `n` gives NULL, and `n < 1` SHALL fail
with category `execution` and a message containing `ntile`, as in both
(tested). A call with a wrong number of arguments, `*`, `DISTINCT` or `ALL`
SHALL fail with category `binding` and a message containing the function
name; an `n` of another type SHALL fail with category `type` and a message
containing `ntile`. A call without `OVER` SHALL fail with category
`binding` and a message containing the function name and `OVER`.

#### Scenario: ntile
- **WHEN** `SELECT i, ntile(2) OVER (ORDER BY i) AS a, ntile(4) OVER (ORDER BY i) AS b, ntile(10) OVER (ORDER BY i) AS c, ntile(i) OVER (ORDER BY i) AS d FROM (VALUES (1), (2), (3), (4), (5)) AS t(i) ORDER BY i` is executed
- **THEN** the rows are `(1, 1, 1, 1, 1)`, `(2, 1, 1, 2, 1)`, `(3, 1, 2, 3, 2)`, `(4, 2, 3, 4, 3)`, `(5, 2, 4, 5, 5)` in that order

#### Scenario: percent_rank and cume_dist
- **WHEN** `SELECT x, percent_rank() OVER (ORDER BY x) AS p, cume_dist() OVER (ORDER BY x) AS c, percent_rank() OVER (PARTITION BY x) AS q FROM (VALUES (1), (2), (2), (4), (NULL)) AS t(x) ORDER BY x` and `SELECT percent_rank() OVER () AS p, cume_dist() OVER () AS c FROM (VALUES (1)) AS t(x)` are executed
- **THEN** the first returns `(1, 0.0, 0.2, 0.0)`, `(2, 0.25, 0.6, 0.0)`, `(2, 0.25, 0.6, 0.0)`, `(4, 0.75, 0.8, 0.0)`, `(NULL, 1.0, 1.0, 0.0)` in that order; the second `(0.0, 1.0)`

#### Scenario: Distribution function types and NULL buckets
- **WHEN** `SELECT typeof(ntile(2) OVER ()) AS a, typeof(percent_rank() OVER ()) AS b, typeof(cume_dist() OVER ()) AS c, ntile(NULL) OVER () AS d` is executed
- **THEN** the row is `('BIGINT', 'DOUBLE', 'DOUBLE', NULL)`

#### Scenario: Wrong distribution function calls
- **WHEN** `SELECT ntile(0) OVER () FROM (VALUES (1)) AS t(x)`, `SELECT ntile(1.5) OVER ()`, `SELECT ntile() OVER ()`, `SELECT percent_rank(1) OVER ()`, `SELECT cume_dist(DISTINCT x) OVER () FROM (VALUES (1)) AS t(x)` and `SELECT ntile(2)` are executed
- **THEN** the first fails with category `execution` and a message containing `ntile`, the second with category `type` and a message containing `ntile`, and the others with category `binding` and messages containing `ntile`, `percent_rank`, `cume_dist`, and `ntile` and `OVER` respectively

### Requirement: IGNORE NULLS
`lag`, `lead`, `first_value`, `last_value` and `nth_value` SHALL accept
`IGNORE NULLS` or `RESPECT NULLS` in either of two places, with the same
meaning (decided 2026-12-03):
- after the call's closing parenthesis, before `OVER`, as the SQL standard,
  Snowflake, Oracle, BigQuery and SQL Server write it (from documentation;
  ClickHouse accepts it, tested);
- inside the parentheses after the last argument, as DuckDB 2.0.1 writes it
  (tested; DuckDB refuses the standard place).

PostgreSQL 18 and SQLite 3.54 accept neither (tested). `RESPECT NULLS` is
the default. With `IGNORE NULLS`, rows whose `x` is NULL SHALL not count:
- `lag(x, offset, default)` and `lead(...)` SHALL return the `offset`-th
  non-NULL value of `x` before (after) the current row in the partition,
  or `default` if there are fewer. An offset of 0 SHALL return the current
  row's `x`, NULL or not, as in DuckDB (tested). A negative offset looks
  the other way.
- `first_value`, `last_value` and `nth_value(x, n)` SHALL return the
  first, last or `n`-th non-NULL value of `x` in the frame, or NULL if
  there is none.

`IGNORE NULLS` or `RESPECT NULLS` on any other function, including
aggregates with `OVER`, SHALL fail with category `binding` and a message
containing the function name and `NULLS`, as DuckDB refuses it on window
aggregates (tested). A call that gives it in both places SHALL fail with
category `syntax`. A call without `OVER` SHALL fail with category `binding`
and a message containing `OVER`.

#### Scenario: IGNORE NULLS in both places
- **WHEN** `SELECT i, lag(x) IGNORE NULLS OVER w AS a, lead(x IGNORE NULLS) OVER w AS b, lag(x, 2, -1) IGNORE NULLS OVER w AS c, first_value(x IGNORE NULLS) OVER (ORDER BY i DESC) AS d, last_value(x) IGNORE NULLS OVER w AS e, nth_value(x, 2) IGNORE NULLS OVER (ORDER BY i ROWS BETWEEN UNBOUNDED PRECEDING AND UNBOUNDED FOLLOWING) AS f FROM (VALUES (1, 10), (2, NULL), (3, 30), (4, NULL), (5, NULL)) AS t(i, x) WINDOW w AS (ORDER BY i) ORDER BY i` is executed
- **THEN** the rows are `(1, NULL, 30, -1, 30, 10, 30)`, `(2, 10, 30, -1, 30, 10, 30)`, `(3, 10, NULL, -1, 30, 30, 30)`, `(4, 30, NULL, 10, NULL, 30, 30)`, `(5, 30, NULL, 10, NULL, 30, 30)` in that order

#### Scenario: RESPECT NULLS and offsets 0 and -1
- **WHEN** `SELECT i, lag(x) RESPECT NULLS OVER (ORDER BY i) AS a, lag(x RESPECT NULLS) OVER (ORDER BY i) AS b, lag(x, 0 IGNORE NULLS) OVER (ORDER BY i) AS c, lag(x, -1) IGNORE NULLS OVER (ORDER BY i) AS d FROM (VALUES (1, 10), (2, NULL), (3, 30), (4, NULL), (5, NULL)) AS t(i, x) ORDER BY i` is executed
- **THEN** the rows are `(1, NULL, NULL, 10, 30)`, `(2, 10, 10, NULL, 30)`, `(3, NULL, NULL, 30, NULL)`, `(4, 30, 30, NULL, NULL)`, `(5, NULL, NULL, NULL, NULL)` in that order

#### Scenario: IGNORE NULLS across batches
- **WHEN** over `testdata/many_rows.parquet` (5,000 rows, `n` from 0 to 4999, `s` with 4,285 distinct strings and 715 NULLs), `SELECT count(*) FROM (SELECT n, s, first_value(n) OVER (ORDER BY n GROUPS BETWEEN 3000 PRECEDING AND CURRENT ROW EXCLUDE CURRENT ROW) AS f, last_value(s IGNORE NULLS) OVER (ORDER BY n) AS l FROM 'testdata/many_rows.parquet') AS t WHERE f = CASE WHEN n > 3000 THEN n - 3000 ELSE 0 END AND (s IS NULL OR l = s)` is executed
- **THEN** it returns `(4999)`

#### Scenario: IGNORE NULLS where it does not belong
- **WHEN** `SELECT sum(x) IGNORE NULLS OVER () FROM (VALUES (1)) AS t(x)`, `SELECT row_number() RESPECT NULLS OVER ()`, `SELECT lag(x IGNORE NULLS) IGNORE NULLS OVER () FROM (VALUES (1)) AS t(x)` and `SELECT lag(x IGNORE NULLS) FROM (VALUES (1)) AS t(x)` are executed
- **THEN** the first fails with category `binding` and a message containing `sum` and `NULLS`, the second with category `binding` and a message containing `row_number` and `NULLS`, the third with category `syntax`, the last with category `binding` and a message containing `OVER`

### Requirement: Named windows
A `SELECT` SHALL accept a `WINDOW` clause after its `FROM`, `WHERE`,
`GROUP BY` and `HAVING` parts, which names windows:

```
WINDOW name AS ( [base] [PARTITION BY ...] [ORDER BY ...] [frame] ) [, ...]
```

Window function calls of that `SELECT` (in the select list and in its
`ORDER BY`) SHALL refer to them as `OVER name`, which is that window, or
as `OVER (name ...)`, which is a new window built on it; a definition MAY
build on a window defined before it in the same clause in the same way.
Building on window `w` SHALL take `w`'s `PARTITION BY`, `ORDER BY` and
frame, adding:
- no `PARTITION BY`: one SHALL fail with category `binding` and a message
  containing `PARTITION BY` and the window's name, as in PostgreSQL
  (tested; DuckDB 2.0.1 accepts it);
- an `ORDER BY` only if `w` has none: otherwise it SHALL fail with category
  `binding` and a message containing `ORDER BY`;
- a frame, but only if `w` has none: copying a window with a frame (`OVER
  (w)` or `OVER (w ORDER BY ...)`) SHALL fail with category `binding` and
  a message containing `frame`, while `OVER w` uses it as it is.

These are PostgreSQL's and DuckDB's rules (tested). Window names SHALL match
case-insensitively and be visible only in the `SELECT` that defines them,
not in its subqueries. An unknown name, also one defined later in the
clause or in an outer query, SHALL fail with category `binding` and a
message containing the name and `does not exist`. A name defined twice SHALL
fail with category `binding` and a message containing `already defined`.
Every definition SHALL be bound like a window of that `SELECT`, also one no
call uses, so a name that does not resolve or a column that is not grouped
fails as in PostgreSQL (DuckDB ignores unused definitions, tested). A call
is named after its text, `OVER w` included (see "Result column names").

#### Scenario: Using and building on named windows
- **WHEN** `SELECT i, sum(i) OVER w2 AS a, sum(i) OVER (w ROWS 1 PRECEDING) AS b, count(*) OVER w AS c FROM (VALUES (1), (2), (3)) AS t(i) WINDOW w AS (ORDER BY i), w2 AS (w ROWS BETWEEN CURRENT ROW AND 1 FOLLOWING) ORDER BY i` and `SELECT i, sum(i) OVER (p ORDER BY i) AS a, sum(i) OVER p AS b FROM (VALUES (1), (2), (3)) AS t(i) WINDOW p AS (PARTITION BY i % 2) ORDER BY i` are executed
- **THEN** the first returns `(1, 3, 1, 1)`, `(2, 5, 3, 2)`, `(3, 3, 5, 3)`; the second `(1, 1, 4)`, `(2, 2, 2)`, `(3, 4, 4)`, each in that order

#### Scenario: Names, ORDER BY and column names
- **WHEN** `SELECT i, sum(i) OVER W FROM (VALUES (1), (2)) AS t(i) WINDOW w AS (ORDER BY i) ORDER BY sum(i) OVER w DESC` is executed
- **THEN** the columns are named `i` and `sum(i) OVER W`, and the rows are `(2, 3)`, `(1, 1)` in that order

#### Scenario: A frame used as it is
- **WHEN** `SELECT sum(i) OVER w AS s FROM (VALUES (1), (2), (3)) AS t(i) WINDOW w AS (ORDER BY i ROWS 1 PRECEDING) ORDER BY s` is executed
- **THEN** the rows are `(1)`, `(3)`, `(5)` in that order

#### Scenario: Wrong uses of named windows
- **WHEN** `SELECT sum(i) OVER v FROM (VALUES (1)) AS t(i) WINDOW w AS ()`, `SELECT 1 FROM (VALUES (1)) AS t(i) WINDOW a AS (b), b AS ()`, `SELECT (SELECT sum(y) OVER w FROM (VALUES (1)) AS s(y)) FROM (VALUES (1)) AS t(i) WINDOW w AS ()` and `SELECT 1 FROM (VALUES (1)) AS t(i) WINDOW w AS (), W AS ()` are executed
- **THEN** each fails with category `binding`; the messages contain `v` and `does not exist`, `b` and `does not exist`, `w` and `does not exist`, and `already defined` respectively

#### Scenario: Building on a window against the rules
- **WHEN** `SELECT sum(i) OVER (w ORDER BY i) FROM (VALUES (1)) AS t(i) WINDOW w AS (ORDER BY i)`, `SELECT sum(i) OVER (w PARTITION BY i) FROM (VALUES (1)) AS t(i) WINDOW w AS (ORDER BY i)` and `SELECT sum(i) OVER (w) FROM (VALUES (1)) AS t(i) WINDOW w AS (ORDER BY i ROWS 1 PRECEDING)` are executed
- **THEN** each fails with category `binding`; the messages contain `ORDER BY`, `PARTITION BY`, and `frame` respectively

#### Scenario: Unused definitions are bound
- **WHEN** `SELECT 1 FROM (VALUES (1)) AS t(i) WINDOW w AS (ORDER BY nope)` and `SELECT i FROM (VALUES (1, 2)) AS t(i, j) GROUP BY i WINDOW w AS (ORDER BY j)` are executed
- **THEN** each fails with category `binding`; the messages contain `nope`, and `j` and `GROUP BY` respectively

### Requirement: Date and time functions
The system SHALL provide these functions over the date and time types of
the `sql-types` spec (decided 2026-12-03; the rest of the date and time
library comes with step 6; the clock functions are in "Clock
functions"). Their names SHALL match case-insensitively, a NULL argument SHALL
give NULL, and an argument of another type SHALL fail with category `type`
and a message containing the function name and the type.

`EXTRACT(field FROM x)` and `date_part('field', x)` SHALL return the field
of `x`, a `DATE`, `TIMESTAMP`, `TIMESTAMP WITH TIME ZONE`, `TIME` or
`INTERVAL`. The field is a name in
`EXTRACT` and a constant `VARCHAR` in `date_part`, matched
case-insensitively, singular or plural:

| Field | Value | Type |
|---|---|---|
| `millennium`, `century`, `decade` | `DATE`/`TIMESTAMP`: the millennium and century counted from 1 (2001 is the first year of the 21st century), the year divided by 10; `INTERVAL`: years divided by 1000, 100, 10 | `BIGINT` |
| `year`, `quarter`, `month`, `day` | the date's parts, the quarter 1 to 4; `INTERVAL`: months / 12, (months mod 12) / 3 + 1, months mod 12, days | `BIGINT` |
| `isoyear`, `week` | the ISO 8601 week-numbering year and week (1 to 53, weeks start on Monday) | `BIGINT` |
| `dow`, `isodow`, `doy` | the day of the week, 0 (Sunday) to 6; 1 (Monday) to 7; the day of the year, 1 to 366 | `BIGINT` |
| `hour`, `minute` | the time's parts (`TIME '24:00'` has hour 24); `INTERVAL`: the microseconds' whole hours, and their minutes 0 to 59 | `BIGINT` |
| `second` | the seconds including their fraction | `DECIMAL(8,6)` |
| `millisecond` | the seconds times 1000, including the fraction | `DECIMAL(8,3)` |
| `microsecond` | the seconds times 1,000,000 | `BIGINT` |
| `timezone`, `timezone_hour`, `timezone_minute` | `TIMESTAMP WITH TIME ZONE` only: the offset of the session's zone at the instant in seconds east of UTC, its whole hours, and its remaining minutes, both with the offset's sign (as PostgreSQL, tested) | `BIGINT` |
| `epoch` | the seconds since `1970-01-01 00:00:00` (`DATE`: from its midnight; `TIMESTAMP WITH TIME ZONE`: since that instant in UTC, whatever the session's zone), since midnight (`TIME`), or the interval's length counting a year as 365.25 days and the remaining months as 30 days (as PostgreSQL) | `DECIMAL(24,6)` |

A `TIMESTAMP WITH TIME ZONE` has the fields of its local time in the
session's time zone (as PostgreSQL and DuckDB 2.0.1, tested), except
`epoch`. A `DATE` has the time fields of its midnight (all 0). Interval fields keep
the sign of their part (`EXTRACT(hour FROM INTERVAL '-25 hours')` is -25).
`TIME` SHALL have only `hour`, `minute`, `second`, `millisecond`,
`microsecond` and `epoch`, and `INTERVAL` no `isoyear`, `week`, `dow`,
`isodow` or `doy`, and only `TIMESTAMP WITH TIME ZONE` has `timezone`,
`timezone_hour` and `timezone_minute`: another field, or an unknown one, SHALL fail with
category `binding` and a message containing the field (and the type, for a
known field). PostgreSQL returns `numeric` from `EXTRACT` and `double
precision` from `date_part`; DuckDB 2.0.1 returns `BIGINT` from both, the
`second` without its fraction, and `epoch` as `DOUBLE` (tested). scratchdb
gives both functions the types above: integers where the value is whole,
exact decimals where it is not.

`date_trunc('unit', x)` SHALL return `x`, a `DATE` or `TIMESTAMP`, as a
`TIMESTAMP` with every part smaller than the unit set to its start: units
`millennium`, `century`, `decade`, `year`, `quarter`, `month`, `week` (its
Monday), `day`, `hour`, `minute`, `second`, `millisecond`, `microsecond`,
matched as fields are. A century starts with its year 1 (`date_trunc
('century', DATE '2024-05-06')` is `2001-01-01 00:00:00`, as PostgreSQL;
DuckDB 2.0.1 gives `2000-01-01`, tested), and so does a millennium. As in
PostgreSQL and DuckDB, a `DATE` gives a `TIMESTAMP`. A `TIMESTAMP WITH
TIME ZONE` is truncated as a local time in the session's time zone and
gives a `TIMESTAMP WITH TIME ZONE`, the truncated local time made an
instant as the `sql-types` spec describes ("Timestamps with time zone"),
as in PostgreSQL and DuckDB 2.0.1 (tested).

The field of `date_part` and the unit of `date_trunc` SHALL be constant;
another expression SHALL fail with category `binding` and a message
containing the function name and `constant`. An unknown unit SHALL fail
with category `binding` and a message containing it.

`make_date(year, month, day)` SHALL return a `DATE`, `make_time(hour,
minute, second)` a `TIME` and `make_timestamp(year, month, day, hour,
minute, second)` a `TIMESTAMP`, as in PostgreSQL and DuckDB; every argument
but `second` is an integer, `second` a number whose fraction is rounded to
microseconds. A date or time that does not exist, or is outside the type's
range, SHALL fail with category `execution` and a message containing the
function name. `make_timestamptz(year, month, day, hour, minute, second
[, zone])` SHALL return the `TIMESTAMP WITH TIME ZONE` of that local time
in `zone` (a `VARCHAR`, see the `sql-types` spec, "Time zone names"), or
in the session's zone without one, as in PostgreSQL and DuckDB; an unknown
zone SHALL fail as "Time zone names" describes.

#### Scenario: Calendar fields
- **WHEN** `SELECT d, EXTRACT(YEAR FROM d) AS y, EXTRACT(quarter FROM d) AS q, extract(month FROM d) AS m, EXTRACT(DAY FROM d) AS dd, EXTRACT(dow FROM d) AS dow, EXTRACT(isodow FROM d) AS isodow, EXTRACT(doy FROM d) AS doy, EXTRACT(week FROM d) AS w, EXTRACT(isoyear FROM d) AS iy, typeof(EXTRACT(year FROM d)) AS t FROM (VALUES (DATE '2024-12-29'), (DATE '2024-12-30'), (NULL)) AS t(d) ORDER BY d` is executed
- **THEN** the rows are `('2024-12-29', 2024, 4, 12, 29, 0, 7, 364, 52, 2024, 'BIGINT')`, `('2024-12-30', 2024, 4, 12, 30, 1, 1, 365, 1, 2025, 'BIGINT')`, `(NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, 'BIGINT')` in that order

#### Scenario: Time fields
- **WHEN** `SELECT EXTRACT(hour FROM ts) AS h, EXTRACT(minute FROM ts) AS mi, EXTRACT(second FROM ts) AS s, EXTRACT(millisecond FROM ts) AS ms, EXTRACT(microseconds FROM ts) AS us, EXTRACT(epoch FROM ts) AS e, typeof(EXTRACT(second FROM ts)) AS ts_type, typeof(EXTRACT(epoch FROM ts)) AS e_type FROM (VALUES (TIMESTAMP '2024-01-01 10:20:30.5')) AS t(ts)` is executed
- **THEN** the row is `(10, 20, 30.500000, 30500.000, 30500000, 1704104430.500000, 'DECIMAL(8,6)', 'DECIMAL(24,6)')`

#### Scenario: Centuries, dates and epochs
- **WHEN** `SELECT EXTRACT(century FROM DATE '2000-12-31') AS a, EXTRACT(centuries FROM DATE '2001-01-01') AS b, EXTRACT(millennium FROM DATE '2024-01-01') AS c, EXTRACT(decade FROM DATE '2024-01-01') AS d, EXTRACT(hour FROM DATE '2024-01-01') AS e, EXTRACT(epoch FROM DATE '1969-12-31') AS f` is executed
- **THEN** the row is `(20, 21, 3, 202, 0, -86400.000000)`

#### Scenario: Fields of times and intervals
- **WHEN** `SELECT EXTRACT(hour FROM TIME '24:00:00') AS a, EXTRACT(second FROM TIME '10:00:01.25') AS b, EXTRACT(epoch FROM TIME '01:00:00') AS c, EXTRACT(year FROM INTERVAL '14 months') AS d, EXTRACT(month FROM INTERVAL '14 months') AS e, EXTRACT(day FROM INTERVAL '40 days') AS f, EXTRACT(hour FROM INTERVAL '-25 hours') AS g, EXTRACT(epoch FROM INTERVAL '1 month 1 day') AS h, EXTRACT(epoch FROM INTERVAL '1 year') AS i, EXTRACT(quarter FROM INTERVAL '14 months') AS j` is executed
- **THEN** the row is `(24, 1.250000, 3600.000000, 1, 2, 40, -25, 2678400.000000, 31557600.000000, 1)`

#### Scenario: date_part
- **WHEN** `SELECT date_part('year', DATE '2024-05-06') AS a, date_part('DOW', TIMESTAMP '2024-05-06 10:00') AS b, typeof(date_part('second', TIME '10:00')) AS c, DATE_PART('days', INTERVAL '3 days') AS d` is executed
- **THEN** the row is `(2024, 1, 'DECIMAL(8,6)', 3)`

#### Scenario: date_trunc
- **WHEN** `SELECT date_trunc('month', DATE '2024-05-06') AS a, date_trunc('hour', TIMESTAMP '2024-05-06 10:30:15') AS b, date_trunc('week', DATE '2024-05-08') AS c, date_trunc('quarter', TIMESTAMP '2024-05-06 10:30') AS d, date_trunc('YEAR', DATE '2024-05-06') AS e, date_trunc('decade', DATE '2024-05-06') AS f, date_trunc('century', DATE '2024-05-06') AS g, date_trunc('millisecond', TIMESTAMP '2024-05-06 10:30:15.123456') AS h, typeof(date_trunc('day', DATE '2024-05-06')) AS t, date_trunc('day', CAST(NULL AS DATE)) AS n` is executed
- **THEN** the row is `('2024-05-01 00:00:00', '2024-05-06 10:00:00', '2024-05-06 00:00:00', '2024-04-01 00:00:00', '2024-01-01 00:00:00', '2020-01-01 00:00:00', '2001-01-01 00:00:00', '2024-05-06 10:30:15.123', 'TIMESTAMP', NULL)`

#### Scenario: make_date, make_time and make_timestamp
- **WHEN** `SELECT make_date(2024, 2, 29) AS a, make_time(1, 2, 3.25) AS b, make_timestamp(2024, 2, 3, 4, 5, 6.5) AS c, make_date(2024, NULL, 1) AS d, make_time(24, 0, 0) AS e, MAKE_TIMESTAMP(2024, 1, 1, 0, 0, 59.0000005) AS f` is executed
- **THEN** the row is `('2024-02-29', '01:02:03.25', '2024-02-03 04:05:06.5', NULL, '24:00:00', '2024-01-01 00:00:59.000001')`

#### Scenario: Function errors
- **WHEN** `SELECT EXTRACT(fortnight FROM DATE '2024-01-01')`, `SELECT EXTRACT(dow FROM TIME '10:00')`, `SELECT EXTRACT(week FROM INTERVAL '1 day')`, `SELECT EXTRACT(year FROM 1)`, `SELECT date_part(f, DATE '2024-01-01') FROM (VALUES ('year')) AS t(f)`, `SELECT date_trunc('fortnight', DATE '2024-01-01')`, `SELECT date_trunc('hour', TIME '10:00')`, `SELECT make_date(2024, 2, 30)`, `SELECT make_time(25, 0, 0)` and `SELECT make_date(10000, 1, 1)` are executed
- **THEN** the first fails with category `binding` and a message containing `fortnight`; the second and third with category `binding` and messages containing `dow` and `TIME`, and `week` and `INTERVAL`; the fourth with category `type` and a message containing `BIGINT`; the fifth with category `binding` and a message containing `date_part` and `constant`; the sixth with category `binding` and a message containing `fortnight`; the seventh with category `type` and a message containing `date_trunc` and `TIME`; and the last three with category `execution` and messages containing `make_date`, `make_time` and `make_date` respectively

#### Scenario: Fields of timestamps with time zone
- **WHEN** `SET TimeZone = 'America/New_York'` and then `SELECT EXTRACT(hour FROM x) AS a, EXTRACT(day FROM x) AS b, EXTRACT(timezone FROM x) AS c, EXTRACT(timezone_hour FROM x) AS d, EXTRACT(timezone_minute FROM x) AS e, EXTRACT(epoch FROM x) AS f, date_part('timezone', TIMESTAMPTZ '2024-01-01 12:00+00') AS g FROM (VALUES (TIMESTAMPTZ '2024-07-01 02:00+00')) AS t(x)` are executed, then `SET TimeZone = 'Asia/Kolkata'` and `SELECT EXTRACT(timezone_hour FROM TIMESTAMPTZ '2024-07-01 00:00+00') AS h, EXTRACT(timezone_minute FROM TIMESTAMPTZ '2024-07-01 00:00+00') AS i, EXTRACT(epoch FROM TIMESTAMPTZ '2024-07-01 02:00+00') AS j`
- **THEN** the rows are `(22, 30, -14400, -4, 0, 1719799200.000000, -18000)` and `(5, 30, 1719799200.000000)`

#### Scenario: date_trunc of timestamps with time zone
- **WHEN** `SET TimeZone = 'America/New_York'` and then `SELECT date_trunc('day', TIMESTAMPTZ '2024-07-01 02:00+00') AS a, date_trunc('month', TIMESTAMPTZ '2024-03-15 12:00') AS b, date_trunc('hour', TIMESTAMPTZ '2024-11-03 01:30-05') AS c, typeof(date_trunc('day', TIMESTAMPTZ '2024-07-01 02:00+00')) AS d` are executed
- **THEN** the row is `('2024-06-30 00:00:00-04', '2024-03-01 00:00:00-05', '2024-11-03 01:00:00-05', 'TIMESTAMP WITH TIME ZONE')`

#### Scenario: make_timestamptz
- **WHEN** `SET TimeZone = 'UTC'` and then `SELECT make_timestamptz(2024, 7, 1, 12, 0, 0) AS a, make_timestamptz(2024, 7, 1, 12, 0, 0.5, 'Europe/Berlin') AS b, make_timestamptz(2024, 7, 1, 12, 0, 0, NULL) AS c, typeof(make_timestamptz(2024, 7, 1, 12, 0, 0)) AS d` are executed
- **THEN** the row is `('2024-07-01 12:00:00+00', '2024-07-01 10:00:00.5+00', NULL, 'TIMESTAMP WITH TIME ZONE')`

#### Scenario: Zone fields of other types
- **WHEN** `SELECT EXTRACT(timezone FROM TIMESTAMP '2024-07-01 12:00')` and `SELECT make_timestamptz(2024, 7, 1, 12, 0, 0, 'Mars/Olympus')` are executed
- **THEN** the first fails with category `binding` and a message containing `timezone` and `TIMESTAMP`, the second with category `execution` and a message containing `Mars/Olympus`

### Requirement: AT TIME ZONE
`x AT TIME ZONE zone` and the function `timezone(zone, x)` SHALL convert
between local times and instants, as in PostgreSQL and DuckDB 2.0.1
(tested):
- `x` a `TIMESTAMP`: the local time `x` in `zone`, as a `TIMESTAMP WITH
  TIME ZONE` (a time the zone skips or repeats is made an instant as the
  `sql-types` spec describes, "Timestamps with time zone");
- `x` a `TIMESTAMP WITH TIME ZONE`: the local time of the instant `x` in
  `zone`, as a `TIMESTAMP`;
- `x` a `DATE`: as the `TIMESTAMP` of its midnight, so the result is
  midnight in `zone`, as in DuckDB 2.0.1 (tested); PostgreSQL 18 reads the
  date as an instant in the session's zone instead and gives a `TIMESTAMP`
  (`DATE '2024-07-01' AT TIME ZONE 'Asia/Tokyo'` is `2024-07-01 09:00:00`
  in a UTC session, tested);
- `x` a quoted literal: read as `TIMESTAMP WITH TIME ZONE`, as in
  PostgreSQL 18 (tested); DuckDB 2.0.1 refuses it as ambiguous (tested).
`zone` is any `VARCHAR` expression (a constant or, for example, a column),
named as in the `sql-types` spec, "Time zone names"; a quoted literal
adapts to `VARCHAR`. `x AT LOCAL` SHALL be `x AT TIME ZONE` the session's
zone (the SQL standard's form, PostgreSQL 17 and later). A NULL `x` or
`zone` SHALL give NULL. An `x` of another type (`TIME` among them) or a
`zone` that is not `VARCHAR` SHALL fail with category `type` and a message
containing `AT TIME ZONE` (or `timezone`) and the type.

`AT TIME ZONE` and `AT LOCAL` SHALL bind more tightly than every binary
operator and less tightly than `::` and unary minus, as in PostgreSQL. The
word `AT` starts the operator only when `TIME ZONE` or `LOCAL` follows it;
otherwise it stays a name, so `SELECT x at FROM t` keeps naming a column
`at`.

#### Scenario: Both directions
- **WHEN** the session's time zone is `UTC` and `SELECT TIMESTAMP '2024-07-01 12:00' AT TIME ZONE 'Europe/Berlin' AS a, TIMESTAMPTZ '2024-07-01 12:00+00' AT TIME ZONE 'Europe/Berlin' AS b, typeof(TIMESTAMP '2024-07-01 12:00' AT TIME ZONE 'UTC') AS c, typeof(TIMESTAMPTZ '2024-07-01 12:00+00' AT TIME ZONE 'UTC') AS d, timezone('America/New_York', TIMESTAMPTZ '2024-07-01 12:00+00') AS e, DATE '2024-07-01' AT TIME ZONE 'Asia/Tokyo' AS f, '2024-07-01 12:00+02' AT TIME ZONE 'UTC' AS g` is executed
- **THEN** the row is `('2024-07-01 10:00:00+00', '2024-07-01 14:00:00', 'TIMESTAMP WITH TIME ZONE', 'TIMESTAMP', '2024-07-01 08:00:00', '2024-06-30 15:00:00+00', '2024-07-01 10:00:00')`

#### Scenario: AT LOCAL
- **WHEN** `SET TimeZone = 'Europe/Berlin'` and then `SELECT TIMESTAMPTZ '2024-07-01 12:00+00' AT LOCAL AS a, TIMESTAMP '2024-07-01 12:00' AT LOCAL AS b` are executed
- **THEN** the row is `('2024-07-01 14:00:00', '2024-07-01 12:00:00+02')`

#### Scenario: Zones per row and NULLs
- **WHEN** the session's time zone is `UTC` and `SELECT x AT TIME ZONE z AS l FROM (VALUES (TIMESTAMPTZ '2024-07-01 12:00+00', 'Europe/Berlin'), (TIMESTAMPTZ '2024-07-01 12:00+00', 'america/new_york'), (TIMESTAMPTZ '2024-07-01 12:00+00', NULL), (NULL, 'UTC')) AS t(x, z)` is executed
- **THEN** the rows are `('2024-07-01 14:00:00')`, `('2024-07-01 08:00:00')`, `(NULL)`, `(NULL)` in that order

#### Scenario: Daylight-saving changes through AT TIME ZONE
- **WHEN** the session's time zone is `UTC` and `SELECT TIMESTAMP '2024-03-31 02:30' AT TIME ZONE 'Europe/Berlin' AS a, TIMESTAMP '2024-10-27 02:30' AT TIME ZONE 'Europe/Berlin' AS b` is executed
- **THEN** the row is `('2024-03-31 01:30:00+00', '2024-10-27 01:30:00+00')`

#### Scenario: Precedence
- **WHEN** the session's time zone is `UTC` and `SELECT TIMESTAMPTZ '2024-07-01 12:00+00' AT TIME ZONE 'Europe/Berlin' + INTERVAL '1 hour' AS a, x at FROM (VALUES (1)) AS t(x)` is executed
- **THEN** the columns are named `a` and `at`, and the row is `('2024-07-01 15:00:00', 1)`

#### Scenario: AT TIME ZONE errors
- **WHEN** `SELECT TIME '10:00' AT TIME ZONE 'UTC'`, `SELECT TIMESTAMP '2024-07-01 12:00' AT TIME ZONE 2` and `SELECT timezone('Mars/Olympus', TIMESTAMP '2024-07-01 12:00')` are executed
- **THEN** the first two fail with category `type` and messages containing `AT TIME ZONE` and `TIME`, and `AT TIME ZONE` and `BIGINT`; the third with category `execution` and a message containing `Mars/Olympus`

### Requirement: Clock functions
The system SHALL provide the clock functions of PostgreSQL and DuckDB
(decided 2026-12-03):

| Function | Type | Value |
|---|---|---|
| `current_timestamp`, `now()` | `TIMESTAMP WITH TIME ZONE` | the instant the transaction started |
| `localtimestamp` | `TIMESTAMP` | that instant's local time in the session's time zone |
| `current_date` | `DATE` | that instant's local date in the session's time zone |

The instant SHALL be read from the operating system's clock once per
transaction, in microseconds, when the transaction begins: at `BEGIN`, or,
outside a transaction, when the statement starts (decided 2026-12-06, as
PostgreSQL and DuckDB). Every use in a transaction (every statement, row
and subquery) sees the same value; the local values follow the session's
time zone at the moment they are evaluated. `current_timestamp`, `localtimestamp` and `current_date` are
written without parentheses, as in the SQL standard, `now` with empty
parentheses; names match case-insensitively. A column, alias or CTE
column of the same name SHALL take precedence over `current_date`,
`current_timestamp` and `localtimestamp`, as in DuckDB 2.0.1 (tested;
PostgreSQL reserves the words). `now` with arguments SHALL fail with
category `binding` and a message containing `now`.

#### Scenario: Types of the clock functions
- **WHEN** `SELECT typeof(current_timestamp), typeof(now()), typeof(localtimestamp), typeof(current_date), typeof(CURRENT_TIMESTAMP)` is executed
- **THEN** the row is `('TIMESTAMP WITH TIME ZONE', 'TIMESTAMP WITH TIME ZONE', 'TIMESTAMP', 'DATE', 'TIMESTAMP WITH TIME ZONE')`

#### Scenario: One instant per statement
- **WHEN** `SELECT count(DISTINCT now()) AS a, min(now() = current_timestamp) AS b, min(CAST(now() AS DATE) = current_date) AS c, min(localtimestamp = CAST(now() AS TIMESTAMP)) AS d, min((SELECT now()) = now()) AS e FROM (VALUES (1), (2), (3)) AS t(x)` is executed
- **THEN** the row is `(1, true, true, true, true)`

#### Scenario: The clock is read
- **WHEN** `SELECT now() > TIMESTAMPTZ '2026-01-01 00:00:00+00' AND now() < TIMESTAMPTZ '2200-01-01 00:00:00+00'` is executed
- **THEN** the result is `(true)`

#### Scenario: Local values follow the session's time zone
- **WHEN** `SET TimeZone = '+14:00'` and `SELECT localtimestamp - (now() AT TIME ZONE 'UTC') AS a`, then `SET TimeZone = '-12:00'` and the same query are executed
- **THEN** the first returns `('14:00:00')` and the second `('-12:00:00')`

#### Scenario: Columns take precedence
- **WHEN** `SELECT current_date, current_timestamp FROM (VALUES (1, 2)) AS t(current_date, current_timestamp)` and `SELECT now(1)` are executed
- **THEN** the first returns `(1, 2)`; the second fails with category `binding` and a message containing `now`

#### Scenario: One instant per transaction
- **WHEN** `BEGIN`, `CREATE TABLE c AS SELECT now() AS t, current_date AS d`, `SELECT count(*) FROM 'testdata/dictionary_fallback.parquet'`, `SELECT t = now() AS a, d = current_date AS b FROM c` and `ROLLBACK` are executed
- **THEN** the last select returns `(true, true)`

### Requirement: LIKE and ILIKE
`s LIKE p` SHALL be true when the string `s` matches the pattern `p`, in
which `_` matches exactly one character (a Unicode code point), `%`
matches any sequence of zero or more characters, and every other character
matches itself; the whole of `s` must match. `s NOT LIKE p` SHALL be `NOT
(s LIKE p)`. `ILIKE` and `NOT ILIKE` SHALL do the same after mapping every
character of `s` and `p` other than the escape character to lower case as
`lower` does. Without an `ESCAPE` clause the backslash SHALL be the escape
character, as in PostgreSQL (a deviation from the SQL standard, DuckDB and
SQLite, which have no default escape character): an escape character makes
the character after it match itself (`\%`, `\_`, `\\`). `ESCAPE e` SHALL
name the escape character instead; `ESCAPE ''` SHALL mean no escape
character. A pattern that ends with an escape character SHALL fail with
category `execution` and a message containing `escape`; an `ESCAPE` value
of more than one character SHALL fail with category `execution` and a
message containing `ESCAPE`. When `s`, `p` or `e` is NULL the result SHALL
be NULL. `s`, `p` and `e` SHALL each be a `VARCHAR` or a literal and may be
any expression; another type (also `BYTEA`) SHALL fail with category `type`
and a message containing `LIKE` (or `ILIKE`). `LIKE` and `ILIKE` SHALL bind
tighter than comparison operators and looser than `||` and arithmetic, as
`BETWEEN` and `IN` do; `LIKE`, `ILIKE` and `ESCAPE` SHALL be keywords.

#### Scenario: Wildcards
- **WHEN** `SELECT 'hello' LIKE 'h%' AS a, 'hello' LIKE 'h_llo' AS b, 'hello' LIKE 'h_lo' AS c, 'hello' LIKE '%ll%' AS d, 'hello' LIKE 'hello' AS e, 'hello' LIKE 'Hello' AS f, '' LIKE '%' AS g, '' LIKE '_' AS h, 'aXbXc' LIKE 'a%b%c' AS i` is executed
- **THEN** the row is `(true, true, false, true, true, false, true, false, true)`

#### Scenario: An underscore matches one character, not one byte
- **WHEN** `SELECT '日本語' LIKE '日_語' AS a, 'héllo' LIKE 'h_llo' AS b, 'héllo' LIKE 'h__llo' AS c` is executed
- **THEN** the row is `(true, true, false)`

#### Scenario: NOT LIKE and NULL
- **WHEN** `SELECT 'abc' NOT LIKE 'a%' AS a, 'abc' NOT LIKE 'x%' AS b, NULL LIKE 'a' AS c, 'a' LIKE NULL AS d, 'a' NOT LIKE NULL AS e, 'a' LIKE 'a' ESCAPE NULL AS f` is executed
- **THEN** the row is `(false, true, NULL, NULL, NULL, NULL)`

#### Scenario: Backslash escapes by default
- **WHEN** `SELECT 'a_b' LIKE 'a\_b' AS a, 'axb' LIKE 'a\_b' AS b, '50%' LIKE '50\%' AS c, '500' LIKE '50\%' AS d, 'a\b' LIKE 'a\\b' AS e` is executed
- **THEN** the row is `(true, false, true, false, true)`

#### Scenario: ESCAPE names another escape character or none
- **WHEN** `SELECT 'a%b' LIKE 'a!%b' ESCAPE '!' AS a, 'axb' LIKE 'a!%b' ESCAPE '!' AS b, 'a\b' LIKE 'a\b' ESCAPE '!' AS c, 'C:\dir\x' LIKE 'C:\dir\%' ESCAPE '' AS d` is executed
- **THEN** the row is `(true, false, true, true)`

#### Scenario: Pattern ending in the escape character
- **WHEN** `SELECT 'a\' LIKE 'a\'`, then `SELECT 'a' LIKE 'a!' ESCAPE '!'` is executed
- **THEN** each fails with category `execution` and a message containing `escape`

#### Scenario: ESCAPE longer than one character
- **WHEN** `SELECT 'ab' LIKE 'a%' ESCAPE 'xy'` is executed
- **THEN** it fails with category `execution` and a message containing `ESCAPE`

#### Scenario: ILIKE ignores case
- **WHEN** `SELECT 'ABC' ILIKE 'abc' AS a, 'ÄÖÜ' ILIKE 'äöü%' AS b, 'Ǆ' ILIKE 'ǆ' AS c, 'abc' NOT ILIKE 'A%' AS d, 'A_C' ILIKE 'a\_c' AS e, 'ABC' ILIKE 'a\_c' AS f` is executed
- **THEN** the row is `(true, true, true, false, true, false)`

#### Scenario: Patterns from columns
- **WHEN** `SELECT s, p, s LIKE p AS m FROM (VALUES ('abc', 'a%'), ('abc', '%d'), ('a_c', 'a\_c'), (NULL, '%'), ('x', NULL)) AS t(s, p)` is executed
- **THEN** the rows are `('abc', 'a%', true)`, `('abc', '%d', false)`, `('a_c', 'a\_c', true)`, `(NULL, '%', NULL)`, `('x', NULL, NULL)` in that order

#### Scenario: Precedence
- **WHEN** `SELECT 'ab' LIKE 'a%' = true AS a, NOT 'ab' LIKE 'x%' AS b, 'a' || 'b' LIKE 'ab' AS c, 'ab' LIKE 'a' || '%' AS d, 'ab' LIKE 'a%' AND 'c' LIKE 'c' AS e` is executed
- **THEN** the row is `(true, true, true, true, true)`

#### Scenario: LIKE needs text
- **WHEN** `SELECT 123 LIKE '1%'`, then `SELECT X'61' LIKE 'a'`, then `SELECT 'a' ILIKE 1` is executed
- **THEN** the first two fail with category `type` and a message containing `LIKE`, the third with category `type` and a message containing `ILIKE`

#### Scenario: LIKE in a WHERE clause
- **WHEN** `SELECT name FROM (VALUES ('PROMO BRUSHED'), ('STANDARD BRASS'), ('promo tin'), (NULL)) AS t(name) WHERE name LIKE 'PROMO%' OR name LIKE '%BRASS'` is executed
- **THEN** the rows are `('PROMO BRUSHED')`, `('STANDARD BRASS')` in that order

### Requirement: Substrings
Each substring function SHALL return part of a string: `substring(s FROM
a FOR n)`, `substring(s, a, n)` and `substr(s, a, n)` SHALL return the characters of `s` at positions `a` to `a + n - 1`
(positions count Unicode code points from 1); positions outside `s`
contribute nothing, so a start below 1 only shortens the result, as the SQL
standard and PostgreSQL define it (DuckDB and SQLite count negative starts
from the end instead). Without a length (`substring(s FROM a)`,
`substring(s, a)`, `substr(s, a)`) the result SHALL run to the end of `s`;
`substring(s FOR n)` SHALL start at 1. A negative length SHALL fail with
category `execution` and a message containing `negative substring length`.
`left(s, n)` SHALL return the first `n` characters and `right(s, n)` the
last `n`; a negative `n` SHALL return all but the last (for `left`) or first
(for `right`) `|n|` characters. `overlay(s PLACING r FROM a FOR n)` SHALL
return `substring(s, 1, a - 1) || r || substring(s, a + n)`, and without
`FOR` `n` SHALL be the length of `r`; a start below 1 SHALL fail with
category `execution` as a negative substring length does.
`split_part(s, d, k)` SHALL split `s` at every occurrence of `d` and return
the `k`-th part (from the end when `k` is negative), or `''` when there is
no such part; an empty `d` SHALL leave `s` whole (one part), and `k = 0`
SHALL fail with category `execution` and a message containing `field
position`. All of these SHALL return NULL when any argument is NULL. Text
arguments SHALL be `VARCHAR` or literals and positions, lengths and counts
integers (any integer type) or literals; another type SHALL fail with
category `type` and a message containing the function name.

#### Scenario: Both spellings of substring
- **WHEN** `SELECT substring('hello' FROM 2 FOR 3) AS a, substring('hello', 2, 3) AS b, substr('hello', 2, 3) AS c, substring('hello' FROM 2) AS d, substr('hello', 2) AS e, substring('hello' FOR 2) AS f, substring('日本語', 2, 1) AS g` is executed
- **THEN** the row is `('ell', 'ell', 'ell', 'ello', 'ello', 'he', '本')`

#### Scenario: Positions outside the string
- **WHEN** `SELECT substring('hello', 0, 2) AS a, substring('hello', -1, 3) AS b, substring('hello', 4, 10) AS c, substring('hello', 9) AS d, substring('hello', 2, 0) AS e` is executed
- **THEN** the row is `('h', 'h', 'lo', '', '')`

#### Scenario: Negative substring length
- **WHEN** `SELECT substring('hello', 2, -1)` is executed
- **THEN** it fails with category `execution` and a message containing `negative substring length`

#### Scenario: NULL arguments of substring
- **WHEN** `SELECT substring(NULL, 1, 2) AS a, substring('hello', NULL, 2) AS b, substring('hello' FROM 1 FOR NULL) AS c` is executed
- **THEN** the row is `(NULL, NULL, NULL)`

#### Scenario: left and right
- **WHEN** `SELECT left('héllo', 2) AS a, right('hello', 2) AS b, left('hello', -2) AS c, right('hello', -2) AS d, right('abc', 5) AS e, left('hello', -10) AS f, left(NULL, 2) AS g` is executed
- **THEN** the row is `('hé', 'lo', 'hel', 'llo', 'abc', '', NULL)`

#### Scenario: overlay
- **WHEN** `SELECT overlay('hello' PLACING 'XX' FROM 2 FOR 3) AS a, overlay('hello' PLACING 'XX' FROM 2) AS b, overlay('hello' PLACING 'XX' FROM 9 FOR 1) AS c, overlay('日本語' PLACING 'x' FROM 2 FOR 1) AS d` is executed
- **THEN** the row is `('hXXo', 'hXXlo', 'helloXX', '日x語')`, and `SELECT overlay('hello' PLACING 'XX' FROM 0 FOR 1)` fails with category `execution`

#### Scenario: split_part
- **WHEN** `SELECT split_part('a,b,c', ',', 2) AS a, split_part('a,b,c', ',', -1) AS b, split_part('a,b,c', ',', -3) AS c, split_part('a,b', ',', 5) AS d, split_part('a,b', '', 1) AS e, split_part('', ',', 1) AS f` is executed
- **THEN** the row is `('b', 'c', 'a', '', 'a,b', '')`, and `SELECT split_part('a,b', ',', 0)` fails with category `execution` and a message containing `field position`

#### Scenario: Argument types of substring functions
- **WHEN** `SELECT substring('hello', 1.5)`, then `SELECT left(5, 1)`, then `SELECT substr('hello', CAST(2 AS SMALLINT), CAST(2 AS TINYINT))` is executed
- **THEN** the first fails with category `type` containing `substring`, the second with category `type` containing `left`, and the third returns `('el')`

### Requirement: Searching strings
`position(x IN s)` and `strpos(s, x)` SHALL return the position (in
characters, from 1) of the first occurrence of `x` in `s` as `BIGINT`, 0
when there is none, and 1 for an empty `x`. `starts_with(s, x)`,
`ends_with(s, x)` and `contains(s, x)` SHALL return whether `s` starts with,
ends with or contains `x` (true for an empty `x`). All SHALL return NULL
when an argument is NULL; arguments SHALL be `VARCHAR` or literals, and
another type SHALL fail with category `type`.

#### Scenario: Positions
- **WHEN** `SELECT position('l' IN 'hello') AS a, strpos('hello', 'l') AS b, position('x' IN 'abc') AS c, position('' IN 'abc') AS d, position('é' IN 'héllo') AS e, strpos('日本語', '語') AS f, strpos('ab', NULL) AS g, typeof(strpos('a', 'a')) AS h` is executed
- **THEN** the row is `(3, 3, 0, 1, 2, 3, NULL, 'BIGINT')`

#### Scenario: Prefixes, suffixes and containment
- **WHEN** `SELECT starts_with('hello', 'he') AS a, starts_with('hello', 'lo') AS b, ends_with('hello', 'lo') AS c, contains('hello', 'ell') AS d, contains('hello', 'xyz') AS e, starts_with('abc', '') AS f, contains(NULL, 'a') AS g` is executed
- **THEN** the row is `(true, false, true, true, false, true, NULL)`

### Requirement: Trimming and padding
`trim([BOTH | LEADING | TRAILING] [chars] FROM s)` SHALL remove from the
start (`LEADING`), the end (`TRAILING`) or both ends (`BOTH`, the default)
of `s` every character that occurs in `chars` (a space when `chars` is
left out); `trim(s)` SHALL equal `trim(BOTH FROM s)`. `btrim(s[, chars])`,
`ltrim(s[, chars])` and `rtrim(s[, chars])` SHALL equal the `BOTH`,
`LEADING` and `TRAILING` forms. `lpad(s, n[, fill])` and `rpad(s, n[,
fill])` SHALL fill `s` to `n` characters on the left or right by repeating
`fill` (a space when left out), and cut `s` to its first `n` characters
when it is longer; an empty `fill` or `n` below 1 SHALL return `s` cut to
`max(n, 0)` characters. `repeat(s, n)` SHALL return `s` repeated `n`
times, `''` for `n` below 1. A result longer than 1 GiB (1,073,741,824
bytes, PostgreSQL's limit for a text value) SHALL fail with category
`execution` and a message containing `too long`, before the memory is
allocated. All SHALL return NULL when an argument is NULL; text arguments
SHALL be `VARCHAR` or literals and counts integers or literals, another
type SHALL fail with category `type`.

#### Scenario: trim forms
- **WHEN** `SELECT trim('  a  ') || '|' AS a, trim(LEADING FROM '  a  ') || '|' AS b, trim(TRAILING 'ab' FROM 'xabba') AS c, trim('ab' FROM 'abxba') AS d, trim(BOTH FROM '  a  ') || '|' AS e, trim(NULL) AS f` is executed
- **THEN** the row is `('a|', 'a  |', 'x', 'x', 'a|', NULL)`

#### Scenario: btrim, ltrim and rtrim
- **WHEN** `SELECT btrim('xax', 'x') AS a, btrim('  a  ') AS b, ltrim('xyxa', 'xy') AS c, ltrim('  a') AS d, rtrim('axx', 'x') AS e, rtrim('a  ') || '|' AS f` is executed
- **THEN** the row is `('a', 'a', 'a', 'a', 'a', 'a|')`

#### Scenario: Padding
- **WHEN** `SELECT lpad('7', 3, '0') AS a, rpad('7', 3, '0') AS b, lpad('héllo', 7, 'ab') AS c, rpad('hi', 5, 'xy') AS d, lpad('hello', 3, '0') AS e, lpad('ab', 5) AS f, lpad('ab', 5, '') AS g, lpad('ab', -1, 'x') AS h` is executed
- **THEN** the row is `('007', '700', 'abhéllo', 'hixyx', 'hel', '   ab', 'ab', '')`

#### Scenario: repeat
- **WHEN** `SELECT repeat('ab', 3) AS a, repeat('é', 3) AS b, repeat('ab', 0) AS c, repeat('ab', -1) AS d, repeat(NULL, 2) AS e` is executed
- **THEN** the row is `('ababab', 'ééé', '', '', NULL)`

#### Scenario: Results that are too long
- **WHEN** `SELECT repeat('ab', 600000000)`, then `SELECT lpad('a', 2000000000, 'x')` is executed
- **THEN** each fails with category `execution` and a message containing `too long`

### Requirement: Building and changing strings
`concat(x1, ..., xn)` (at least one argument) SHALL join the value texts of
its non-NULL arguments of any type, as `||` writes them, and return `''`
when all are NULL. `concat_ws(sep, x1, ..., xn)` (at least two arguments)
SHALL join the non-NULL `xi` with `sep` between them, and return NULL when
`sep` is NULL. A list argument SHALL fail with category `type`, as `||`
does. `replace(s, from, to)` SHALL replace every occurrence of `from` in `s`
by `to` (an empty `from` replaces nothing). `translate(s, from, to)` SHALL
replace every character of `s` that occurs in `from` by the character at
the same position in `to`, or drop it when `to` is shorter. `reverse(s)`
SHALL reverse the characters of `s`. `initcap(s)` SHALL write the first
character of every word with `upper` and the others with `lower`, where a
word is a run of ASCII letters, ASCII digits and non-ASCII characters (so
`'o''neil'` becomes `'O''Neil'`). Except for `concat` and `concat_ws`, all
SHALL return NULL when an argument is NULL; their arguments SHALL be
`VARCHAR` or literals, and another type SHALL fail with category `type`.

#### Scenario: concat and concat_ws
- **WHEN** `SELECT concat('a', 1, NULL, true, 2.50) AS a, concat(NULL, NULL) AS b, concat_ws('-', 'a', NULL, 'b') AS c, concat_ws(',', 1, 2.5, true) AS d, concat_ws(NULL, 'a') AS e` is executed
- **THEN** the row is `('a1true2.50', '', 'a-b', '1,2.5,true', NULL)`

#### Scenario: concat needs arguments
- **WHEN** `SELECT concat()`, then `SELECT concat_ws(',')` is executed
- **THEN** the first fails with category `binding` containing `concat`, the second with category `binding` containing `concat_ws`

#### Scenario: replace and translate
- **WHEN** `SELECT replace('abab', 'b', 'c') AS a, replace('abc', '', 'x') AS b, replace('abc', 'b', NULL) AS c, translate('abc', 'ab', 'xy') AS d, translate('abcd', 'abc', 'x') AS e, translate('héllo', 'él', 'EL') AS f` is executed
- **THEN** the row is `('acac', 'abc', NULL, 'xyc', 'xd', 'hELLo')`

#### Scenario: reverse and initcap
- **WHEN** `SELECT reverse('a日b') AS a, reverse('') AS b, initcap('hELLO wORLD-foo_bar 1abc éTÉ') AS c, initcap('o''neil mcdonald') AS d, initcap(NULL) AS e` is executed
- **THEN** the row is `('b日a', '', 'Hello World-Foo_Bar 1abc Été', 'O''Neil Mcdonald', NULL)`

### Requirement: Character codes and lengths
`ascii(s)` SHALL return the code point of the first character of `s` as
`BIGINT`, 0 for `''`. `chr(n)` SHALL return the character with code point
`n`; 0, a negative number, a surrogate (U+D800 to U+DFFF) or a number above
U+10FFFF SHALL fail with category `execution` and a message containing
`chr`. `char_length(s)` and `character_length(s)` SHALL equal `length(s)`
for a `VARCHAR`. `octet_length(s)` SHALL return the number of bytes of a
`VARCHAR` (in UTF-8) or `BYTEA` as `BIGINT`. All SHALL return NULL for
NULL; another argument type SHALL fail with category `type`.

#### Scenario: Character codes
- **WHEN** `SELECT ascii('A') AS a, ascii('é') AS b, ascii('') AS c, chr(65) AS d, chr(233) AS e, chr(26085) AS f, ascii(NULL) AS g, chr(NULL) AS h` is executed
- **THEN** the row is `(65, 233, 0, 'A', 'é', '日', NULL, NULL)`

#### Scenario: Invalid code points
- **WHEN** `SELECT chr(0)`, then `SELECT chr(-1)`, then `SELECT chr(55296)`, then `SELECT chr(1114112)` is executed
- **THEN** each fails with category `execution` and a message containing `chr`

#### Scenario: Lengths in characters and bytes
- **WHEN** `SELECT char_length('héllo') AS a, character_length('日本') AS b, octet_length('héllo') AS c, octet_length(X'C3A9') AS d, char_length(NULL) AS e, typeof(octet_length('a')) AS f` is executed
- **THEN** the row is `(5, 2, 6, 2, NULL, 'BIGINT')`

### Requirement: OR conditions in joins
A `WHERE` or `ON` conjunct that is an `OR` over a join SHALL be planned as
follows. Results SHALL be the same as without these rules, NULLs included
(both rewrites hold under three-valued logic).

The branches of an `OR` are its operands, with nested `OR`s flattened. A
branch's conjuncts are its `AND` operands.

- **Common conditions:** a conjunct that appears in every branch (the same
  expression after binding, column references included) SHALL be taken out
  of the `OR`: `(a AND b) OR (a AND c)` SHALL be treated as `a AND (b OR
  c)`. When a branch has no other conjunct, the remaining `OR` SHALL be
  dropped: `a OR (a AND c)` SHALL be treated as `a`. Each condition taken
  out SHALL then be handled as a conjunct of its own under "Join pushdown".
  An equality between an expression over one input's columns and one over
  the other's SHALL be used as a hash-join key, so the join does not
  compare every pair of rows.
- **Derived filters:** when every branch of an `OR` has at least one
  conjunct that references the columns of only one input, the system SHALL
  filter that input with the `OR` over the branches of the `AND` of those
  conjuncts. It SHALL do so only where "Join pushdown" lets a conjunct over
  only that input be pushed (never into the NULL-supplying side of an outer
  join from `WHERE`, and never into a preserved side from `ON`). The `OR`
  itself SHALL still be evaluated where it was. Such a filter SHALL skip
  Parquet row groups and files like any pushed conjunct.

Expressions in a common condition or a derived filter MAY be evaluated on
input rows the join would discard, as with every pushed conjunct, so an
error such as a division by zero MAY occur for them.

The scenarios that read `testdata/pruning.parquet` (capability
`parquet-reader`, "Row-group pruning": `n` from 0 to 1999 in row groups of
1,000 rows) fail with category `io` when the second row group is read, so
they also check that a filter was pushed.

#### Scenario: A condition common to every branch is a join key
- **WHEN** the query `SELECT a.k, a.x, b.y FROM (VALUES (1, 'p'), (2, 'q'), (3, 'r'), (NULL, 's')) AS a(k, x), (VALUES (1, 10), (2, 20), (3, 30), (NULL, 40)) AS b(k, y) WHERE (a.k = b.k AND a.x = 'p') OR (a.k = b.k AND b.y >= 30) ORDER BY a.k` is executed
- **THEN** the rows are `(1, 'p', 10)`, `(3, 'r', 30)` in that order, and the join hashes on `a.k = b.k` with the rest of the `OR` as its residual

#### Scenario: A branch made only of common conditions drops the OR
- **WHEN** the query `SELECT a.k, b.y FROM (VALUES (1), (2), (3), (NULL)) AS a(k), (VALUES (1, 10), (2, 20), (3, 30), (NULL, 40)) AS b(k, y) WHERE a.k = b.k OR (a.k = b.k AND b.y > 100) ORDER BY a.k` is executed
- **THEN** the rows are `(1, 10)`, `(2, 20)`, `(3, 30)` in that order, and the join hashes on `a.k = b.k` without a residual

#### Scenario: A common condition on one side is pushed into that side
- **WHEN** the query `SELECT count(*) FROM 'testdata/pruning.parquet' AS p, (VALUES (1), (2), (3)) AS v(n) WHERE (p.n < 3 AND v.n = 1) OR (p.n < 3 AND v.n = 2)` is executed
- **THEN** the single row is `(6)`

#### Scenario: Derived filter after a common join key
- **WHEN** the query `SELECT p.n, v.t FROM 'testdata/pruning.parquet' AS p, (VALUES (1, 'one'), (2, 'two')) AS v(n, t) WHERE (p.n = v.n AND p.n < 2) OR (p.n = v.n AND p.n = 2 AND v.t = 'two') ORDER BY p.n` is executed
- **THEN** the rows are `(1, 'one')`, `(2, 'two')` in that order

#### Scenario: Derived filter without a join key
- **WHEN** the query `SELECT p.n, v.n FROM 'testdata/pruning.parquet' AS p, (VALUES (10), (20), (30)) AS v(n) WHERE (p.n = 1 AND v.n = 10) OR (p.n = 2 AND v.n = 20) ORDER BY p.n` is executed
- **THEN** the rows are `(1, 10)`, `(2, 20)` in that order

#### Scenario: No derived filter when a branch has no conjunct over the input
- **WHEN** the query `SELECT a.k, b.k FROM (VALUES (1), (2)) AS a(k), (VALUES (2), (3)) AS b(k) WHERE (a.k = 1 AND b.k = 2) OR b.k = 3 ORDER BY a.k, b.k` is executed
- **THEN** the rows are `(1, 2)`, `(1, 3)`, `(2, 3)` in that order

#### Scenario: WHERE derives filters only for the preserved side of an outer join
- **WHEN** the queries `SELECT p.n, v.t FROM 'testdata/pruning.parquet' AS p LEFT JOIN (VALUES (1, 'one')) AS v(n, t) ON p.n = v.n WHERE (p.n = 1 AND v.t = 'one') OR (p.n = 2 AND v.t IS NULL) ORDER BY p.n` and `SELECT a.k, b.k FROM (VALUES (1), (2)) AS a(k) LEFT JOIN (VALUES (1), (2)) AS b(k) ON a.k = b.k WHERE (a.k = 1 AND b.k IS NULL) OR (a.k = 2 AND b.k + 0 IS NULL)` are executed
- **THEN** the first returns `(1, 'one')`, `(2, NULL)` in that order; the second returns no rows

#### Scenario: A common condition on the NULL-supplying side stays above the join
- **WHEN** the query `SELECT a.k, b.k FROM (VALUES (1), (2), (3)) AS a(k) LEFT JOIN (VALUES (1), (2), (3)) AS b(k) ON a.k = b.k WHERE (a.k = 1 AND b.k IS NULL) OR (a.k = 3 AND b.k IS NULL)` is executed
- **THEN** no rows are returned

#### Scenario: ON derives filters only for the NULL-supplying side
- **WHEN** the queries `SELECT v.n, p.n FROM (VALUES (1), (2000)) AS v(n) LEFT JOIN 'testdata/pruning.parquet' AS p ON (p.n = v.n AND p.n < 2) OR (p.n = v.n AND p.n = 5) ORDER BY v.n` and `SELECT v.n, p.n FROM (VALUES (1), (2), (3)) AS v(n) LEFT JOIN 'testdata/pruning.parquet' AS p ON (p.n = 1 AND v.n = 1) OR (p.n = 2 AND v.n = 3) ORDER BY v.n` are executed
- **THEN** the first returns `(1, 1)`, `(2000, NULL)` in that order; the second returns `(1, 1)`, `(2, NULL)`, `(3, 2)` in that order

#### Scenario: OR conditions in a join of three inputs
- **WHEN** the query `SELECT a.k, c.z FROM (VALUES (1), (2)) AS a(k), (VALUES (1), (2)) AS b(k), (VALUES (1, 'x'), (2, 'y')) AS c(k, z) WHERE (a.k = b.k AND b.k = c.k AND c.z = 'x') OR (a.k = b.k AND b.k = c.k AND a.k = 2) ORDER BY a.k` is executed
- **THEN** the rows are `(1, 'x')`, `(2, 'y')` in that order, and both joins hash on their key

### Requirement: Set operations
The system SHALL combine the rows of two queries with `left UNION [ALL |
DISTINCT] right`, `left INTERSECT [ALL | DISTINCT] right` and `left EXCEPT
[ALL | DISTINCT] right`. Without `ALL` (or with `DISTINCT`), the result SHALL
contain each distinct row once:

- `UNION`: every row that is in the left or the right input;
- `INTERSECT`: every row that is in both inputs;
- `EXCEPT`: every row of the left input that is not in the right input.

With `ALL`, duplicates SHALL be kept as multisets: a row that occurs `m`
times in the left input and `n` times in the right input SHALL occur `m +
n` times in `UNION ALL`, `min(m, n)` times in `INTERSECT ALL` and `max(m -
n, 0)` times in `EXCEPT ALL`.

Two rows SHALL be the same row when every column is not distinct, as for
`SELECT DISTINCT`: NULL equals NULL, NaN equals NaN, -0.0 equals 0.0.
Without `ORDER BY` the rows come in an unspecified order. `MINUS` SHALL NOT
be accepted as a spelling of `EXCEPT` (Oracle, Snowflake and Exasol accept it,
from documentation; PostgreSQL 18, DuckDB 2.0.1, SQLite and ClickHouse do not,
tested): `SELECT 1 MINUS SELECT 2` reads `minus` as a column alias and SHALL
fail with category `syntax`.

#### Scenario: UNION removes duplicates and keeps one NULL
- **WHEN** `SELECT x FROM (VALUES (1), (2), (NULL), (2)) AS t(x) UNION SELECT y FROM (VALUES (2), (3), (NULL)) AS u(y) ORDER BY 1` is executed
- **THEN** the rows are `(1)`, `(2)`, `(3)`, `(NULL)` in that order

#### Scenario: UNION ALL keeps every row
- **WHEN** `SELECT x FROM (VALUES (1), (2), (NULL), (2)) AS t(x) UNION ALL SELECT y FROM (VALUES (2), (3), (NULL)) AS u(y) ORDER BY 1` is executed
- **THEN** the rows are `(1)`, `(2)`, `(2)`, `(2)`, `(3)`, `(NULL)`, `(NULL)` in that order

#### Scenario: UNION DISTINCT is UNION
- **WHEN** `SELECT 1 AS a UNION DISTINCT SELECT 1 UNION DISTINCT SELECT 2 ORDER BY a` is executed
- **THEN** the rows are `(1)`, `(2)` in that order

#### Scenario: INTERSECT and INTERSECT ALL
- **WHEN** `SELECT x FROM (VALUES (1), (1), (1), (2), (NULL), (NULL)) AS t(x) INTERSECT SELECT y FROM (VALUES (1), (1), (NULL), (3)) AS u(y) ORDER BY 1` and the same query with `INTERSECT ALL` are executed
- **THEN** the first returns `(1)`, `(NULL)` in that order, and the second `(1)`, `(1)`, `(NULL)` in that order

#### Scenario: EXCEPT and EXCEPT ALL
- **WHEN** `SELECT x FROM (VALUES (1), (1), (1), (2), (NULL), (NULL)) AS t(x) EXCEPT SELECT y FROM (VALUES (1), (NULL)) AS u(y) ORDER BY 1` and the same query with `EXCEPT ALL` are executed
- **THEN** the first returns the single row `(2)`, and the second `(1)`, `(1)`, `(2)`, `(NULL)` in that order

#### Scenario: Rows of several columns
- **WHEN** `SELECT 1 AS a, 'x' AS b UNION SELECT 1, 'x' UNION SELECT 1, 'y' UNION SELECT NULL, 'x' ORDER BY b, a` is executed
- **THEN** the rows are `(1, 'x')`, `(NULL, 'x')`, `(1, 'y')` in that order

#### Scenario: Empty inputs
- **WHEN** `SELECT 1 AS a WHERE false UNION ALL SELECT 2`, `SELECT 1 AS a INTERSECT SELECT 1 WHERE false` and `SELECT 1 AS a EXCEPT SELECT 1 WHERE false` are executed
- **THEN** the first returns the single row `(2)`, the second no rows, and the third the single row `(1)`

#### Scenario: Parquet inputs
- **WHEN** `SELECT count(*) FROM (SELECT id FROM 'testdata/people.parquet' UNION ALL SELECT id FROM 'testdata/people.parquet') AS t` and the same query with `UNION` are executed
- **THEN** the first returns `(6)` and the second `(3)`

#### Scenario: MINUS is not EXCEPT
- **WHEN** `SELECT 1 MINUS SELECT 2` is executed
- **THEN** it fails with category `syntax`

### Requirement: Set operation precedence and parentheses
`INTERSECT` SHALL bind more tightly than `UNION` and `EXCEPT`; `UNION` and
`EXCEPT` SHALL bind equally and associate from left to right (SQL standard,
PostgreSQL 18, DuckDB 2.0.1 and ClickHouse, tested; SQLite evaluates strictly
from left to right). A query in parentheses SHALL be an operand of a set
operation and SHALL also be a statement on its own; parentheses may nest.

`WITH` before the first operand SHALL apply to the whole set operation, and
its CTEs SHALL be visible in every operand. `ORDER BY`, `LIMIT`, `OFFSET` and
`FETCH` after the last operand SHALL apply to the result of the whole set
operation. An operand with its own `WITH`, `ORDER BY`, `LIMIT`, `OFFSET` or
`FETCH` SHALL be written in parentheses; written without them, an operand
followed by `UNION`, `INTERSECT` or `EXCEPT` after such a clause SHALL fail
with category `syntax` and a message containing `parentheses`.

Limitation: where an expression or a `FROM` item may start, `((` is read as
a parenthesized expression or join, so a query whose first operand is
parenthesized SHALL NOT be recognized there: `FROM ((SELECT 1) UNION SELECT
2) AS t` fails with category `syntax`, while `FROM (SELECT 1 UNION (SELECT 2))
AS t` works. PostgreSQL 18 and DuckDB 2.0.1 accept both (tested).

#### Scenario: INTERSECT before UNION
- **WHEN** `SELECT 1 AS x UNION SELECT 2 INTERSECT SELECT 2 ORDER BY 1` and `(SELECT 1 AS x UNION SELECT 2) INTERSECT SELECT 2` are executed
- **THEN** the first returns `(1)`, `(2)` in that order, and the second the single row `(2)`

#### Scenario: UNION and EXCEPT from left to right
- **WHEN** `SELECT 1 AS x UNION ALL SELECT 1 EXCEPT SELECT 1` and `SELECT 1 AS x EXCEPT SELECT 1 UNION ALL SELECT 1` are executed
- **THEN** the first returns no rows, and the second the single row `(1)`

#### Scenario: Parenthesized operands with their own ORDER BY and LIMIT
- **WHEN** `(SELECT x FROM (VALUES (3), (1), (2)) AS t(x) ORDER BY x LIMIT 2) UNION ALL (SELECT 9) ORDER BY 1 DESC` is executed
- **THEN** the rows are `(9)`, `(2)`, `(1)` in that order

#### Scenario: A parenthesized query as a statement
- **WHEN** `(SELECT 1 AS a)` and `((SELECT 2 AS b ORDER BY 1))` are executed
- **THEN** the first returns the single row `(1)` with column `a`, and the second the single row `(2)` with column `b`

#### Scenario: WITH applies to every operand
- **WHEN** `WITH t(x) AS (VALUES (1), (2)) SELECT x FROM t UNION ALL SELECT x + 10 FROM t ORDER BY x` is executed
- **THEN** the rows are `(1)`, `(2)`, `(11)`, `(12)` in that order

#### Scenario: An operand with ORDER BY needs parentheses
- **WHEN** `SELECT 1 AS a ORDER BY 1 UNION SELECT 2` and `SELECT 1 AS a LIMIT 1 UNION ALL SELECT 2` are executed
- **THEN** both fail with category `syntax` and a message containing `parentheses`

#### Scenario: A first operand in parentheses inside FROM
- **WHEN** `SELECT count(*) FROM (SELECT 1 UNION ALL (SELECT 2)) AS t` and `SELECT count(*) FROM ((SELECT 1) UNION ALL SELECT 2) AS t` are executed
- **THEN** the first returns `(2)`, and the second fails with category `syntax`

### Requirement: Set operation columns and types
Both inputs of a set operation SHALL have the same number of columns;
otherwise the statement SHALL fail with category `binding` and a message
containing the operator (`UNION`, `INTERSECT` or `EXCEPT`) and `same number
of columns`. The result's column names SHALL be those of the first operand
(of the leftmost one in a chain).

Each result column's type SHALL be the common type of the two inputs'
columns by the rule of `VALUES` columns ("Literals adapt to their context"):
types that widen losslessly combine (`BIGINT` and `DECIMAL(2,1)` to
`DECIMAL(20,1)`, `DATE` and `TIMESTAMP` to `TIMESTAMP`), a NULL literal takes
the other side's type, a quoted literal adapts to the other side's type
(failing as its cast would), and two quoted literals are `VARCHAR`. Any other
pair of types SHALL fail with category `type` and a message containing the
operator and both type names, with a hint to use `CAST`. A chain of set
operations SHALL combine types operation by operation, in the order of
evaluation. This is PostgreSQL 18's behavior (tested); DuckDB 2.0.1 combines
more loosely (`INTEGER` with `VARCHAR` to `VARCHAR`, with `BOOLEAN` to
`INTEGER`, tested).

List columns SHALL combine as list types do (see the `sql-types` spec,
"List values"), and `UNION`, `INTERSECT` and `EXCEPT` SHALL compare them as
lists compare (see the `sql-types` spec, "List comparison and ordering").

#### Scenario: Different numbers of columns
- **WHEN** `SELECT 1, 2 UNION SELECT 1` and `SELECT 1 EXCEPT SELECT 1, 2` are executed
- **THEN** both fail with category `binding`, the first with a message containing `UNION` and `same number of columns`, the second with one containing `EXCEPT` and `same number of columns`

#### Scenario: Names come from the first operand
- **WHEN** `SELECT 1 AS a, 2 AS b UNION ALL SELECT 3 AS c, 4 AS d ORDER BY a` is executed
- **THEN** the columns are named `a` and `b`, and the rows are `(1, 2)`, `(3, 4)` in that order

#### Scenario: Types widen to a common type
- **WHEN** `SELECT a, typeof(a) FROM (SELECT 1 AS a UNION ALL SELECT 2.5) AS t ORDER BY a` and `SELECT typeof(a) FROM (SELECT DATE '2024-01-01' AS a UNION SELECT TIMESTAMP '2024-01-02 03:00') AS t LIMIT 1` are executed
- **THEN** the first returns `(1.0, 'DECIMAL(20,1)')`, `(2.5, 'DECIMAL(20,1)')` in that order, and the second `('TIMESTAMP')`

#### Scenario: Literals adapt to the other side
- **WHEN** `SELECT a, typeof(a) FROM (SELECT 1 AS a UNION ALL SELECT '2' UNION ALL SELECT NULL) AS t ORDER BY a` and `SELECT typeof(a) FROM (SELECT 'x' AS a UNION SELECT 'y') AS t LIMIT 1` are executed
- **THEN** the first returns `(1, 'BIGINT')`, `(2, 'BIGINT')`, `(NULL, 'BIGINT')` in that order, and the second `('VARCHAR')`

#### Scenario: Types without a common type
- **WHEN** `SELECT 1 AS a UNION SELECT CAST('x' AS VARCHAR)`, `SELECT 1 AS a INTERSECT SELECT true` and `SELECT 1 AS a UNION ALL SELECT 'x'` are executed
- **THEN** the first fails with category `type` and a message containing `UNION`, `BIGINT` and `VARCHAR`, the second with category `type` and a message containing `INTERSECT`, `BIGINT` and `BOOLEAN`, and the third with category `type` (`'x'` is no `BIGINT`)

#### Scenario: List columns
- **WHEN** `SELECT count(*) FROM (SELECT i FROM 'testdata/lists.parquet' UNION ALL SELECT i FROM 'testdata/lists.parquet') AS t` and `SELECT count(*) FROM (SELECT i FROM 'testdata/lists.parquet' UNION SELECT i FROM 'testdata/lists.parquet') AS t` are executed
- **THEN** the first returns `(8)` and the second `(4)` (the four lists of the file are distinct)

### Requirement: ORDER BY and LIMIT on set operations
`ORDER BY` after a set operation SHALL accept, per key, a column position,
a name of a result column (matched as in "Name matching"), or an expression
over result columns only (`ORDER BY -a`, `ORDER BY lower(name)`). This
follows DuckDB 2.0.1 (tested) and deviates from PostgreSQL 18 and SQLite,
which accept only names and positions (tested), for ease of use. Any other
column reference (a column of an operand's `FROM`, an alias that only a later
operand uses, a qualified name) SHALL fail with category `binding` and a
message containing `output column` and the names of the result columns.
Aggregate and window functions in such a key SHALL fail with category
`binding`. `LIMIT`, `OFFSET` and `FETCH` SHALL apply to the sorted result of
the whole set operation.

#### Scenario: Names, positions and expressions
- **WHEN** `SELECT 2 AS a UNION SELECT 1 UNION SELECT 3 ORDER BY a`, `SELECT 2 AS a UNION SELECT 1 UNION SELECT 3 ORDER BY 1 DESC` and `SELECT 2 AS a UNION SELECT 1 UNION SELECT 3 ORDER BY -a` are executed
- **THEN** the first returns `(1)`, `(2)`, `(3)` in that order, and the second and third `(3)`, `(2)`, `(1)` in that order

#### Scenario: Names match case-insensitively
- **WHEN** `SELECT 'b' AS Name UNION ALL SELECT 'A' ORDER BY lower(name)` is executed
- **THEN** the rows are `('A')`, `('b')` in that order

#### Scenario: Names that are no result column
- **WHEN** `SELECT x AS a FROM (VALUES (2)) AS t(x) UNION SELECT 1 ORDER BY x`, `SELECT 2 AS a UNION SELECT 1 AS b ORDER BY b` and `SELECT 2 AS a UNION SELECT 1 ORDER BY t.a` are executed
- **THEN** each fails with category `binding` and a message containing `output column` and `a`

#### Scenario: Aggregates in ORDER BY of a set operation
- **WHEN** `SELECT 2 AS a UNION SELECT 1 ORDER BY sum(a)` is executed
- **THEN** it fails with category `binding`

#### Scenario: LIMIT and OFFSET apply to the whole result
- **WHEN** `SELECT 3 AS a UNION SELECT 1 UNION SELECT 2 ORDER BY a LIMIT 2 OFFSET 1` and `SELECT 1 AS a UNION ALL SELECT 2 ORDER BY a DESC FETCH FIRST 1 ROW ONLY` are executed
- **THEN** the first returns `(2)`, `(3)` in that order, and the second the single row `(2)`

### Requirement: UNION BY NAME
`left UNION [ALL | DISTINCT] BY NAME right` SHALL match columns by name
instead of by position (DuckDB 2.0.1's spelling, tested). Names SHALL match
case-insensitively. The result SHALL have the left input's columns in their
order, with their names as the left input spells them, followed by the right
input's columns whose names the left input lacks, in their order. A column
that one input lacks SHALL be NULL in that input's rows. The type of a column
both inputs have SHALL be their common type as in "Set operation columns and
types"; a column only one input has SHALL keep its type. The inputs need not
have the same number of columns. Two columns of one input whose names match
SHALL fail with category `binding` and a message containing the name and
`more than once`. `BY NAME` after `INTERSECT` or `EXCEPT` SHALL fail with
category `syntax` and a message containing `BY NAME` (DuckDB has neither,
tested). PostgreSQL 18, SQLite and ClickHouse have no `BY NAME` (tested).

#### Scenario: Columns matched by name
- **WHEN** `SELECT 1 AS a, 2 AS b UNION ALL BY NAME SELECT 3 AS b, 4 AS c ORDER BY b` is executed
- **THEN** the columns are `a`, `b`, `c`, and the rows are `(1, 2, NULL)`, `(NULL, 3, 4)` in that order

#### Scenario: Names match case-insensitively and keep the left spelling
- **WHEN** `SELECT 1 AS A UNION ALL BY NAME SELECT 2 AS a ORDER BY 1` is executed
- **THEN** the only column is named `A`, and the rows are `(1)`, `(2)` in that order

#### Scenario: Without ALL duplicates are removed
- **WHEN** `SELECT 1 AS a, 'x' AS b UNION BY NAME SELECT 'x' AS b, 1 AS a` is executed
- **THEN** the single row is `(1, 'x')`

#### Scenario: Chains and types
- **WHEN** `SELECT a, b, c, typeof(a) FROM (SELECT 1 AS a UNION ALL BY NAME SELECT 2 AS b UNION ALL BY NAME SELECT 2.5 AS a, 3 AS c) AS t ORDER BY a NULLS FIRST` is executed
- **THEN** the rows are `(NULL, 2, NULL, 'DECIMAL(20,1)')`, `(1.0, NULL, NULL, 'DECIMAL(20,1)')`, `(2.5, NULL, 3, 'DECIMAL(20,1)')` in that order

#### Scenario: Duplicate names in one input
- **WHEN** `SELECT 1 AS a, 2 AS A UNION ALL BY NAME SELECT 3 AS a` is executed
- **THEN** it fails with category `binding` and a message containing `more than once`

#### Scenario: BY NAME only after UNION
- **WHEN** `SELECT 1 AS a INTERSECT BY NAME SELECT 1 AS a` and `SELECT 1 AS a EXCEPT ALL BY NAME SELECT 1 AS a` are executed
- **THEN** both fail with category `syntax` and a message containing `BY NAME`

### Requirement: Set operations in subqueries
A set operation SHALL be accepted wherever a query is: as a derived table,
a CTE body, a scalar, `IN`, `EXISTS` or quantified subquery, and as a
`LATERAL` input. Its operands MAY reference outer columns (correlated
subqueries and `LATERAL` inputs); the set operation SHALL then be computed
separately for each row of the outer query, with the semantics of
"Correlated subqueries".

#### Scenario: Derived tables, CTEs and uncorrelated subqueries
- **WHEN** `WITH u AS (SELECT 1 AS a UNION ALL SELECT 2) SELECT sum(a) FROM u`, `SELECT x FROM (VALUES (1), (2), (3)) AS t(x) WHERE x IN (SELECT 1 UNION SELECT 3) ORDER BY x` and `SELECT (SELECT 1 INTERSECT SELECT 1) AS s` are executed
- **THEN** the first returns `(3)`, the second `(1)`, `(3)` in that order, and the third `(1)`

#### Scenario: Correlated operands
- **WHEN** `SELECT x, (SELECT count(*) FROM (SELECT y FROM (VALUES (1), (2), (2)) AS s(y) WHERE y >= t.x UNION SELECT t.x * 10) AS z) AS c FROM (VALUES (1), (2), (3)) AS t(x) ORDER BY x` is executed
- **THEN** the rows are `(1, 3)`, `(2, 2)`, `(3, 1)` in that order

#### Scenario: Correlated INTERSECT ALL and EXCEPT
- **WHEN** `SELECT x, (SELECT count(*) FROM (SELECT y FROM (VALUES (1), (1), (2)) AS s(y) INTERSECT ALL SELECT t.x) AS z) AS c FROM (VALUES (1), (2), (3)) AS t(x) ORDER BY x` and `SELECT x FROM (VALUES (1), (2), (3)) AS t(x) WHERE EXISTS (SELECT t.x EXCEPT SELECT 2) ORDER BY x` are executed
- **THEN** the first returns `(1, 1)`, `(2, 1)`, `(3, 0)` in that order, and the second `(1)`, `(3)` in that order

#### Scenario: LATERAL input with a set operation
- **WHEN** `SELECT t.x, l.v FROM (VALUES (1), (2)) AS t(x), LATERAL (SELECT t.x AS v UNION ALL SELECT t.x * 100) AS l ORDER BY 1, 2` is executed
- **THEN** the rows are `(1, 1)`, `(1, 100)`, `(2, 2)`, `(2, 200)` in that order

### Requirement: Grouping sets
`GROUP BY GROUPING SETS (set, ...)` SHALL group the rows once per grouping
set and SHALL return the groups of every set together. A set is a key
(`a`), a parenthesized list of keys (`(a, b)`), the empty set `()`, or a
nested `ROLLUP`, `CUBE` or `GROUPING SETS`, whose sets are inserted in its
place. In a row of a set, every key of the `GROUP BY` that is not in that
set SHALL be NULL, of the key's type; an expression over such a key sees
the NULL. Sets that occur more than once SHALL return their groups once per
occurrence, as in PostgreSQL 18 and DuckDB 2.0.1 (tested). Without `ORDER
BY` the rows come in an unspecified order.

A `GROUP BY` with several comma-separated elements (keys, `()`, `(a, b)`,
`ROLLUP`, `CUBE`, `GROUPING SETS`) SHALL group by the cross product of
their sets: each combination of one set from every element, joined into one
set. `GROUP BY a, b` is the one set `(a, b)`; `GROUP BY a, ROLLUP (b)` is
the sets `(a, b)` and `(a)`. A parenthesized list `(a, b)` as a whole
element means its keys; `GROUP BY ()` groups all rows into one group, as an
aggregate without `GROUP BY` does. A list may contain parenthesized lists,
whose keys it takes in their place (`((a, b))` is `(a, b)`, `(a, (b, c))`
is `(a, b, c)`), as in PostgreSQL 18 and DuckDB 2.0.1 (tested); `()` inside
a list fails with category `syntax`, as in PostgreSQL 18.

Each key SHALL belong to a select-list item where it can: a `GROUP BY`
item given as a position or a select-list alias is the key of that
select-list item; an item given as an expression equal to the expression
of a select-list item is the key of the first such item (as in PostgreSQL
18, tested); any other expression is a key of its own. `GROUP BY` items
that resolve to the same select-list item, or to equal expressions
belonging to no select-list item, SHALL be one key. So the same expression
can be several keys: in `SELECT g AS a1, g AS a2 ... GROUP BY a1, ROLLUP
(a2)` the keys are `a1` and `a2`, and in the set `(a1)` the item `a2` is
NULL, as in PostgreSQL 18 and DuckDB 2.0.1 (tested). Under a `GROUP BY`
without grouping sets this makes no difference.

A select-list item that is a key SHALL be NULL in a row whose set leaves
its key out. Every other expression (another select-list item, `HAVING`,
`ORDER BY`, the arguments and keys of window functions) that contains a
part equal to one or more keys SHALL see that part's value when at least
one of those keys is in the row's set, and NULL only when all of them are
outside it. PostgreSQL 18 instead takes the key of the first select-list
item equal to the part, and DuckDB 2.0.1 the key bound last (both
tested); in `SELECT g AS a1, g AS a2, g * 10 AS h ... GROUP BY ROLLUP
(a2, a1)` both return `h` as NULL in the set `(a2)`, where scratchdb
returns `g * 10`. scratchdb's rule does not depend on the order of the
items, and it agrees with `grouping()` in all three databases.

A `GROUP BY` that expands to more than 4096 grouping sets SHALL fail with
category `binding` and a message containing `4096` (PostgreSQL 18's limit,
tested; DuckDB 2.0.1 allows 65535, tested).

The words `GROUPING SETS`, `ROLLUP` and `CUBE` SHALL start these forms only
at the start of a `GROUP BY` element and before `(`; elsewhere `grouping`,
`sets`, `rollup` and `cube` stay names.

#### Scenario: Grouping sets with the empty set
- **WHEN** `SELECT r, y, sum(n) AS s FROM (VALUES ('eu', 2024, 10), ('eu', 2025, 20), ('us', 2024, 5)) AS t(r, y, n) GROUP BY GROUPING SETS ((r, y), (r), ()) ORDER BY r, y` is executed
- **THEN** the rows are `('eu', 2024, 10)`, `('eu', 2025, 20)`, `('eu', NULL, 30)`, `('us', 2024, 5)`, `('us', NULL, 5)`, `(NULL, NULL, 35)` in that order

#### Scenario: A key and a grouping element combine by cross product
- **WHEN** `SELECT r, y, count(*) AS c FROM (VALUES ('eu', 2024), ('eu', 2025), ('us', 2024)) AS t(r, y) GROUP BY r, ROLLUP (y) ORDER BY r, y` is executed
- **THEN** the rows are `('eu', 2024, 1)`, `('eu', 2025, 1)`, `('eu', NULL, 2)`, `('us', 2024, 1)`, `('us', NULL, 1)` in that order

#### Scenario: Duplicate sets repeat their groups
- **WHEN** `SELECT r, count(*) AS c FROM (VALUES ('eu'), ('us')) AS t(r) GROUP BY GROUPING SETS ((r), (r)) ORDER BY r` is executed
- **THEN** the rows are `('eu', 1)`, `('eu', 1)`, `('us', 1)`, `('us', 1)` in that order

#### Scenario: Nested sets and expressions over missing keys
- **WHEN** `SELECT r, y, count(*) AS c FROM (VALUES ('eu', 2024), ('eu', 2025), ('us', 2024)) AS t(r, y) GROUP BY GROUPING SETS (r, ROLLUP (y)) ORDER BY r, y, c` and `SELECT r || '!' AS e, count(*) AS c FROM (VALUES ('eu'), ('us')) AS t(r) GROUP BY GROUPING SETS ((r), ()) ORDER BY e` are executed
- **THEN** the first returns `('eu', NULL, 2)`, `('us', NULL, 1)`, `(NULL, 2024, 2)`, `(NULL, 2025, 1)`, `(NULL, NULL, 3)` in that order; the second `('eu!', 1)`, `('us!', 1)`, `(NULL, 2)` in that order

#### Scenario: Nested lists
- **WHEN** `SELECT r, y, count(*) AS c FROM (VALUES ('eu', 2024), ('us', 2024)) AS t(r, y) GROUP BY GROUPING SETS (((r, y)), (r, (y)), ((r))) ORDER BY r, y` and `SELECT count(*) FROM (VALUES (1)) AS t(r) GROUP BY (r, ())` are executed
- **THEN** the first returns `('eu', 2024, 1)`, `('eu', 2024, 1)`, `('eu', NULL, 1)`, `('us', 2024, 1)`, `('us', 2024, 1)`, `('us', NULL, 1)` in that order; the second fails with category `syntax`

#### Scenario: Columns outside every set
- **WHEN** `SELECT r, n FROM (VALUES ('eu', 1)) AS t(r, n) GROUP BY ROLLUP (r)` is executed
- **THEN** it fails with category `binding` and a message containing `n` and `GROUP BY`

#### Scenario: Too many grouping sets
- **WHEN** `SELECT count(*) FROM (VALUES (1)) AS t(n) GROUP BY CUBE (n, n, n, n, n, n, n, n, n, n, n, n, n)`, `SELECT count(*) FROM (VALUES (1)) AS t(n) GROUP BY CUBE (n, n, n, n, n, n), CUBE (n, n, n, n, n, n), ROLLUP (n)` and `SELECT count(*) AS c FROM (SELECT count(*) FROM (VALUES (1)) AS t(n) GROUP BY CUBE (n, n, n, n, n, n, n, n, n, n, n, n)) AS g` are executed
- **THEN** the first two fail with category `binding` and a message containing `4096`, and the third returns `(4096)`

#### Scenario: The words stay names
- **WHEN** `SELECT rollup, cube, count(*) AS c FROM (VALUES (1, 2), (1, 2)) AS t(rollup, cube) GROUP BY rollup, cube` is executed
- **THEN** the only row is `(1, 2, 2)`

#### Scenario: Equal keys through different aliases and positions
- **WHEN** `SELECT g AS alias1, g AS alias2 FROM (VALUES (1), (2), (3)) AS t(g) GROUP BY alias1, ROLLUP (alias2) ORDER BY alias1, alias2`, `SELECT g AS a1, g AS a2, count(*) AS n FROM (VALUES (1), (1), (2)) AS t(g) GROUP BY 1, ROLLUP (2) ORDER BY 1, 2` and `SELECT g AS a1, g AS a2, count(*) AS n FROM (VALUES (1), (1), (2)) AS t(g) GROUP BY CUBE (a1, a2) ORDER BY 1, 2` are executed
- **THEN** the first returns `(1, 1)`, `(1, NULL)`, `(2, 2)`, `(2, NULL)`, `(3, 3)`, `(3, NULL)` in that order; the second `(1, 1, 2)`, `(1, NULL, 2)`, `(2, 2, 1)`, `(2, NULL, 1)` in that order; the third `(1, 1, 2)`, `(1, NULL, 2)`, `(2, 2, 1)`, `(2, NULL, 1)`, `(NULL, 1, 2)`, `(NULL, 2, 1)`, `(NULL, NULL, 3)` in that order

#### Scenario: An expression key belongs to the first equal select-list item
- **WHEN** `SELECT g AS a1, g AS a2, count(*) AS n FROM (VALUES (1), (1), (2)) AS t(g) GROUP BY g, ROLLUP (a2) ORDER BY 1, 2` and `SELECT g AS a1, g AS a2, count(*) AS n FROM (VALUES (1), (1), (2)) AS t(g) GROUP BY a1, ROLLUP (g) ORDER BY 1, 2, 3` are executed
- **THEN** the first returns `(1, 1, 2)`, `(1, NULL, 2)`, `(2, 2, 1)`, `(2, NULL, 1)` in that order; the second (where `g` is the key of `a1`, so `a2` is no key) `(1, 1, 2)`, `(1, 1, 2)`, `(2, 2, 1)`, `(2, 2, 1)` in that order

#### Scenario: Other expressions see a value while an equal key is in the set
- **WHEN** `SELECT g AS a1, g AS a2, g * 10 AS h, g AS a3 FROM (VALUES (1), (1), (2)) AS t(g) GROUP BY ROLLUP (a2, a1) ORDER BY 2, 1` and `SELECT g AS a1, g AS a2, count(*) AS n FROM (VALUES (1), (1), (2)) AS t(g) GROUP BY ROLLUP (a1, a2) HAVING g IS NULL` are executed
- **THEN** the first returns `(1, 1, 10, 1)`, `(NULL, 1, 10, 1)`, `(2, 2, 20, 2)`, `(NULL, 2, 20, 2)`, `(NULL, NULL, NULL, NULL)` in that order; the second the single row `(NULL, NULL, 3)`

#### Scenario: Equal keys from different aliases under a plain GROUP BY
- **WHEN** `SELECT g AS a1, g AS a2, count(*) AS n FROM (VALUES (1), (1), (NULL)) AS t(g) GROUP BY a1, a2 ORDER BY 1` is executed
- **THEN** the rows are `(1, 1, 2)`, `(NULL, NULL, 1)` in that order

### Requirement: ROLLUP and CUBE
`ROLLUP (e1, e2, ..., en)` SHALL be the grouping sets `(e1, ..., en)`,
`(e1, ..., en-1)`, ..., `(e1)`, `()`: subtotals from the right and a grand
total. `CUBE (e1, ..., en)` SHALL be every subset of its items (2^n sets).
An item of either is a key or a parenthesized list of keys that is kept
together (`ROLLUP ((r, y))` is the sets `(r, y)` and `()`).

#### Scenario: ROLLUP gives subtotals and a grand total
- **WHEN** `SELECT r, y, sum(n) AS s FROM (VALUES ('eu', 2024, 10), ('eu', 2025, 20), ('us', 2024, 5)) AS t(r, y, n) GROUP BY ROLLUP (r, y) ORDER BY r NULLS FIRST, y NULLS FIRST` is executed
- **THEN** the rows are `(NULL, NULL, 35)`, `('eu', NULL, 30)`, `('eu', 2024, 10)`, `('eu', 2025, 20)`, `('us', NULL, 5)`, `('us', 2024, 5)` in that order

#### Scenario: CUBE gives every combination
- **WHEN** `SELECT r, y, sum(n) AS s FROM (VALUES ('eu', 2024, 10), ('eu', 2025, 20), ('us', 2024, 5)) AS t(r, y, n) GROUP BY CUBE (r, y) ORDER BY r, y` is executed
- **THEN** the rows are `('eu', 2024, 10)`, `('eu', 2025, 20)`, `('eu', NULL, 30)`, `('us', 2024, 5)`, `('us', NULL, 5)`, `(NULL, 2024, 15)`, `(NULL, 2025, 20)`, `(NULL, NULL, 35)` in that order

#### Scenario: Composite items and expressions
- **WHEN** `SELECT r, y, count(*) AS c FROM (VALUES ('eu', 2024), ('eu', 2025), ('us', 2024)) AS t(r, y) GROUP BY ROLLUP ((r, y)) ORDER BY r, y` and `SELECT x % 2 AS p, count(*) AS c FROM (VALUES (1), (2), (3)) AS t(x) GROUP BY ROLLUP (x % 2) ORDER BY p` are executed
- **THEN** the first returns `('eu', 2024, 1)`, `('eu', 2025, 1)`, `('us', 2024, 1)`, `(NULL, NULL, 3)` in that order; the second `(0, 1)`, `(1, 2)`, `(NULL, 3)` in that order

### Requirement: grouping()
`grouping(key, ...)` SHALL return an `INTEGER`: for each argument, from the
most significant bit of the result to the least, 1 when that key is not in
the grouping set of the row and 0 when it is. So it tells a subtotal's NULL
from a NULL in the data. Each argument SHALL be an expression identical to a
`GROUP BY` key (as in "Grouped queries"); any other argument SHALL fail with
category `binding` and a message containing `grouping` and `GROUP BY`. It
takes 1 to 31 arguments; more fail with category `binding` and a message
containing `31`. The type and the limit follow PostgreSQL 18 (tested);
DuckDB 2.0.1 returns `BIGINT` (tested). When an argument is equal to
several keys (the same expression as the keys of different select-list
items, see "Grouping sets"), its bit SHALL be 1 only when all of those
keys are outside the row's set, as in PostgreSQL 18 (tested). An argument
is an expression over the input columns; a select-list alias is no
argument, as in PostgreSQL 18 (DuckDB 2.0.1 accepts one; both tested).

`grouping()` SHALL be allowed where aggregate calls are allowed (the select
list, `HAVING`, `ORDER BY`, and the arguments and keys of window functions
of a grouped query) and SHALL fail with category `binding` where they are
not: in `WHERE` (message containing `WHERE`), inside an aggregate's
arguments or `FILTER` (message containing `nested` or `FILTER`), with
`OVER` (message containing `grouping`), and in a query without `GROUP BY`
(message containing `grouping` and `GROUP BY`). Under a `GROUP BY` without
grouping sets it SHALL return 0.

#### Scenario: Subtotals tell their NULL apart
- **WHEN** `SELECT r, grouping(r) AS g, sum(n) AS s FROM (VALUES ('eu', 10), (NULL, 1)) AS t(r, n) GROUP BY ROLLUP (r) ORDER BY g, r` is executed
- **THEN** the rows are `('eu', 0, 10)`, `(NULL, 0, 1)`, `(NULL, 1, 11)` in that order

#### Scenario: Several arguments form a bit mask
- **WHEN** `SELECT r, y, grouping(r, y) AS g, typeof(grouping(r, y)) AS t FROM (VALUES ('eu', 2024)) AS t(r, y) GROUP BY CUBE (r, y) ORDER BY g` is executed
- **THEN** the rows are `('eu', 2024, 0, 'INTEGER')`, `('eu', NULL, 1, 'INTEGER')`, `(NULL, 2024, 2, 'INTEGER')`, `(NULL, NULL, 3, 'INTEGER')` in that order

#### Scenario: grouping() in HAVING, ORDER BY and window functions
- **WHEN** `SELECT r, sum(n) AS s FROM (VALUES ('eu', 10), ('us', 5)) AS t(r, n) GROUP BY ROLLUP (r) HAVING grouping(r) = 1` and `SELECT r, sum(n) AS s, rank() OVER (ORDER BY grouping(r), sum(n) DESC) AS k FROM (VALUES ('eu', 10), ('us', 5), ('eu', 1)) AS t(r, n) GROUP BY ROLLUP (r) ORDER BY k` are executed
- **THEN** the first returns the single row `(NULL, 15)`; the second `('eu', 11, 1)`, `('us', 5, 2)`, `(NULL, 16, 3)` in that order

#### Scenario: grouping() of an expression that is several keys
- **WHEN** `SELECT g AS a1, g AS a2, grouping(g) AS gg FROM (VALUES (1), (2)) AS t(g) GROUP BY ROLLUP (a2, a1) ORDER BY 2, 1` and `SELECT g AS a1, g AS a2, grouping(g, g) AS gg FROM (VALUES (1)) AS t(g) GROUP BY ROLLUP (a1, a2) ORDER BY 3, 2` are executed
- **THEN** the first returns `(1, 1, 0)`, `(NULL, 1, 0)`, `(2, 2, 0)`, `(NULL, 2, 0)`, `(NULL, NULL, 1)` in that order; the second `(1, 1, 0)`, `(1, NULL, 0)`, `(NULL, NULL, 3)` in that order

#### Scenario: grouping() under a plain GROUP BY
- **WHEN** `SELECT x, grouping(x) AS g FROM (VALUES (1), (NULL)) AS t(x) GROUP BY x ORDER BY x` is executed
- **THEN** the rows are `(1, 0)`, `(NULL, 0)` in that order

#### Scenario: Misplaced grouping()
- **WHEN** `SELECT grouping(n) FROM (VALUES ('eu', 1)) AS t(r, n) GROUP BY r`, `SELECT grouping(r) FROM (VALUES ('eu')) AS t(r)`, `SELECT r FROM (VALUES ('eu')) AS t(r) WHERE grouping(r) = 0 GROUP BY r`, `SELECT sum(grouping(r)) FROM (VALUES ('eu')) AS t(r) GROUP BY r`, `SELECT grouping(r) OVER () FROM (VALUES ('eu')) AS t(r) GROUP BY r` and `SELECT grouping(x, x, x, x, x, x, x, x, x, x, x, x, x, x, x, x, x, x, x, x, x, x, x, x, x, x, x, x, x, x, x, x) FROM (VALUES (1)) AS t(x) GROUP BY x` are executed
- **THEN** each fails with category `binding`; the messages contain `grouping` and `GROUP BY`; `grouping` and `GROUP BY`; `WHERE`; `nested`; `grouping`; and `31` respectively

### Requirement: Aggregate FILTER
An aggregate call SHALL accept `FILTER (WHERE condition)` after its
closing parenthesis (and before `OVER`). The aggregate SHALL then see only
the rows for which the condition is `true`; NULL and `false` exclude a
row. All other rules of the aggregate (NULL arguments, `DISTINCT`, the
result over no rows) SHALL apply to the remaining rows. `count(*)` counts
them. Over a group in which no row passes, an aggregate SHALL return what it
returns over no rows (`count` 0, the others NULL). This holds for built-in
aggregates, for aggregates from extensions (their `update` sees only the
remaining rows), and for aggregate window functions, whose frames keep their
rows but whose aggregate sees only the rows of the frame that pass.

The condition SHALL be `BOOLEAN` (a NULL literal is one); any other type
fails with category `type` and a message containing `FILTER` and
`BOOLEAN`, as in PostgreSQL 18 (DuckDB 2.0.1 accepts `FILTER (WHERE 1)`;
both tested). It is evaluated per input row over the input columns, like
the aggregate's arguments, so an aggregate, `grouping()` or window function
inside it SHALL fail with category `binding` and a message containing
`FILTER`. `FILTER` on a function that is not an aggregate (a scalar function,
or a window function such as `row_number`) SHALL fail with category
`binding` and a message containing `FILTER` and the function's name.
Calls that differ only in their `FILTER` are different calls. `filter` stays
a name: it starts the clause only before `(`. A result column is named after
the call as written, `FILTER` clause included.

#### Scenario: Conditional aggregates over one group
- **WHEN** `SELECT count(*) FILTER (WHERE n > 5) AS big, sum(n) FILTER (WHERE r = 'eu') AS eu, count(*) FILTER (WHERE NULL) AS none, avg(n) FILTER (WHERE false) AS a FROM (VALUES ('eu', 10), ('eu', 20), ('us', 5), (NULL, 1)) AS t(r, n)` is executed
- **THEN** the only row is `(2, 30, 0, NULL)`

#### Scenario: FILTER per group and with DISTINCT
- **WHEN** `SELECT r, count(*) FILTER (WHERE n > 5) AS big, count(DISTINCT n) FILTER (WHERE n < 20) AS d FROM (VALUES ('eu', 10), ('eu', 20), ('eu', 10), ('us', 5)) AS t(r, n) GROUP BY r ORDER BY r` is executed
- **THEN** the rows are `('eu', 3, 1)`, `('us', 0, 1)` in that order

#### Scenario: FILTER in window functions
- **WHEN** `SELECT n, sum(n) FILTER (WHERE n % 2 = 0) OVER (ORDER BY n) AS s FROM (VALUES (1), (2), (3), (4)) AS t(n) ORDER BY n` and `SELECT n, count(*) FILTER (WHERE n > 1) OVER (ORDER BY n ROWS BETWEEN 1 PRECEDING AND 1 FOLLOWING) AS c FROM (VALUES (1), (2), (3), (4)) AS t(n) ORDER BY n` are executed
- **THEN** the first returns `(1, NULL)`, `(2, 2)`, `(3, 2)`, `(4, 6)` in that order; the second `(1, 1)`, `(2, 2)`, `(3, 3)`, `(4, 2)` in that order

#### Scenario: FILTER on aggregates from extensions
- **WHEN** the test extension is loaded and `SELECT longest(s) FILTER (WHERE k = 1) AS l, null_count(s) FILTER (WHERE k = 1) AS n FROM (VALUES (1, 'ab'), (1, NULL), (2, 'zzz')) AS t(k, s)` is executed
- **THEN** the only row is `('ab', 1)`

#### Scenario: Column names and the word filter
- **WHEN** `SELECT count(*) FILTER (WHERE x > 1), count(*) filter FROM (VALUES (1), (2)) AS t(x)` is executed
- **THEN** the result columns are named `count(*) FILTER (WHERE x > 1)` and `filter`, and the only row is `(1, 2)`

#### Scenario: Invalid FILTER
- **WHEN** `SELECT count(*) FILTER (WHERE 1) FROM (VALUES (1)) AS t(x)`, `SELECT abs(x) FILTER (WHERE x > 1) FROM (VALUES (1)) AS t(x)`, `SELECT row_number() FILTER (WHERE x > 1) OVER () FROM (VALUES (1)) AS t(x)`, `SELECT sum(x) FILTER (WHERE count(*) > 1) FROM (VALUES (1)) AS t(x)` and `SELECT sum(x) FILTER (WHERE row_number() OVER () > 1) FROM (VALUES (1)) AS t(x)` are executed
- **THEN** the first fails with category `type` and a message containing `FILTER` and `BOOLEAN`; the others with category `binding` and messages containing `FILTER` and `abs`, `FILTER` and `row_number`, `FILTER`, and `FILTER` respectively

### Requirement: GROUP BY ALL
`GROUP BY ALL` SHALL group by every select-list item that references a
column of the query's `FROM` (after `*` is expanded) and contains no
aggregate call, window function or `grouping()`, in select-list order. This
is DuckDB's rule (tested); PostgreSQL 18 has no `GROUP BY ALL` (tested). Items
that reference no such column (constants, outer references) are not keys.
Without any key, the query SHALL behave as if it had no `GROUP BY`: grouped
into one group if it has an aggregate or `HAVING`, not grouped otherwise
(DuckDB 2.0.1 and ClickHouse, tested). `HAVING`, `ORDER BY` and window
functions see only these keys, so a column that only they use fails as in
"Grouped queries"; ClickHouse does the same, while DuckDB 2.0.1 adds such a
column to the keys (both tested). `GROUP BY ALL` SHALL stand alone: another
element after it (`GROUP BY ALL, a`, `GROUP BY ALL ROLLUP (a)`) fails with
category `syntax`.

#### Scenario: Keys from the select list
- **WHEN** `SELECT r, y, sum(n) AS s FROM (VALUES ('eu', 2024, 10), ('eu', 2025, 20), ('eu', 2024, 1)) AS t(r, y, n) GROUP BY ALL ORDER BY r, y`, `SELECT upper(r) AS u, count(*) AS c FROM (VALUES ('eu'), ('us'), ('eu')) AS t(r) GROUP BY ALL ORDER BY u` and `SELECT *, count(*) AS c FROM (VALUES (1, 'a'), (1, 'a'), (2, 'b')) AS t(x, y) GROUP BY ALL ORDER BY x` are executed
- **THEN** the first returns `('eu', 2024, 11)`, `('eu', 2025, 20)` in that order; the second `('EU', 2)`, `('US', 1)` in that order; the third `(1, 'a', 2)`, `(2, 'b', 1)` in that order

#### Scenario: No keys
- **WHEN** `SELECT 1 AS one, count(*) AS c FROM (VALUES (1), (2)) AS t(x) GROUP BY ALL` and `SELECT 1 AS one FROM (VALUES (1), (2)) AS t(x) GROUP BY ALL` are executed
- **THEN** the first returns the single row `(1, 2)`; the second `(1)`, `(1)`

#### Scenario: Columns only HAVING uses
- **WHEN** `SELECT r, sum(n) AS s FROM (VALUES ('eu', 2024, 10)) AS t(r, y, n) GROUP BY ALL HAVING y > 2000` and `SELECT r, sum(n) + y FROM (VALUES ('eu', 2024, 10)) AS t(r, y, n) GROUP BY ALL` are executed
- **THEN** each fails with category `binding` and a message containing `y` and `GROUP BY`

#### Scenario: GROUP BY ALL stands alone
- **WHEN** `SELECT r FROM (VALUES ('eu')) AS t(r) GROUP BY ALL, r` and `SELECT r FROM (VALUES ('eu')) AS t(r) GROUP BY ALL r` are executed
- **THEN** each fails with category `syntax`

### Requirement: ORDER BY ALL
`ORDER BY ALL [ASC | DESC] [NULLS FIRST | NULLS LAST]` SHALL sort by every
output column from left to right, each with the given direction and NULL
placement (by default as in "ORDER BY"), as DuckDB 2.0.1 does (tested;
PostgreSQL 18 has no `ORDER BY ALL`, tested). It SHALL work wherever `ORDER
BY` does: after `SELECT` (`DISTINCT` and grouped ones included), `VALUES`, a
set operation and a parenthesized query. It SHALL stand alone: another key
after it fails with category `syntax`.

#### Scenario: All columns from left to right
- **WHEN** `SELECT x, y FROM (VALUES (2, 'a'), (1, 'b'), (1, 'a'), (NULL, 'c')) AS t(x, y) ORDER BY ALL`, the same query with `ORDER BY ALL DESC`, and with `ORDER BY ALL NULLS FIRST` are executed
- **THEN** the first returns `(1, 'a')`, `(1, 'b')`, `(2, 'a')`, `(NULL, 'c')` in that order; the second `(2, 'a')`, `(1, 'b')`, `(1, 'a')`, `(NULL, 'c')` in that order; the third `(NULL, 'c')`, `(1, 'a')`, `(1, 'b')`, `(2, 'a')` in that order

#### Scenario: VALUES, set operations and grouped queries
- **WHEN** `VALUES (2, 'b'), (1, 'z'), (2, 'a') ORDER BY ALL`, `SELECT 2 AS a UNION SELECT 1 UNION SELECT 3 ORDER BY ALL DESC LIMIT 2` and `SELECT x % 2 AS p, sum(x) AS s FROM (VALUES (1), (2), (3)) AS t(x) GROUP BY ALL ORDER BY ALL` are executed
- **THEN** the first returns `(1, 'z')`, `(2, 'a')`, `(2, 'b')` in that order; the second `(3)`, `(2)` in that order; the third `(0, 2)`, `(1, 4)` in that order

#### Scenario: ORDER BY ALL stands alone
- **WHEN** `SELECT x FROM (VALUES (1)) AS t(x) ORDER BY ALL, x` is executed
- **THEN** it fails with category `syntax`

### Requirement: Grouping extensions in subqueries
The grouping extensions SHALL work in subqueries: grouping sets,
`grouping()`, `FILTER`, `GROUP BY ALL` and `ORDER BY ALL` in derived tables, CTEs, and scalar, `IN`, `EXISTS` and
quantified subqueries, correlated ones and `LATERAL` inputs included, with
the results the same query gives on its own for each outer row. An empty
grouping set in a correlated subquery SHALL return its row also for an
outer row that no inner row matches. An aggregate whose arguments and
`FILTER` condition reference only columns of queries around the subquery
is an outer aggregate (see "Outer aggregates"); the `FILTER` condition
counts like its arguments, as in PostgreSQL 18 (tested).

#### Scenario: ROLLUP in a LATERAL input
- **WHEN** `SELECT o.x, l.k, l.c FROM (VALUES (1), (2)) AS o(x), LATERAL (SELECT k, count(*) AS c FROM (VALUES (1, 'a'), (1, 'b')) AS i(x, k) WHERE i.x = o.x GROUP BY ROLLUP (k)) AS l ORDER BY o.x, l.k` is executed
- **THEN** the rows are `(1, 'a', 1)`, `(1, 'b', 1)`, `(1, NULL, 2)`, `(2, NULL, 0)` in that order

#### Scenario: FILTER in a correlated subquery and in an outer aggregate
- **WHEN** `SELECT x, (SELECT count(*) FILTER (WHERE k > 1) FROM (VALUES (1, 1), (1, 2), (1, 3)) AS i(x, k) WHERE i.x = o.x) AS c FROM (VALUES (1), (2)) AS o(x) ORDER BY x` and `SELECT (SELECT count(*) FILTER (WHERE o.x > 1)) AS c FROM (VALUES (1), (2), (3)) AS o(x)` are executed
- **THEN** the first returns `(1, 2)`, `(2, 0)` in that order; the second the single row `(2)`

#### Scenario: Grouping sets in a scalar subquery and a CTE
- **WHEN** `SELECT x, (SELECT count(*) FROM (VALUES (1), (1)) AS i(k) WHERE k = o.x GROUP BY GROUPING SETS ((), (k)) ORDER BY 1 LIMIT 1) AS c FROM (VALUES (1), (2)) AS o(x) ORDER BY x` and `WITH s AS (SELECT r, sum(n) AS t FROM (VALUES ('eu', 10), ('us', 5)) AS v(r, n) GROUP BY ROLLUP (r)) SELECT * FROM s WHERE r IS NULL` are executed
- **THEN** the first returns `(1, 2)`, `(2, 0)` in that order; the second the single row `(NULL, 15)`

### Requirement: DISTINCT ON
`SELECT DISTINCT ON (key, ...) items` SHALL return, for each distinct tuple
of the keys, one row: the first row of that tuple in `ORDER BY` order.
Tuples SHALL compare as rows of `SELECT DISTINCT` do (NULL equals NULL, NaN
equals NaN, -0.0 equals 0.0). `ORDER BY` MAY be any list of keys; the
result SHALL come in `ORDER BY` order. This follows DuckDB 2.0.1 (tested).
PostgreSQL 18 requires `ORDER BY` to start with the `DISTINCT ON` keys and
fails otherwise (tested), and every query it accepts gives the same result
here. Without `ORDER BY`, which row of a tuple is returned, and the order
of the rows, are unspecified. `LIMIT` and `OFFSET` SHALL count the rows
that remain after `DISTINCT ON`.

A key SHALL be resolved as an `ORDER BY` key is (see "ORDER BY"): a bare
integer literal is a select-list position, a bare name an output column,
anything else an expression over the input columns, with select-list
aliases as a fallback. A key need not be in the select list. A position
outside the select list SHALL fail with category `binding` and a message
containing `DISTINCT ON` and the position. An empty key list (`DISTINCT ON
()`) SHALL fail with category `syntax`. A key of a list type SHALL compare
as lists do (see the `sql-types` spec, "List comparison and ordering").
Unlike `SELECT
DISTINCT`, `ORDER BY` keys need not appear in the select list.
`DISTINCT ON` SHALL apply after aggregation, window functions and
`QUALIFY`.

In the scenarios, `T` stands for `(VALUES (1, 3, 'a'), (1, 1, 'b'), (2, 5,
'c'), (2, NULL, 'd'), (NULL, 7, 'e'), (NULL, 2, 'f')) AS t(g, x, y)`.

#### Scenario: The first row per key in ORDER BY order
- **WHEN** `SELECT DISTINCT ON (g) g, x, y FROM T ORDER BY g, x` and `SELECT DISTINCT ON (g) g, x, y FROM T ORDER BY g, x DESC` are executed
- **THEN** the first returns `(1, 1, 'b')`, `(2, 5, 'c')`, `(NULL, 2, 'f')` in that order, and the second `(1, 3, 'a')`, `(2, 5, 'c')`, `(NULL, 7, 'e')` in that order

#### Scenario: ORDER BY need not start with the keys
- **WHEN** `SELECT DISTINCT ON (g) g, x FROM T ORDER BY x` is executed
- **THEN** the rows are `(1, 1)`, `(NULL, 2)`, `(2, 5)` in that order

#### Scenario: Positions, aliases, expressions and keys outside the select list
- **WHEN** `SELECT DISTINCT ON (1) g, x FROM T ORDER BY 1, 2`, `SELECT DISTINCT ON (a) g AS a, x FROM T ORDER BY a, x`, `SELECT DISTINCT ON (g % 2) g, x FROM T ORDER BY g % 2, x` and `SELECT DISTINCT ON (g) x FROM T ORDER BY g, x` are executed
- **THEN** the first returns `(1, 1)`, `(2, 5)`, `(NULL, 2)`; the second `(1, 1)`, `(2, 5)`, `(NULL, 2)` with columns `a`, `x`; the third `(2, 5)`, `(1, 1)`, `(NULL, 2)`; the fourth `(1)`, `(5)`, `(2)`; each in that order

#### Scenario: Without ORDER BY one row per key
- **WHEN** `SELECT DISTINCT ON (g) g FROM T` and `SELECT count(*) FROM (SELECT DISTINCT ON (g) g, x FROM T) AS s` are executed
- **THEN** the first returns the rows `(1)`, `(2)`, `(NULL)` in some order, and the second `(3)`

#### Scenario: LIMIT and OFFSET count the remaining rows
- **WHEN** `SELECT DISTINCT ON (g) g, x FROM T ORDER BY g, x LIMIT 1 OFFSET 1` is executed
- **THEN** the only row is `(2, 5)`

#### Scenario: After aggregation and window functions
- **WHEN** `SELECT DISTINCT ON (g) g, x, count(*) AS n FROM T GROUP BY g, x ORDER BY g, x DESC` and `SELECT DISTINCT ON (g) g, sum(x) OVER (PARTITION BY g) AS s FROM T ORDER BY g` are executed
- **THEN** the first returns `(1, 3, 1)`, `(2, 5, 1)`, `(NULL, 7, 1)`, and the second `(1, 4)`, `(2, 5)`, `(NULL, 9)`, each in that order

#### Scenario: Invalid DISTINCT ON
- **WHEN** `SELECT DISTINCT ON (3) g, x FROM T` and `SELECT DISTINCT ON () g FROM T` are executed
- **THEN** the first fails with category `binding` and a message containing `DISTINCT ON` and `3`, and the second fails with category `syntax`

### Requirement: QUALIFY
`QUALIFY condition` SHALL keep only the rows of a `SELECT` for which the
condition is `true`, after window functions are computed (as `HAVING`
does after aggregates); rows where it is `false` or NULL are dropped. The
clause SHALL come after `WINDOW` and before `ORDER BY`:

```
SELECT ... FROM ... WHERE ... GROUP BY ... HAVING ... WINDOW ... QUALIFY condition ORDER BY ...
```

The condition SHALL see the input columns, the select list's aliases (as
`ORDER BY` does), window function calls (also over named windows), and in
a grouped query the keys and aggregates (aggregates in `QUALIFY` count
toward grouping the level, as in `HAVING`). `SELECT DISTINCT`, `DISTINCT
ON`, `ORDER BY`, `LIMIT` and `OFFSET` SHALL apply to the rows `QUALIFY`
keeps.

A level with `QUALIFY` and no window function call (in the select list,
`QUALIFY` or `ORDER BY`) SHALL fail with category `binding` and a message
containing `QUALIFY` and `window`. DuckDB 2.0.1 does the same (tested), as
do Snowflake and Databricks (from documentation); BigQuery requires none
(from documentation). A condition that is not `BOOLEAN` SHALL fail with
category `type` and a message containing `QUALIFY` and `BOOLEAN`, as
`WHERE` does; DuckDB 2.0.1 accepts an integer (tested). PostgreSQL 18 and
SQLite have no `QUALIFY` (tested: syntax error). `QUALIFY` SHALL be a
reserved word: `SELECT 1 AS qualify` fails with category `syntax`.

In the scenarios, `T` stands for `(VALUES (1, 3, 'a'), (1, 1, 'b'), (2, 5,
'c'), (2, NULL, 'd'), (NULL, 7, 'e'), (NULL, 2, 'f')) AS t(g, x, y)`.

#### Scenario: The first row per partition
- **WHEN** `SELECT g, x FROM T QUALIFY row_number() OVER (PARTITION BY g ORDER BY x) = 1 ORDER BY g` is executed
- **THEN** the rows are `(1, 1)`, `(2, 5)`, `(NULL, 2)` in that order

#### Scenario: Through a select-list alias and a named window
- **WHEN** `SELECT g, x, row_number() OVER (PARTITION BY g ORDER BY x DESC) AS rn FROM T QUALIFY rn = 1 ORDER BY g` and `SELECT g, x FROM T WINDOW w AS (PARTITION BY g ORDER BY x) QUALIFY row_number() OVER w = 1 ORDER BY g` are executed
- **THEN** the first returns `(1, 3, 1)`, `(2, 5, 1)`, `(NULL, 7, 1)`, and the second `(1, 1)`, `(2, 5)`, `(NULL, 2)`, each in that order

#### Scenario: Window functions only in QUALIFY, with other conditions
- **WHEN** `SELECT g FROM T QUALIFY sum(x) OVER (PARTITION BY g) > 3 AND x = 1` is executed
- **THEN** the only row is `(1)`

#### Scenario: A NULL condition drops the row
- **WHEN** `SELECT y FROM T QUALIFY lag(x) OVER (ORDER BY y) > 2 ORDER BY y` is executed
- **THEN** the rows are `('b')`, `('d')`, `('f')` in that order

#### Scenario: QUALIFY in a grouped query
- **WHEN** `SELECT g, sum(x) AS s FROM T GROUP BY g QUALIFY rank() OVER (ORDER BY sum(x) DESC) = 1` is executed
- **THEN** the only row is `(NULL, 9)`

#### Scenario: DISTINCT, ORDER BY and LIMIT come after QUALIFY
- **WHEN** `SELECT DISTINCT g FROM T QUALIFY x > 4 AND count(*) OVER () = 6 ORDER BY g`, `SELECT g, x FROM T QUALIFY row_number() OVER (ORDER BY x) <= 2 ORDER BY x DESC LIMIT 1` and `SELECT g FROM T QUALIFY g > 1 ORDER BY row_number() OVER ()` are executed
- **THEN** the first returns `(2)`, `(NULL)` in that order, the second only `(NULL, 2)`, and the third `(2)`, `(2)`

#### Scenario: QUALIFY without FROM
- **WHEN** `SELECT 1 AS a QUALIFY row_number() OVER () = 1` is executed
- **THEN** the only row is `(1)`

#### Scenario: Invalid QUALIFY
- **WHEN** `SELECT g FROM T QUALIFY x > 2`, `SELECT g FROM T QUALIFY row_number() OVER ()`, `SELECT g FROM T QUALIFY row_number() OVER w = 1 WINDOW w AS ()`, `SELECT g FROM T QUALIFY true HAVING true` and `SELECT 1 AS qualify` are executed
- **THEN** the first fails with category `binding` and a message containing `QUALIFY` and `window`, the second with category `type` and a message containing `QUALIFY` and `BOOLEAN`, and the others with category `syntax`

### Requirement: SELECT * EXCLUDE and REPLACE
A `*` or `t.*` in the select list SHALL accept the modifiers

```
* [EXCLUDE (name, ...)] [REPLACE (expr AS name, ...)]
```

in that order; a single item MAY be written without parentheses (`*
EXCLUDE x`). A `name` MAY be qualified (`t.x`) and SHALL match the
columns of the star as column references do (see "Name matching"). An
unqualified name SHALL match every column of the star with that name
(both `g` columns of `t JOIN u ON t.g = u.g`), a qualified one only that
table's. `EXCLUDE` SHALL leave the matched columns out of the star.
`REPLACE` SHALL put the expression in place of each matched column, at
its position, named by the column's name, with the expression's type; the
expression is bound as a select-list item (input columns, aggregates and
window functions allowed as there). `ORDER BY` names and `GROUP BY ALL`
SHALL see the replaced output column.

The following SHALL fail with category `binding` and a message containing
the name and `EXCLUDE` or `REPLACE`: a name that matches no column of the
star; a name given twice in one list; a name given in both lists. A select
list left without columns SHALL fail with category `binding` and a message
containing `EXCLUDE`. `EXCLUDE` and `REPLACE` SHALL stay names everywhere
else (`replace(...)` remains the string function).

This follows DuckDB 2.0.1 (tested); Snowflake uses the same spelling (from
documentation). ClickHouse and BigQuery write `* EXCEPT (...)`, which is
not offered because it reads like the set operation. PostgreSQL 18 and
SQLite have neither (tested: syntax error).

In the scenarios, `T` stands for `(VALUES (1, 3, 'a')) AS t(g, x, y)` and
`U` for `(VALUES (1, 9)) AS u(g, z)`.

#### Scenario: Excluding columns
- **WHEN** `SELECT * EXCLUDE (x) FROM T`, `SELECT * EXCLUDE (X, "y") FROM T` and `SELECT * EXCLUDE x FROM T` are executed
- **THEN** the first and third return columns `g`, `y` with the row `(1, 'a')`, and the second column `g` with the row `(1)`

#### Scenario: Excluding a name that several columns have
- **WHEN** `SELECT * EXCLUDE (g) FROM T JOIN U ON t.g = u.g`, `SELECT * EXCLUDE (t.g) FROM T JOIN U ON t.g = u.g`, `SELECT * EXCLUDE (g) FROM T JOIN U USING (g)` and `SELECT t.* EXCLUDE (x), u.* FROM T, U` are executed
- **THEN** the first returns columns `x`, `y`, `z` with `(3, 'a', 9)`; the second `x`, `y`, `g`, `z` with `(3, 'a', 1, 9)`; the third `x`, `y`, `z` with `(3, 'a', 9)`; the fourth `g`, `y`, `g`, `z` with `(1, 'a', 1, 9)`

#### Scenario: Replacing columns
- **WHEN** `SELECT * REPLACE (x * 10 AS x) FROM T`, `SELECT * REPLACE (upper(y) AS y, 'q' AS g) FROM T`, `SELECT * REPLACE (y || g AS x) FROM T` and `SELECT * EXCLUDE (g) REPLACE (x + 1 AS x) FROM T` are executed
- **THEN** the first returns columns `g`, `x`, `y` with `(1, 30, 'a')`; the second `('q', 3, 'A')` with `g` of type `VARCHAR`; the third `(1, 'a1', 'a')`; the fourth columns `x`, `y` with `(4, 'a')`

#### Scenario: Replacing a name that several columns have
- **WHEN** `SELECT * REPLACE (t.g * 10 AS g) FROM T JOIN U ON t.g = u.g` is executed
- **THEN** the columns are `g`, `x`, `y`, `g`, `z` and the row is `(10, 3, 'a', 10, 9)`

#### Scenario: ORDER BY and GROUP BY ALL see the output columns
- **WHEN** `SELECT * REPLACE (-x AS x) FROM (VALUES (1), (2)) AS v(x) ORDER BY x` and `SELECT * EXCLUDE (x) FROM (VALUES (1, 3, 'a'), (1, 4, 'a')) AS t(g, x, y) GROUP BY ALL` are executed
- **THEN** the first returns `(-2)`, `(-1)` in that order, and the second only `(1, 'a')`

#### Scenario: Invalid EXCLUDE and REPLACE
- **WHEN** `SELECT * EXCLUDE (nope) FROM T`, `SELECT * REPLACE (1 AS nope) FROM T`, `SELECT * EXCLUDE (u.g) FROM T`, `SELECT t.* EXCLUDE (z) FROM T, U`, `SELECT * EXCLUDE (x, X) FROM T`, `SELECT * EXCLUDE (x) REPLACE (x + 1 AS x) FROM T` and `SELECT * EXCLUDE (g, x, y) FROM T` are executed
- **THEN** each fails with category `binding`; the messages contain `nope` and `EXCLUDE`, `nope` and `REPLACE`, `g` and `EXCLUDE`, `z` and `EXCLUDE`, `x` and `EXCLUDE`, `x` and `REPLACE`, and `EXCLUDE` respectively

#### Scenario: Excluding every star column next to other items
- **WHEN** `SELECT * EXCLUDE (g, x, y), 0 AS zero FROM T` is executed
- **THEN** the only column is `zero` and the row is `(0)`

#### Scenario: The words stay names
- **WHEN** `SELECT 1 AS exclude, replace('ab', 'a', 'c') AS replace` and `SELECT 2 exclude` are executed
- **THEN** the first returns columns `exclude`, `replace` with `(1, 'cb')`, and the second column `exclude` with `(2)`

### Requirement: Row selection conveniences in subqueries
`DISTINCT ON`, `QUALIFY`, `EXCLUDE` and `REPLACE` SHALL work in every
`SELECT`: in derived tables, CTEs, subqueries (correlated ones included,
where `DISTINCT ON` and `QUALIFY` apply per outer row), `LATERAL` inputs
and operands of set operations.

In the scenarios, `T` stands for `(VALUES (1, 3, 'a'), (1, 1, 'b'), (2, 5,
'c'), (2, NULL, 'd'), (NULL, 7, 'e'), (NULL, 2, 'f')) AS t(g, x, y)`.

#### Scenario: DISTINCT ON in a correlated subquery
- **WHEN** `SELECT o.k, (SELECT DISTINCT ON (g) x FROM T WHERE g = o.k ORDER BY g, x DESC) AS x FROM (VALUES (1), (2), (3)) AS o(k) ORDER BY o.k` is executed
- **THEN** the rows are `(1, 3)`, `(2, 5)`, `(3, NULL)` in that order

#### Scenario: QUALIFY in a LATERAL input and with an outer reference
- **WHEN** `SELECT o.k, l.x FROM (VALUES (1), (2)) AS o(k), LATERAL (SELECT x FROM T WHERE g = o.k QUALIFY row_number() OVER (ORDER BY x DESC) = 1) AS l ORDER BY o.k` and `SELECT o.k, (SELECT count(*) FROM (SELECT x FROM T QUALIFY row_number() OVER (ORDER BY x) <= o.k) AS s) AS n FROM (VALUES (1), (3)) AS o(k) ORDER BY o.k` are executed
- **THEN** the first returns `(1, 3)`, `(2, 5)`, and the second `(1, 1)`, `(3, 3)`, each in that order

#### Scenario: EXCLUDE and REPLACE over a CTE, DISTINCT ON in a set operation
- **WHEN** `WITH c AS (SELECT * EXCLUDE (y) FROM T) SELECT * REPLACE (x * 2 AS x) FROM c WHERE g = 1 ORDER BY x` and `SELECT DISTINCT ON (g) g FROM T UNION ALL SELECT 9 ORDER BY 1` are executed
- **THEN** the first returns `(1, 2)`, `(1, 6)`, and the second `(1)`, `(2)`, `(9)`, `(NULL)`, each in that order

### Requirement: Recursive CTEs
`WITH RECURSIVE` SHALL be accepted wherever `WITH` is. Its CTEs SHALL
follow "Common table expressions", except that a CTE whose query refers
to its own name is recursive.

**Form.** A recursive CTE's query SHALL have the form `starting part
UNION [ALL] recursive part`, where only the recursive part refers to the
CTE.
- Either part MAY be a query in parentheses with its own clauses, `ORDER
  BY` and `LIMIT` included; these apply per run of that part.
- The following SHALL fail with category `binding`:
  - a self-reference in a query that is not `UNION [ALL]`, i.e. a single
    `SELECT`, `INTERSECT`, `EXCEPT` or `UNION [ALL] BY NAME` (message
    containing the name and `UNION`);
  - a self-reference in the starting part (message containing the name
    and `starting part`); `a UNION ALL b UNION ALL c` with references in
    `b` and `c` is of this kind, since `a UNION ALL b` is the starting
    part;
  - `ORDER BY`, `LIMIT`, `OFFSET` or `FETCH` on the whole `starting part
    UNION recursive part` (message containing the name and the clause).

**Evaluation.**
- The starting part SHALL run once, and its rows are added to the result.
- Then the recursive part SHALL run again and again. In each run, every
  reference to the CTE reads exactly the rows the previous run added (the
  starting part's rows in the first run), and the rows it returns are
  added.
- The recursion SHALL end when a run adds no rows; the starting part
  adding no rows ends it before the first run.
- With `UNION`, a row equal to a row already added SHALL NOT be added
  again, also within one run. Rows are compared as `SELECT DISTINCT`
  compares them: NULL equals NULL.
- With `UNION ALL` every row SHALL be added.
- The order of the CTE's rows is unspecified.

**Names.** The CTE's columns SHALL be named by its column list, else by
the starting part. A CTE in a `WITH RECURSIVE` list that does not refer
to itself SHALL behave as it does without `RECURSIVE`. A recursive CTE
MAY be referenced like any other CTE in the CTEs after it and in the
query, and MAY carry `MATERIALIZED` or `NOT MATERIALIZED`.

**Correlation.** A recursive CTE that refers to columns of an enclosing
query SHALL fail with category `binding` and a message containing the
name and `outer query` (DuckDB and PostgreSQL support this; see
`ROADMAP.md`).

`recursive` SHALL stay a name outside `WITH RECURSIVE`.

#### Scenario: Counting up
- **WHEN** the query `WITH RECURSIVE t(n) AS (SELECT 1 UNION ALL SELECT n + 1 FROM t WHERE n < 5) SELECT n FROM t ORDER BY n` is executed
- **THEN** the rows are `1`, `2`, `3`, `4`, `5` in that order

#### Scenario: A path built per row, names from the starting part
- **WHEN** the query `WITH RECURSIVE t AS (SELECT 1 AS n, '1' AS path UNION ALL SELECT n + 1, path || '>' || CAST(n + 1 AS VARCHAR) FROM t WHERE n < 3) SELECT n, path FROM t ORDER BY n` is executed
- **THEN** the result has columns `n`, `path` and the rows `(1, '1')`, `(2, '1>2')`, `(3, '1>2>3')` in that order

#### Scenario: UNION ends cycles in graph data
- **WHEN** the query `WITH RECURSIVE e(a, b) AS (VALUES (1, 2), (2, 3), (3, 1), (3, 4), (5, 6)), r(n) AS (SELECT 1 UNION SELECT e.b FROM r JOIN e ON e.a = r.n) SELECT n FROM r ORDER BY n` is executed
- **THEN** the rows are `1`, `2`, `3`, `4` in that order

#### Scenario: UNION compares NULL as equal
- **WHEN** the queries `WITH RECURSIVE t(n) AS (SELECT CAST(NULL AS BIGINT) UNION SELECT n FROM t) SELECT count(*), count(n) FROM t` and `WITH RECURSIVE t(n) AS (SELECT 1 UNION ALL SELECT NULL FROM t WHERE n IS NOT NULL) SELECT n FROM t ORDER BY n NULLS LAST` are executed
- **THEN** the first returns `(1, 0)`; the second returns `1`, `NULL` in that order

#### Scenario: An empty starting part
- **WHEN** the query `WITH RECURSIVE t(n) AS (SELECT 1 WHERE false UNION ALL SELECT n + 1 FROM t) SELECT count(*) FROM t` is executed
- **THEN** the single value is `0`

#### Scenario: Over a Parquet file
- **WHEN** the query `WITH RECURSIVE t(id, names) AS (SELECT id, name FROM 'testdata/people.parquet' WHERE id = 1 UNION ALL SELECT p.id, t.names || ',' || p.name FROM t JOIN 'testdata/people.parquet' AS p ON p.id = t.id + 1) SELECT names FROM t ORDER BY id` is executed
- **THEN** the rows are `'alice'`, `'alice,bob'`, `'alice,bob,carol'` in that order

#### Scenario: Parenthesized parts with ORDER BY and LIMIT per run
- **WHEN** the query `WITH RECURSIVE t(n) AS ((SELECT x FROM (VALUES (3), (1), (2)) AS v(x) ORDER BY x LIMIT 1) UNION ALL (SELECT n + 1 FROM t WHERE n < 30 ORDER BY n DESC LIMIT 1)) SELECT min(n), max(n), count(*) FROM t` is executed
- **THEN** the single row is `(1, 30, 30)`

#### Scenario: Referenced several times, materialized or not
- **WHEN** the queries `WITH RECURSIVE t(n) AS (SELECT 1 UNION ALL SELECT n + 1 FROM t WHERE n < 3) SELECT count(*) FROM t AS a, t AS b`, the same with `t(n) AS MATERIALIZED (...)` and the same with `t(n) AS NOT MATERIALIZED (...)` are executed
- **THEN** each returns `(9)`

#### Scenario: Recursive and plain CTEs in one list
- **WHEN** the query `WITH RECURSIVE t(n) AS (SELECT 1 UNION ALL SELECT n + 1 FROM t WHERE n < 3), u AS (SELECT n * 10 AS m FROM t), w(k) AS (SELECT 1 UNION ALL SELECT k + 1 FROM w WHERE k < (SELECT max(m) FROM u)) SELECT max(k), count(*) FROM w` is executed
- **THEN** the single row is `(30, 30)`

#### Scenario: WITH RECURSIVE without a recursive CTE
- **WHEN** the queries `WITH RECURSIVE t AS (SELECT 1 AS x) SELECT * FROM t` and `WITH RECURSIVE t(n) AS (SELECT 1 UNION SELECT 1) SELECT * FROM t` are executed
- **THEN** each returns the single row `(1)`

#### Scenario: Inside a subquery and a derived table
- **WHEN** the query `SELECT id, (WITH RECURSIVE t(n) AS (SELECT 1 UNION ALL SELECT n + 1 FROM t WHERE n < 3) SELECT sum(n) FROM t) AS s FROM (WITH RECURSIVE u(id) AS (SELECT 1 UNION ALL SELECT id + 1 FROM u WHERE id < 2) SELECT id FROM u) AS d ORDER BY id` is executed
- **THEN** the rows are `(1, 6)`, `(2, 6)` in that order

#### Scenario: Invalid forms
- **WHEN** the queries `WITH RECURSIVE t(n) AS (SELECT n FROM t) SELECT * FROM t`, `WITH RECURSIVE t(n) AS (SELECT 1 INTERSECT SELECT n + 1 FROM t) SELECT * FROM t`, `WITH RECURSIVE t(n) AS (SELECT 1 AS n UNION ALL BY NAME SELECT n + 1 AS n FROM t WHERE n < 3) SELECT * FROM t`, `WITH RECURSIVE t(n) AS (SELECT 1 FROM t UNION ALL SELECT 1) SELECT * FROM t` and `WITH RECURSIVE t(n) AS (SELECT 1 UNION ALL SELECT n + 1 FROM t WHERE n < 3 UNION ALL SELECT n + 10 FROM t WHERE n < 3) SELECT * FROM t` are executed
- **THEN** each fails with category `binding` and a message containing `t`; the first three messages contain `UNION`, the last two `starting part`

#### Scenario: ORDER BY and LIMIT on the whole recursive query
- **WHEN** the queries `WITH RECURSIVE t(n) AS (SELECT 1 UNION ALL SELECT n + 1 FROM t WHERE n < 3 ORDER BY n) SELECT * FROM t` and `WITH RECURSIVE t(n) AS (SELECT 1 UNION ALL SELECT n + 1 FROM t WHERE n < 3 LIMIT 2) SELECT * FROM t` are executed
- **THEN** they fail with category `binding` and messages containing `t` and `ORDER BY`, and `t` and `LIMIT`, respectively

#### Scenario: Correlated recursive CTE
- **WHEN** the query `SELECT k, (WITH RECURSIVE t(n) AS (SELECT 1 UNION ALL SELECT n + 1 FROM t WHERE n < k) SELECT count(*) FROM t) AS c FROM (VALUES (2), (4)) AS v(k)` is executed
- **THEN** it fails with category `binding` and a message containing `t` and `outer query`

#### Scenario: The word stays a name
- **WHEN** the query `SELECT 1 AS recursive` is executed
- **THEN** the result has the column `recursive` and the row `(1)`

### Requirement: Recursive references
The recursive part of a recursive CTE SHALL refer to the CTE only as a
table in `FROM`, at any depth of nesting: directly, in a join, in a
derived table, in a `LATERAL` input, or in a CTE defined inside the
recursive part.
- It MAY refer to it several times. It MAY refer to it on the
  NULL-supplying side of an outer join, and under aggregates and window
  functions. Every reference reads the rows the previous run added.
- A reference inside a subquery in an expression (scalar, `IN`, `EXISTS`,
  `ANY`/`ALL`) SHALL fail with category `binding` and a message containing
  the name and `subquery`. This holds also when the subquery reads the
  CTE through a CTE defined inside the recursive part.
- Subqueries in the recursive part that do not read the CTE, correlated
  ones included, SHALL work as anywhere else.
- PostgreSQL refuses several references, aggregates and outer joins;
  DuckDB allows references in subqueries. This follows DuckDB without
  subqueries.

#### Scenario: Two references in one run
- **WHEN** the query `WITH RECURSIVE t(n) AS (SELECT 1 UNION ALL SELECT a.n + b.n FROM t AS a, t AS b WHERE a.n < 10) SELECT n FROM t ORDER BY n` is executed
- **THEN** the rows are `1`, `2`, `4`, `8`, `16` in that order

#### Scenario: Two recursive branches in parentheses
- **WHEN** the query `WITH RECURSIVE t(n) AS (SELECT 1 UNION ALL (SELECT n + 1 FROM t WHERE n < 3 UNION ALL SELECT n + 10 FROM t WHERE n < 3)) SELECT n FROM t ORDER BY n` is executed
- **THEN** the rows are `1`, `2`, `3`, `11`, `12` in that order

#### Scenario: Aggregates, window functions and outer joins over the previous run
- **WHEN** the queries `WITH RECURSIVE t(n) AS (SELECT 1 UNION ALL SELECT max(n) + 1 FROM t HAVING max(n) < 3) SELECT n FROM t ORDER BY n`, `WITH RECURSIVE t(n) AS (SELECT 1 UNION ALL SELECT n + row_number() OVER () FROM t WHERE n < 3) SELECT n FROM t ORDER BY n` and `WITH RECURSIVE t(n) AS (SELECT 1 UNION ALL SELECT n + 1 FROM (SELECT 1 AS x) AS s LEFT JOIN t ON true WHERE n < 3) SELECT n FROM t ORDER BY n` are executed
- **THEN** each returns `1`, `2`, `3` in that order

#### Scenario: Derived tables, LATERAL inputs and inner CTEs
- **WHEN** the queries `WITH RECURSIVE t(n) AS (SELECT 1 UNION ALL SELECT n + 1 FROM (SELECT * FROM t) AS s WHERE n < 3) SELECT n FROM t ORDER BY n`, `WITH RECURSIVE t(n) AS (SELECT 1 UNION ALL SELECT s.m FROM (VALUES (1)) AS v(x), LATERAL (SELECT n + x AS m FROM t WHERE n < 3) AS s) SELECT n FROM t ORDER BY n` and `WITH RECURSIVE t(n) AS (SELECT 1 UNION ALL (WITH u AS MATERIALIZED (SELECT n FROM t) SELECT a.n + 1 FROM u AS a JOIN u AS b ON a.n = b.n WHERE a.n < 3)) SELECT n FROM t ORDER BY n` are executed
- **THEN** each returns `1`, `2`, `3` in that order

#### Scenario: Subqueries that do not read the CTE
- **WHEN** the query `WITH RECURSIVE t(n) AS (SELECT 1 UNION ALL SELECT n + 1 FROM t WHERE n < (SELECT max(x) FROM (VALUES (2), (4)) AS v(x)) AND EXISTS (SELECT 1 FROM (VALUES (1), (2), (3)) AS w(y) WHERE y = n)) SELECT n FROM t ORDER BY n` is executed
- **THEN** the rows are `1`, `2`, `3`, `4` in that order

#### Scenario: A reference inside a subquery
- **WHEN** the queries `WITH RECURSIVE t(n) AS (SELECT 1 UNION ALL SELECT 2 WHERE EXISTS (SELECT 1 FROM t WHERE n < 2)) SELECT * FROM t` and `WITH RECURSIVE t(n) AS (SELECT 1 UNION ALL (WITH u AS (SELECT n FROM t) SELECT n + 1 FROM u WHERE n < (SELECT max(n) FROM u) + 1 AND n < 3)) SELECT * FROM t` are executed
- **THEN** each fails with category `binding` and a message containing `t` and `subquery`

### Requirement: Recursive CTE column types
A recursive CTE's column types SHALL be the starting part's column
types, except that a `DECIMAL(p,s)` column SHALL be `DECIMAL(38,s)`. An
untyped literal in the starting part takes the type it would take as the
only operand of a set operation (a quoted literal `VARCHAR`).

**Converting the recursive part.** Each value of the recursive part
SHALL be converted to its column's type when it is:
- an integer, into an integer or decimal column;
- a decimal of the same or a smaller scale, into a decimal column;
- `REAL`, into a `DOUBLE` column;
- NULL or an untyped literal that can take the column's type, into any
  column;
- of the column's type exactly, for every other type.

A converted value out of the column's range SHALL fail as the same
`CAST` fails.

**Other types.** Any other type SHALL fail with category `type`, a message
containing the CTE's name, the column's name, and both types, and a hint
containing `CAST`. This covers:
- an integer column receiving a decimal or float;
- a decimal of a larger scale;
- a `DATE` column receiving a `TIMESTAMP`;
- a starting part's NULL column receiving anything but NULL.

PostgreSQL requires both parts to have one type and fails otherwise;
DuckDB casts silently (rounding `1.5` into an integer column) and keeps
`DECIMAL(2,1)` for `1.0`.

#### Scenario: Integer and date columns
- **WHEN** the queries `WITH RECURSIVE t(n) AS (SELECT CAST(1 AS INTEGER) UNION ALL SELECT n + 1 FROM t WHERE n < 3) SELECT max(n), typeof(max(n)) FROM t` and `WITH RECURSIVE t(d) AS (SELECT DATE '2024-01-30' UNION ALL SELECT d + 1 FROM t WHERE d < DATE '2024-02-02') SELECT d FROM t ORDER BY d` are executed
- **THEN** the first returns `(3, 'INTEGER')`; the second returns `2024-01-30`, `2024-01-31`, `2024-02-01`, `2024-02-02` in that order

#### Scenario: A decimal counter does not overflow its literal's precision
- **WHEN** the query `WITH RECURSIVE t(n) AS (SELECT 1.0 UNION ALL SELECT n + 1.0 FROM t WHERE n < 20) SELECT max(n), typeof(max(n)) FROM t` is executed
- **THEN** the single row is `(20.0, 'DECIMAL(38,1)')`

#### Scenario: NULL, strings and an untyped literal in the recursive part
- **WHEN** the query `WITH RECURSIVE t(s, x) AS (SELECT 'a', 1 UNION ALL SELECT s || 'b', NULL FROM t WHERE length(s) < 3) SELECT s, x, typeof(s) FROM t ORDER BY s` is executed
- **THEN** the rows are `('a', 1, 'VARCHAR')`, `('ab', NULL, 'VARCHAR')`, `('abb', NULL, 'VARCHAR')` in that order

#### Scenario: A value out of the column's range
- **WHEN** the query `WITH RECURSIVE t(n) AS (SELECT CAST(100 AS TINYINT) UNION ALL SELECT n + 100 FROM t WHERE n < 200) SELECT * FROM t` is executed
- **THEN** it fails with category `type` and a message containing `out of range for TINYINT`, as `CAST(200 AS TINYINT)` does

#### Scenario: Types that do not convert
- **WHEN** the queries `WITH RECURSIVE t(n) AS (SELECT 1 UNION ALL SELECT n + 0.5 FROM t WHERE n < 2) SELECT * FROM t`, `WITH RECURSIVE t(n) AS (SELECT 1.0 UNION ALL SELECT n * 1.5 FROM t WHERE n < 2) SELECT * FROM t`, `WITH RECURSIVE t(d) AS (SELECT DATE '2024-01-01' UNION ALL SELECT d + INTERVAL '1 day' FROM t WHERE d < DATE '2024-01-03') SELECT * FROM t` and `WITH RECURSIVE t(n) AS (SELECT NULL UNION ALL SELECT 1 FROM t WHERE n IS NULL) SELECT * FROM t` are executed
- **THEN** each fails with category `type`, a message containing `t` and the column's name (`n`, `n`, `d`, `n`), and a hint containing `CAST`

### Requirement: Runaway recursion
A recursive CTE SHALL fail with category `execution` and a message
containing its name and `1000000` when its recursive part has run
1,000,000 times and the last run still added rows. That is, a run number
1,000,001 never starts. Step 12 makes the limit a setting; until then it
is fixed. PostgreSQL, DuckDB and SQLite have no limit; MySQL stops after
1,000 rounds and SQL Server after 100.

A recursive CTE that runs as part of the query that uses it (see "Common
table expressions": used once, without `MATERIALIZED`) SHALL stop when
that query needs no more rows. An outer `LIMIT` or an `EXISTS` therefore
ends a recursion that has no stopping condition. A materialized recursive
CTE SHALL run to its end.

#### Scenario: The limit
- **WHEN** the queries `WITH RECURSIVE t(n) AS (SELECT 1 UNION ALL SELECT n + 1 FROM t WHERE n < 1000000) SELECT count(*), max(n) FROM t` and `WITH RECURSIVE t(n) AS (SELECT 1 UNION ALL SELECT n + 1 FROM t WHERE n < 1000001) SELECT count(*) FROM t` are executed
- **THEN** the first returns `(1000000, 1000000)`; the second fails with category `execution` and a message containing `t` and `1000000`

#### Scenario: No stopping condition
- **WHEN** the query `WITH RECURSIVE t(n) AS (SELECT 1 UNION ALL SELECT n + 1 FROM t) SELECT count(*) FROM t` is executed
- **THEN** it fails with category `execution` and a message containing `t` and `1000000`

#### Scenario: LIMIT and EXISTS stop the recursion
- **WHEN** the queries `WITH RECURSIVE t(n) AS (SELECT 1 UNION ALL SELECT n + 1 FROM t) SELECT n FROM t LIMIT 3` and `SELECT EXISTS (WITH RECURSIVE t(n) AS (SELECT 1 UNION ALL SELECT n + 1 FROM t) SELECT * FROM t WHERE n = 5) AS e` are executed
- **THEN** the first returns three rows, `1`, `2`, `3` in any order; the second returns `true`

#### Scenario: A materialized recursive CTE runs to its end
- **WHEN** the query `WITH RECURSIVE t(n) AS MATERIALIZED (SELECT 1 UNION ALL SELECT n + 1 FROM t) SELECT n FROM t LIMIT 3` is executed
- **THEN** it fails with category `execution` and a message containing `t` and `1000000`

### Requirement: Rounding functions
`round(x [, n])` SHALL round `x` to `n` decimal places (0 without `n`),
halfway values away from zero, for every numeric type. `trunc(x [, n])`
SHALL cut `x` to `n` decimal places toward zero. `ceil(x)` (also spelled
`ceiling`) SHALL return the smallest whole number not below `x`, `floor(x)`
the largest not above it. `n` SHALL be an integer and MAY be negative,
which rounds or cuts to tens, hundreds, ... (`round(1234.5, -2)` is 1200).
A NULL argument SHALL give NULL.

The result type SHALL follow the argument:
- An integer argument (`TINYINT` to `BIGINT`) SHALL give `BIGINT`; with
  `n` ≥ 0 or without `n` its value is unchanged.
- A `REAL` or `DOUBLE` argument SHALL give `DOUBLE`.
- A `DECIMAL(p,s)` argument SHALL stay a decimal. With a constant `n`:
  `n` ≥ `s` gives `DECIMAL(p,s)` unchanged; 0 ≤ `n` < `s` gives
  `DECIMAL(min(p-s+n+1, 38), n)`; `n` < 0 gives `DECIMAL(min(p-s+1, 38),
  0)`. `ceil` and `floor` give `DECIMAL(min(p-s+1, 38), 0)` (unchanged
  when `s` is 0). With an `n` that is not constant the result is
  `DECIMAL(min(p+1, 38), s)`, rounded or cut at `n` places and padded
  with zeros.
- A quoted literal SHALL be read as a decimal number (`round('2.5')` is
  3).

A result that does not fit its type (`round(9223372036854775807, -1)`)
SHALL fail with category `execution`. Any other argument type SHALL fail
with category `type`.

This follows DuckDB 2.0.1 (tested), which also rounds `DOUBLE` halfway
values away from zero and keeps decimals decimal (with `DECIMAL(p, n)`
types). PostgreSQL 18 rounds `DOUBLE PRECISION` halfway values to even
(`round(2.5::float8)` is 2, tested), rounds `NUMERIC` away from zero, and
has no `round(double precision, integer)`.

#### Scenario: Halfway values round away from zero
- **WHEN** `SELECT round(2.5), round(-2.5), round(CAST(2.5 AS DOUBLE)), round(CAST(-0.5 AS DOUBLE)), round(7), round('2.5')` is executed
- **THEN** the row is `(3, -3, 3.0, -1.0, 7, 3)`

#### Scenario: Decimal places, also negative
- **WHEN** `SELECT round(1.2345, 2), trunc(1.789, 2), trunc(-1.789, 2), round(1234.5, -2), trunc(1299, -2), round(CAST(1.25 AS DOUBLE), 1), round(1250, -2)` is executed
- **THEN** the row is `(1.23, 1.78, -1.78, 1200, 1200, 1.3, 1300)`

#### Scenario: Ceiling and floor
- **WHEN** `SELECT ceil(1.2), ceiling(-1.2), floor(1.8), floor(-1.2), ceil(CAST(1.5 AS DOUBLE)), floor(5), trunc(-1.8)` is executed
- **THEN** the row is `(2, -1, 1, -2, 2.0, 5, -1)`

#### Scenario: Result types
- **WHEN** `SELECT typeof(round(1.234, 2)), typeof(round(9.99, 1)), typeof(round(1.234)), typeof(round(1.234, 5)), typeof(round(1234.5, -2)), typeof(ceil(12.34)), typeof(floor(CAST(1 AS INTEGER))), typeof(trunc(CAST(1.5 AS REAL)))` is executed
- **THEN** the row is `('DECIMAL(4,2)', 'DECIMAL(3,1)', 'DECIMAL(2,0)', 'DECIMAL(4,3)', 'DECIMAL(5,0)', 'DECIMAL(3,0)', 'BIGINT', 'DOUBLE')`

#### Scenario: Rounding to a non-constant number of places
- **WHEN** `SELECT round(1.2345, n), typeof(round(1.2345, n)) FROM (VALUES (1), (3)) AS t(n) ORDER BY n` is executed
- **THEN** the rows are `(1.2000, 'DECIMAL(6,4)')` and `(1.2350, 'DECIMAL(6,4)')` in that order

#### Scenario: Rounding past the type's range
- **WHEN** `SELECT round(9223372036854775807, -1)` or `SELECT round(CAST(99999999999999999999999999999999999999 AS DECIMAL(38,0)), -1)` is executed
- **THEN** each fails with category `execution` and a message containing `round`

#### Scenario: Invalid arguments
- **WHEN** `SELECT round('abc')`, `SELECT round(1.5, 1.5)`, `SELECT ceil(DATE '2024-01-01')` or `SELECT round(1, 2, 3)` is executed
- **THEN** the first three fail with category `type` and the last with category `binding`

### Requirement: Absolute value, sign and remainder
`abs(x)` SHALL return the absolute value of a number, `sign(x)` -1, 0 or
1 by its sign, and `mod(a, b)` the same as `a % b` (see "Arithmetic"). An
integer argument of `abs` and `sign` SHALL give `BIGINT`, a `REAL` or
`DOUBLE` one `DOUBLE`; `abs` SHALL keep a decimal's type, `sign` SHALL give
`BIGINT` for a decimal (DuckDB 2.0.1 gives `TINYINT`, PostgreSQL 18 a
`NUMERIC`, tested). `sign` of NaN SHALL be NaN. `abs` of the smallest
`BIGINT` SHALL fail with category `execution`, as `-x` does; PostgreSQL 18
fails the same way (tested). A NULL argument SHALL give NULL; a
non-numeric argument SHALL fail with category `type`.

#### Scenario: Absolute value and sign
- **WHEN** `SELECT abs(-2), abs(-2.50), abs(CAST(-1.5 AS DOUBLE)), sign(-7), sign(0), sign(2.5), sign(CAST(-0.5 AS DOUBLE)), typeof(abs(-2.50)), typeof(sign(2.5))` is executed
- **THEN** the row is `(2, 2.50, 1.5, -1, 0, 1, -1.0, 'DECIMAL(3,2)', 'BIGINT')`

#### Scenario: mod is the remainder operator
- **WHEN** `SELECT mod(-7, 3), mod(7.5, 2), mod(NULL, 2)` is executed
- **THEN** the row is `(-1, 1.5, NULL)`
- **WHEN** `SELECT mod(7, 0)` is executed
- **THEN** it fails with category `execution` and a message containing `division by zero`

#### Scenario: abs overflows like negation
- **WHEN** `SELECT abs(-9223372036854775807 - 1)` is executed
- **THEN** it fails with category `execution` and a message containing `overflow`

### Requirement: greatest and least
`greatest(x, ...)` and `least(x, ...)` SHALL return the largest and the
smallest of their arguments, compared as by `<`. The arguments SHALL
combine into one type as the values of a `CASE` do; arguments of types
that do not combine SHALL fail with category `type`, list arguments too.
NULL arguments SHALL be ignored; the result SHALL be NULL only when every
argument is NULL. PostgreSQL 18 and DuckDB 2.0.1 behave the same (tested).
At least one argument SHALL be given (category `binding`).

#### Scenario: Numbers, strings and dates
- **WHEN** `SELECT greatest(1, 2.5, 2), least(3, 1, 2), greatest('apple', 'pear'), least(DATE '2024-01-02', DATE '2023-12-31'), typeof(greatest(1, 2.5))` is executed
- **THEN** the row is `(2.5, 1, 'pear', 2023-12-31, 'DECIMAL(20,1)')`

#### Scenario: NULLs are ignored
- **WHEN** `SELECT greatest(1, NULL, 3), least(NULL, 2), greatest(NULL, NULL)` is executed
- **THEN** the row is `(3, 2, NULL)`

#### Scenario: Per row
- **WHEN** `SELECT least(a, b) FROM (VALUES (1, 5), (7, 2), (NULL, 4)) AS t(a, b) ORDER BY 1` is executed
- **THEN** the rows are `(1)`, `(2)`, `(4)` in that order

#### Scenario: Types that do not combine
- **WHEN** `SELECT greatest(1, DATE '2024-01-01')` or `SELECT least()` is executed
- **THEN** the first fails with category `type` and the second with category `binding`

### Requirement: Mathematical functions
These functions SHALL return `DOUBLE`, converting integer and decimal
arguments to `DOUBLE` (quoted literals and NULL too); other argument types
SHALL fail with category `type`:
`sqrt(x)`, `cbrt(x)`, `power(x, y)` (also spelled `pow`), `exp(x)`,
`ln(x)`, `log10(x)`, `log2(x)`, `log(x)` (base 10), `log(b, x)` (base
`b`), `degrees(x)`, `radians(x)`, `sin(x)`, `cos(x)`, `tan(x)`, `cot(x)`,
`asin(x)`, `acos(x)`, `atan(x)`, `atan2(y, x)`, and `pi()` (no
arguments). A NULL argument SHALL give NULL. DuckDB 2.0.1 returns
`DOUBLE` the same way; PostgreSQL 18 computes `NUMERIC` arguments as
`NUMERIC` (tested).

With finite arguments, a result that is not a real number SHALL fail
with category `execution` and a message that starts with the function's
name, as in PostgreSQL 18 (tested); DuckDB 2.0.1 returns NaN, infinity
or NULL instead (tested):
- the square root of a negative number;
- the logarithm of zero or of a negative number, also as `log`'s base,
  and base 1;
- zero raised to a negative power, and a negative number raised to a
  power that is not a whole number;
- `asin` or `acos` of a value outside -1 to 1;
- a result too large for `DOUBLE` (`exp(1000)`, `cot(0)`).

A NaN or infinite argument (as Parquet files may hold) SHALL give the
function's IEEE result without an error.

#### Scenario: Roots, powers and logarithms
- **WHEN** `SELECT sqrt(16), cbrt(-27), power(2, 10), pow(2.0, -1), exp(0), ln(1), log10(1000), log2(8), log(100), log(2, 8)` is executed
- **THEN** the row is `(4.0, -3.0, 1024.0, 0.5, 1.0, 0.0, 3.0, 3.0, 2.0, 3.0)`

#### Scenario: Trigonometry and angles
- **WHEN** `SELECT pi(), degrees(pi()), radians(180) = pi(), sin(0), cos(0), atan2(1, 1) * 4 = pi(), asin(1) * 2 = pi(), acos(1), atan(0), tan(0)` is executed
- **THEN** the row is `(3.141592653589793, 180.0, true, 0.0, 1.0, true, true, 0.0, 0.0, 0.0)`

#### Scenario: Integer arguments give DOUBLE
- **WHEN** `SELECT typeof(sqrt(4)), typeof(power(CAST(2 AS INTEGER), 3)), typeof(ln(2.5)), sqrt(NULL), power(2, NULL)` is executed
- **THEN** the row is `('DOUBLE', 'DOUBLE', 'DOUBLE', NULL, NULL)`

#### Scenario: Arguments outside the domain
- **WHEN** `SELECT sqrt(-1)`, `SELECT ln(0)`, `SELECT log10(-5)`, `SELECT log(1, 8)`, `SELECT power(0, -1)`, `SELECT power(-8, 0.5)`, `SELECT asin(2)`, `SELECT exp(1000)` or `SELECT cot(0)` is executed
- **THEN** each fails with category `execution` and a message starting with the function's name

#### Scenario: Domain errors per row
- **WHEN** `SELECT sqrt(x) FROM (VALUES (4), (-4)) AS t(x)` is executed
- **THEN** it fails with category `execution`
- **WHEN** `SELECT sqrt(x) FROM (VALUES (4), (-4)) AS t(x) WHERE x > 0` is executed
- **THEN** the row is `(2.0)`

#### Scenario: NaN passes through
- **WHEN** `SELECT sqrt(d), sign(d), round(d), greatest(d, 0) FROM 'testdata/nan.parquet' WHERE id = 2` is executed
- **THEN** the row is `(NaN, NaN, NaN, NaN)`

#### Scenario: Invalid arguments
- **WHEN** `SELECT sqrt('abc')`, `SELECT sin(DATE '2024-01-01')` or `SELECT pi(1)` is executed
- **THEN** the first two fail with category `type` and the last with category `binding`

### Requirement: Statistical aggregates
`var_samp(x)` SHALL return the sample variance of the non-NULL values of
`x` (the sum of squared differences from their mean, divided by the count
minus 1), `var_pop(x)` the population variance (divided by the count),
`stddev_samp(x)` and `stddev_pop(x)` their square roots. `variance` SHALL
be another name for `var_samp` and `stddev` for `stddev_samp`. The
argument SHALL be numeric (integer, decimal or floating point; a NULL
literal too) and SHALL be computed as `DOUBLE`; the result SHALL be
`DOUBLE`. Any other argument type SHALL fail with category `type`. The
sample forms SHALL return NULL for fewer than two values, the population
forms NULL for none. A result too large for `DOUBLE` SHALL fail with
category `execution`. They SHALL work as window aggregates, with
`DISTINCT` and with `FILTER`, as `sum` does. DuckDB 2.0.1 behaves the same
(tested) but returns `inf` where this fails; PostgreSQL 18 computes integer
and decimal arguments as `NUMERIC` (tested).

#### Scenario: Sample and population statistics
- **WHEN** `SELECT stddev_samp(y), stddev(y), var_samp(y), variance(y), stddev_pop(y), var_pop(y), typeof(stddev(y)) FROM (VALUES (1), (2), (3), (4), (NULL)) AS t(y)` is executed
- **THEN** the row is `(1.2909944487358056, 1.2909944487358056, 1.6666666666666667, 1.6666666666666667, 1.118033988749895, 1.25, 'DOUBLE')`

#### Scenario: Few values
- **WHEN** `SELECT var_samp(y), var_pop(y), stddev_samp(y), stddev_pop(y) FROM (VALUES (5)) AS t(y)` is executed
- **THEN** the row is `(NULL, 0.0, NULL, 0.0)`
- **WHEN** `SELECT var_pop(y), count(*) FROM (VALUES (5)) AS t(y) WHERE y > 5` is executed
- **THEN** the row is `(NULL, 0)`

#### Scenario: Per group, with DISTINCT and FILTER
- **WHEN** `SELECT g, var_pop(y), var_pop(DISTINCT y), var_samp(y) FILTER (WHERE y < 4) FROM (VALUES (1, 1), (1, 1), (1, 4), (2, 3)) AS t(g, y) GROUP BY g ORDER BY g` is executed
- **THEN** the rows are `(1, 2.0, 2.25, 0.0)` and `(2, 0.0, 0.0, NULL)` in that order

#### Scenario: As window aggregates
- **WHEN** `SELECT x, var_pop(x) OVER (ORDER BY x ROWS BETWEEN 1 PRECEDING AND 1 FOLLOWING), stddev_samp(x) OVER () FROM (VALUES (1), (3), (5)) AS t(x) ORDER BY x` is executed
- **THEN** the rows are `(1, 1.0, 2.0)`, `(3, 2.6666666666666665, 2.0)`, `(5, 1.0, 2.0)` in that order

#### Scenario: Invalid arguments and overflow
- **WHEN** `SELECT var_pop('a' || 'b')` or `SELECT stddev(DATE '2024-01-01')` is executed
- **THEN** each fails with category `type`
- **WHEN** `SELECT var_pop(x) FROM (VALUES (CAST(1e300 AS DOUBLE)), (CAST(-1e300 AS DOUBLE))) AS t(x)` is executed
- **THEN** it fails with category `execution` and a message containing `overflow`

### Requirement: Boolean aggregates
`bool_and(x)` SHALL return true when every non-NULL value of `x` is true
and false when one is false; `bool_or(x)` true when one is true and false
when none is. Both SHALL return NULL when there is no non-NULL value. The
argument SHALL be `BOOLEAN` (a NULL literal too); any other type SHALL
fail with category `type`. They SHALL work as window aggregates, with
`DISTINCT` and with `FILTER`. PostgreSQL 18 and DuckDB 2.0.1 behave the
same (tested); PostgreSQL's `every` is not provided.

#### Scenario: All and any
- **WHEN** `SELECT g, bool_and(b), bool_or(b) FROM (VALUES (1, true), (1, false), (2, true), (2, NULL), (3, NULL)) AS t(g, b) GROUP BY g ORDER BY g` is executed
- **THEN** the rows are `(1, false, true)`, `(2, true, true)`, `(3, NULL, NULL)` in that order

#### Scenario: Over a condition and as a window aggregate
- **WHEN** `SELECT x, bool_or(x > 2) OVER (ORDER BY x), bool_and(x < 3) OVER () FROM (VALUES (1), (2), (3)) AS t(x) ORDER BY x` is executed
- **THEN** the rows are `(1, false, false)`, `(2, false, false)`, `(3, true, false)` in that order

#### Scenario: Not a boolean
- **WHEN** `SELECT bool_and(1)` is executed
- **THEN** it fails with category `type`

### Requirement: ORDER BY inside aggregate calls
An aggregate call SHALL accept `ORDER BY key [ASC | DESC] [NULLS FIRST |
NULLS LAST], ...` after its last argument, inside the parentheses. Keys are
expressions over the aggregate's input rows, as its arguments are, with the
default direction and NULL placement of the query's `ORDER BY` (`ASC`,
NULLs last). For `string_agg` the keys SHALL decide the order of the
concatenated values (rows with equal keys in an unspecified order); the
other built-in aggregates SHALL accept the clause and give the same result
as without it. With `DISTINCT`, every key SHALL be one of the call's
arguments; otherwise the call SHALL fail with category `binding` and a
message containing `DISTINCT` and `ORDER BY`. `ORDER BY` inside a call
SHALL fail with category `binding` for a call with `OVER`, for an
extension aggregate and for a function that is not an aggregate.
PostgreSQL 18 and DuckDB 2.0.1 accept the clause on every aggregate
(tested); PostgreSQL also refuses it with `OVER` and requires the keys
among the arguments with `DISTINCT` (tested).

#### Scenario: Ordering the values of string_agg
- **WHEN** `SELECT string_agg(x, ',' ORDER BY x DESC), string_agg(x, ',' ORDER BY y NULLS FIRST, x) FROM (VALUES ('b', 2), ('a', NULL), ('c', 1)) AS t(x, y)` is executed
- **THEN** the row is `('c,b,a', 'a,c,b')`

#### Scenario: Ignored by aggregates that do not depend on order
- **WHEN** `SELECT sum(x ORDER BY x DESC), count(*), max(x ORDER BY x) FROM (VALUES (1), (2), (3)) AS t(x)` is executed
- **THEN** the row is `(6, 3, 3)`

#### Scenario: Invalid ORDER BY inside a call
- **WHEN** `SELECT string_agg(DISTINCT x, ',' ORDER BY y) FROM (VALUES ('a', 1)) AS t(x, y)`, `SELECT string_agg(x, ',' ORDER BY x) OVER () FROM (VALUES ('a')) AS t(x)` or `SELECT upper(x ORDER BY x) FROM (VALUES ('a')) AS t(x)` is executed
- **THEN** each fails with category `binding`
- **WHEN** `SELECT string_agg(DISTINCT x, ',' ORDER BY x) FROM (VALUES ('b'), ('a'), ('b')) AS t(x)` is executed
- **THEN** the row is `('a,b')`

### Requirement: string_agg
`string_agg(value, separator)` SHALL return the non-NULL values of `value`
in one `VARCHAR`, with `separator` between consecutive values; NULL when
there is none. A value of a type other than `VARCHAR` SHALL be written as
its text, as `CAST(value AS VARCHAR)` writes it; a list value SHALL fail
with category `type`. The separator SHALL be a constant `VARCHAR` (a
quoted literal adapts); a separator that is not constant SHALL fail with
category `binding`; a NULL separator SHALL concatenate the values without
one. A result longer than 1 GiB SHALL fail with category `execution`.
Without `ORDER BY` inside the call, the order of the values is
unspecified, except over a window, where the values come in the window's
order. It SHALL work with `DISTINCT`, `FILTER` and as a window aggregate
over any frame. PostgreSQL 18 accepts only text values and takes a
separator per row; DuckDB 2.0.1 converts values to text, requires a
constant separator and returns NULL for a NULL one (tested).

#### Scenario: Concatenating per group
- **WHEN** `SELECT g, string_agg(x, ', ' ORDER BY x) FROM (VALUES (1, 'b'), (1, 'a'), (1, NULL), (2, 'c'), (3, NULL)) AS t(g, x) GROUP BY g ORDER BY g` is executed
- **THEN** the rows are `(1, 'a, b')`, `(2, 'c')`, `(3, NULL)` in that order

#### Scenario: Values of other types and a NULL separator
- **WHEN** `SELECT string_agg(n, '-' ORDER BY n), string_agg(d, ' ' ORDER BY d), string_agg(CAST(n AS VARCHAR), NULL ORDER BY n) FROM (VALUES (2, DATE '2024-01-02'), (1, DATE '2024-01-01')) AS t(n, d)` is executed
- **THEN** the row is `('1-2', '2024-01-01 2024-01-02', '12')`

#### Scenario: As a window aggregate
- **WHEN** `SELECT x, string_agg(x, ',') OVER (ORDER BY x), string_agg(x, ',') OVER (ORDER BY x ROWS BETWEEN 1 PRECEDING AND CURRENT ROW) FROM (VALUES ('a'), ('b'), ('c')) AS t(x) ORDER BY x` is executed
- **THEN** the rows are `('a', 'a', 'a')`, `('b', 'a,b', 'a,b')`, `('c', 'a,b,c', 'b,c')` in that order

#### Scenario: Invalid string_agg calls
- **WHEN** `SELECT string_agg(x, y) FROM (VALUES ('a', ',')) AS t(x, y)` is executed
- **THEN** it fails with category `binding` and a message containing `separator`
- **WHEN** `SELECT string_agg(x) FROM (VALUES ('a')) AS t(x)` is executed
- **THEN** it fails with category `binding`

### Requirement: Percentiles and median
`percentile_cont(f) WITHIN GROUP (ORDER BY x)` SHALL return the value at
fraction `f` of the non-NULL values of `x` in that order, interpolating
linearly between the two nearest values: with `n` values `v[0..n-1]` and
`p = f × (n - 1)`, it is `v[floor(p)] + (p - floor(p)) × (v[ceil(p)] -
v[floor(p)])`. `x` SHALL be numeric and the result `DOUBLE`.
`percentile_disc(f) WITHIN GROUP (ORDER BY x)` SHALL return the first
value whose position `k` (counted from 1) satisfies `k ≥ f × n` (the first
value for `f = 0`); `x` MAY be of any type that `ORDER BY` accepts, and
the result has `x`'s type. `DESC` in `WITHIN GROUP` SHALL order the values
descending, so `f` counts from the largest value. `median(x)` SHALL be
`percentile_cont(0.5) WITHIN GROUP (ORDER BY x)`.

`f` SHALL be a constant numeric expression; one that is not constant
SHALL fail with category `binding`. A NULL `f` SHALL give NULL, and an `f`
outside 0 to 1 SHALL fail with category `execution` and a message
containing `between 0 and 1`. Without values the result SHALL be NULL. A
non-numeric `x` of `percentile_cont` or `median` SHALL fail with category
`type`. `WITHIN GROUP` SHALL take exactly one key, SHALL be refused
(`binding`) on any function but `percentile_cont` and `percentile_disc`,
and those two SHALL require it (`binding`). These functions SHALL work
with `FILTER`; with `OVER` they SHALL fail with category `binding`.
PostgreSQL 18 and DuckDB 2.0.1 give the same results (tested); DuckDB
also interpolates dates and timestamps and allows `OVER`; PostgreSQL has
no `median`.

#### Scenario: Continuous and discrete percentiles
- **WHEN** `SELECT percentile_cont(0.5) WITHIN GROUP (ORDER BY x), percentile_disc(0.5) WITHIN GROUP (ORDER BY x), percentile_cont(0.25) WITHIN GROUP (ORDER BY x DESC), percentile_disc(0) WITHIN GROUP (ORDER BY x), percentile_cont(1) WITHIN GROUP (ORDER BY x), median(x) FROM (VALUES (1), (2), (3), (4), (NULL)) AS t(x)` is executed
- **THEN** the row is `(2.5, 2, 3.25, 1, 4.0, 2.5)`

#### Scenario: Per group, with strings and FILTER
- **WHEN** `SELECT g, median(x), percentile_disc(0.5) WITHIN GROUP (ORDER BY s), percentile_cont(0.5) WITHIN GROUP (ORDER BY x) FILTER (WHERE x > 1) FROM (VALUES (1, 1, 'b'), (1, 2, 'a'), (1, 4, 'c'), (2, 7, 'z')) AS t(g, x, s) GROUP BY g ORDER BY g` is executed
- **THEN** the rows are `(1, 2.0, 'b', 3.0)` and `(2, 7.0, 'z', 7.0)` in that order

#### Scenario: Fractions that are NULL or out of range
- **WHEN** `SELECT percentile_cont(NULL) WITHIN GROUP (ORDER BY x) FROM (VALUES (1)) AS t(x)` is executed
- **THEN** the row is `(NULL)`
- **WHEN** `SELECT percentile_cont(1.5) WITHIN GROUP (ORDER BY x) FROM (VALUES (1)) AS t(x)` is executed
- **THEN** it fails with category `execution` and a message containing `between 0 and 1`

#### Scenario: Invalid percentile calls
- **WHEN** `SELECT percentile_cont(x) WITHIN GROUP (ORDER BY x) FROM (VALUES (0.5)) AS t(x)`, `SELECT percentile_cont(0.5) FROM (VALUES (1)) AS t(x)`, `SELECT sum(x) WITHIN GROUP (ORDER BY x) FROM (VALUES (1)) AS t(x)` or `SELECT median(x) OVER () FROM (VALUES (1)) AS t(x)` is executed
- **THEN** each fails with category `binding`
- **WHEN** `SELECT median(s) FROM (VALUES ('a')) AS t(s)` is executed
- **THEN** it fails with category `type`

### Requirement: Date differences and ages
`date_diff(unit, start, end)` (also spelled `datediff`) SHALL return, as
`BIGINT`, how many boundaries of `unit` lie between `start` and `end`:
the difference of the two values' positions on the unit's scale, negative
when `end` is earlier. For `year`, `quarter`, `month`, `decade`, `century`
and `millennium` the position is the calendar's count of that unit (so
`DATE '2024-01-31'` and `DATE '2024-02-01'` are one month apart); for
`day`, `hour`, `minute`, `second`, `millisecond` and `microsecond` the
number of whole units since 1970-01-01 00:00:00 (rounded down); `week`
SHALL be the number of days divided by 7, rounded toward zero. `unit`
SHALL be a constant naming one of these units, singular or plural, case
ignored (category `binding` otherwise). `start` and `end` SHALL be
`DATE`, `TIMESTAMP` or `TIMESTAMP WITH TIME ZONE` values, combined into
one type (a `DATE` as its midnight; a `TIMESTAMP WITH TIME ZONE` as its
local time in the session's time zone); other types SHALL fail with
category `type`. This is DuckDB 2.0.1's definition (tested); PostgreSQL 18
has no `date_diff`.

`age(end, start)` SHALL return the `INTERVAL` from `start` to `end` in
years and months, days, and time: field by field differences (years,
months, days, hours, minutes, seconds, microseconds), with negative
fields borrowing from the next larger one, a day borrowing the length of
the month of the earlier value's month (of `start` when `end` is later).
When `end` is earlier, the result is the negated age from `end` to
`start`. `age(x)` SHALL be `age` from the current date's midnight in the
session's time zone. Arguments SHALL be `DATE`, `TIMESTAMP` or `TIMESTAMP
WITH TIME ZONE` (local times in the session's zone). This is PostgreSQL
18's definition (tested); DuckDB 2.0.1 gives the same results (tested).

`date_add(x, i)` SHALL be the same as `x + i` (see "Date and time
arithmetic"), as in DuckDB.

#### Scenario: Boundaries between two values
- **WHEN** `SELECT date_diff('month', DATE '2024-01-31', DATE '2024-02-01'), datediff('day', TIMESTAMP '2024-01-01 23:00', TIMESTAMP '2024-01-02 01:00'), date_diff('YEARS', DATE '2024-12-31', DATE '2023-01-01'), date_diff('week', DATE '2024-01-01', DATE '2024-01-15'), date_diff('week', DATE '2024-01-06', DATE '2024-01-08'), date_diff('hour', TIMESTAMP '2024-01-01 10:59', TIMESTAMP '2024-01-01 11:00'), date_diff('quarter', DATE '2024-03-31', TIMESTAMP '2024-04-01 12:00'), date_diff('second', TIMESTAMP '2024-01-01 00:00:00.9', TIMESTAMP '2024-01-01 00:00:01.1')` is executed
- **THEN** the row is `(1, 1, -1, 2, 0, 1, 1, 1)`

#### Scenario: Invalid date_diff calls
- **WHEN** `SELECT date_diff('dow', DATE '2024-01-01', DATE '2024-01-02')`, `SELECT date_diff(u, DATE '2024-01-01', DATE '2024-01-02') FROM (VALUES ('day')) AS t(u)` or `SELECT date_diff('day', TIME '10:00', TIME '11:00')` is executed
- **THEN** the first two fail with category `binding` and the last with category `type`

#### Scenario: Ages
- **WHEN** `SELECT age(TIMESTAMP '2024-03-31 10:00', TIMESTAMP '2023-01-31 12:00'), age(DATE '2024-02-29', DATE '2024-01-31'), age(TIMESTAMP '2023-01-01', TIMESTAMP '2024-03-15'), age(CAST(NULL AS DATE), DATE '2024-01-01')` is executed
- **THEN** the row is `(1 year 1 month 30 days 22:00:00, 29 days, -1 year -2 months -14 days, NULL)`

#### Scenario: Age from today and date_add
- **WHEN** `SELECT age(current_date) = INTERVAL '0 days', age(current_date - 1) = INTERVAL '1 day', date_add(DATE '2024-01-31', INTERVAL '1 month')` is executed
- **THEN** the row is `(true, true, 2024-02-29 00:00:00)`

### Requirement: Days and month names
`last_day(x)` SHALL return the last day of `x`'s month as a `DATE`;
`dayname(x)` and `monthname(x)` SHALL return the English name of `x`'s
day of the week (`'Monday'` ... `'Sunday'`) and month (`'January'` ...
`'December'`) as `VARCHAR`. `x` SHALL be a `DATE`, a `TIMESTAMP` or a
`TIMESTAMP WITH TIME ZONE` (its local date in the session's time zone);
other types SHALL fail with category `type`. A NULL argument SHALL give
NULL. DuckDB 2.0.1 has these functions (tested); PostgreSQL 18 has none of
them.

#### Scenario: Month ends and names
- **WHEN** `SELECT last_day(DATE '2024-02-10'), last_day(TIMESTAMP '2023-02-10 12:00'), last_day(DATE '2024-12-31'), dayname(DATE '2024-01-01'), monthname(TIMESTAMP '2024-09-30 23:59'), dayname(NULL)` is executed
- **THEN** the row is `(2024-02-29, 2023-02-28, 2024-12-31, 'Monday', 'September', NULL)`

#### Scenario: Names of a time zone's local date
- **WHEN** `SET TIME ZONE 'Europe/Berlin'` and then `SELECT dayname(TIMESTAMPTZ '2024-01-07 23:30:00+00')` are executed
- **THEN** the row is `('Monday')`

#### Scenario: Not a date
- **WHEN** `SELECT last_day(TIME '10:00')` or `SELECT monthname(1)` is executed
- **THEN** each fails with category `type`

### Requirement: Epoch conversions and interval construction
`epoch(x)` SHALL be `date_part('epoch', x)`. `to_timestamp(s)` SHALL
return the `TIMESTAMP WITH TIME ZONE` `s` seconds after 1970-01-01
00:00:00 UTC; `s` SHALL be numeric (rounded to microseconds), and a result
outside the years 1 to 9999 SHALL fail with category `execution`.
`make_interval(years, months, weeks, days, hours, mins, secs)` SHALL
return the `INTERVAL` of `years × 12 + months` months, `weeks × 7 + days`
days and `hours`, `mins` and `secs` as its time; every argument SHALL be
optional from the right (0 when left out), the first six integers and
`secs` numeric (rounded to microseconds). A part that does not fit SHALL
fail with category `execution`. These follow PostgreSQL 18 (tested), whose
`make_interval` also takes named arguments, which are not supported. A
NULL argument SHALL give NULL.

#### Scenario: Epochs both ways
- **WHEN** `SELECT epoch(TIMESTAMP '2024-01-01 00:00:01.5'), to_timestamp(1700000000.5), to_timestamp(0) = TIMESTAMPTZ '1970-01-01 00:00:00+00', typeof(to_timestamp(1))` is executed with the session's time zone UTC
- **THEN** the row is `(1704067201.500000, 2023-11-14 22:13:20.5+00, true, 'TIMESTAMP WITH TIME ZONE')`

#### Scenario: Out of range
- **WHEN** `SELECT to_timestamp(1e15)` is executed
- **THEN** it fails with category `execution`

#### Scenario: Building intervals
- **WHEN** `SELECT make_interval(1, 2, 3, 4, 5, 6, 7.5), make_interval(0, 0, 0, 10), make_interval(), make_interval(1, NULL)` is executed
- **THEN** the row is `(1 year 2 months 25 days 05:06:07.5, 10 days, 00:00:00, NULL)`
- **WHEN** `SELECT make_interval(300000000)` is executed
- **THEN** it fails with category `execution`

### Requirement: Regular expression matching
`s ~ p` SHALL be true when the regular expression `p` matches somewhere
in `s`; `s ~* p` the same ignoring case; `s !~ p` and `s !~* p` their
negations. `regexp_like(s, p [, flags])` SHALL be the same as `s ~ p`
with the given flags. The operators SHALL bind like `||` (tighter than
`LIKE` and comparisons, looser than `+` and `-`). Arguments SHALL be
`VARCHAR` (quoted literals adapt; other types fail with category `type`),
and a NULL argument SHALL give NULL.

Patterns SHALL use this syntax: literal characters; `.` for any
character; bracket expressions `[...]` with ranges, `^` for negation and
the classes `[:alpha:]`, `[:digit:]`, `[:alnum:]`, `[:upper:]`,
`[:lower:]`, `[:space:]`, `[:punct:]`, `[:xdigit:]`, `[:word:]`,
`[:blank:]`, `[:cntrl:]`, `[:print:]`, `[:graph:]`; the escapes `\d`,
`\D`, `\w`, `\W`, `\s`, `\S` (ASCII digits, word characters and white
space), `\b` and `\B` (word boundary and its negation), `\n`, `\t`, `\r`,
`\f`, `\v`, `\xhh`, and a backslash before punctuation for that
character; `^` and `$`; groups `(...)` and non-capturing groups
`(?:...)`; alternation `|`; quantifiers `*`, `+`, `?`, `{n}`, `{n,}` and
`{n,m}` (counts up to 1000), each with a lazy form followed by `?`. A `{`
that does not start a count SHALL be a literal. Among the matches
starting at the leftmost position, the one chosen SHALL be the first
by preference: alternatives from left to right, greedy quantifiers
longest, lazy ones shortest (RE2's and DuckDB's rule; PostgreSQL
prefers the longest match).

`flags` SHALL be a string of letters, a later one overriding an earlier
one: `i` ignores case (Unicode simple case mapping), `c` respects case,
`n` or `m` make matching newline-sensitive (`.` and negated brackets do
not match a newline; `^` and `$` also match after and before one), `s`
(the default) is not newline-sensitive (`.` matches a newline; `^` and
`$` match only at the start and end of `s`), `g` replaces every match and
is allowed only in `regexp_replace`.

An invalid pattern SHALL fail with category `execution` and a message
starting "invalid regular expression:", also when the pattern is a
constant. Backreferences (`\1` to `\9`) in a pattern SHALL fail this way
with a hint that they are not supported. An unknown flag, or `g` where it
is not allowed, SHALL fail with category `execution`.

#### Scenario: Operators and regexp_like
- **WHEN** `SELECT 'abc' ~ 'b', 'abc' ~* 'B', 'abc' !~ 'b', 'abc' !~* 'X', regexp_like('abc', '^a'), regexp_like('ABC', 'b', 'i'), NULL ~ 'a'` is run
- **THEN** the row is `true, true, false, true, true, true, NULL`

#### Scenario: Syntax
- **WHEN** `SELECT 'AB-1234' ~ '^[A-Z]{2}-\d{4}$', 'ab' ~ '[[:alpha:]]+', 'a.b' ~ 'a\.b', 'axb' ~ 'a\.b', 'cat dog' ~ '\bdog', 'catdog' ~ '\bdog', 'a{b' ~ 'a{b', 'color' ~ 'colou?r', 'xyz' ~ '^(?:x|y)+z$'` is run
- **THEN** the row is `true, true, true, false, true, false, true, true, true`

#### Scenario: Flags and newlines
- **WHEN** `SELECT 'a' || chr(10) || 'b' ~ 'a.b', regexp_like('a' || chr(10) || 'b', 'a.b', 'n'), regexp_like('x' || chr(10) || 'b', '^b', 'n'), 'x' || chr(10) || 'b' ~ '^b', regexp_like('ÄB', 'äb', 'i'), regexp_like('AB', 'ab', 'ic')` is run
- **THEN** the row is `true, false, true, false, true, false`

#### Scenario: Invalid patterns and flags
- **WHEN** `SELECT 'x' ~ '(a'` is run
- **THEN** it fails with category `execution` and a message containing "invalid regular expression: missing )"
- **WHEN** `SELECT 'aa' ~ '(a)\1'` is run
- **THEN** it fails with category `execution` and a message containing "backreferences"
- **WHEN** `SELECT regexp_like('a', 'a', 'z')` is run
- **THEN** it fails with category `execution` and a message containing "invalid regular expression option"
- **WHEN** `SELECT regexp_like('a', 'a', 'g')` is run
- **THEN** it fails with category `execution` and a message containing "does not support the global option"

### Requirement: Regular expression replacement and extraction
`regexp_replace(s, p, replacement [, flags])` SHALL replace the first
match of `p` in `s`, or with flag `g` every non-overlapping match, by
`replacement`, in which `\0` and `\&` SHALL stand for the whole match,
`\1` to `\9` for a group (empty when the group took no part), `\\` for a
backslash, and a backslash before anything else SHALL stay as written.
After an empty match, the next match SHALL be searched one character
later.

`regexp_count(s, p [, start [, flags]])` SHALL return, as `BIGINT`, the
number of non-overlapping matches at or after character `start`
(default 1), counted as `g` replaces them. `regexp_substr(s, p [, start
[, n [, flags [, group]]]])` SHALL return the `n`-th (default 1)
non-overlapping match at or after character `start` (default 1), or its
group `group` (default 0, the whole match); NULL when there is no such
match or the group does not exist or took no part.
`regexp_extract(s, p [, group [, flags]])` SHALL be `regexp_substr(s,
p, 1, 1, flags, group)`. `start` or `n` below 1 and a negative `group`
SHALL fail with category `execution`. Positions count characters from 1.
A NULL argument SHALL give NULL.

#### Scenario: Replacing
- **WHEN** `SELECT regexp_replace('banana', 'a', 'o'), regexp_replace('banana', 'a', 'o', 'g'), regexp_replace('Hello World', '(\w+) (\w+)', '\2 \1'), regexp_replace('abc', 'b', '[\0|\&]'), regexp_replace('abc', '', '-', 'g'), regexp_replace('ABC', 'b', 'x', 'i'), regexp_replace('a1b22', '\d+', '#', 'g')` is run
- **THEN** the row is `bonana, bonono, World Hello, a[b|b]c, -a-b-c-, AxC, a#b#`

#### Scenario: Extracting and counting
- **WHEN** `SELECT regexp_substr('banana', 'an.'), regexp_substr('banana', 'an', 1, 2), regexp_substr('banana', 'x'), regexp_extract('alice@example.com', '@(.+)$', 1), regexp_extract('abcd', 'a|ab'), regexp_count('banana', 'an'), regexp_count('aaaa', 'aa'), regexp_count('abc', '')` is run
- **THEN** the row is `ana, an, NULL, example.com, a, 2, 2, 4`

#### Scenario: Positions and groups
- **WHEN** `SELECT regexp_substr('banana', 'a', 3), regexp_count('banana', 'a', 3), regexp_substr('äbä', 'ä', 2), regexp_substr('ab', '(a)(x)?', 1, 1, '', 2), regexp_extract('ab', '(a)', 5)` is run
- **THEN** the row is `a, 2, ä, NULL, NULL`
- **WHEN** `SELECT regexp_substr('a', 'a', 0)` is run
- **THEN** it fails with category `execution`

### Requirement: SIMILAR TO
`s [NOT] SIMILAR TO p [ESCAPE e]` SHALL be true when the whole of `s`
matches the SQL pattern `p`, in which `%` matches any sequence of
characters, `_` any one character, `|`, `*`, `+`, `?`, `{m,n}`, `(...)`
and `[...]` have their regular-expression meaning, `.`, `^` and `$` are
literals, and the escape character (default `\`; `ESCAPE ''` for none)
makes the next character a literal. This is the SQL standard's and
PostgreSQL's definition (tested); DuckDB matches `p` as a regular
expression instead. An escape of more than one character SHALL fail with
category `execution`. A NULL operand SHALL give NULL. `SIMILAR TO` SHALL
bind like `LIKE`.

#### Scenario: Standard patterns
- **WHEN** `SELECT 'abc' SIMILAR TO 'a%', 'abc' SIMILAR TO 'b%', 'abc' SIMILAR TO '(a|b)*c', 'ab' SIMILAR TO 'a_', 'a.' SIMILAR TO 'a.', 'ax' SIMILAR TO 'a.', 'aXb' SIMILAR TO 'a[A-Z]b', 'abc' NOT SIMILAR TO 'a%', NULL SIMILAR TO 'a'` is run
- **THEN** the row is `true, false, true, true, true, false, true, false, NULL`

#### Scenario: Escapes
- **WHEN** `SELECT 'a%' SIMILAR TO 'a#%' ESCAPE '#', 'ab' SIMILAR TO 'a#%' ESCAPE '#', 'a%' SIMILAR TO 'a\%', 'a\b' SIMILAR TO 'a\b' ESCAPE ''` is run
- **THEN** the row is `true, false, true, true`
- **WHEN** `SELECT 'a' SIMILAR TO 'a' ESCAPE '##'` is run
- **THEN** it fails with category `execution`

### Requirement: Bounded regular expression matching time
Matching a regular expression SHALL take time proportional to the length
of the text times the size of the pattern, for every pattern. Patterns
that make backtracking matchers take exponential time (such as `(a+)+b`)
SHALL be no exception. A pattern whose compiled form exceeds the
engine's size limit SHALL fail with category `execution` and a message
containing "too large".

#### Scenario: No catastrophic backtracking
- **WHEN** `SELECT repeat('a', 100000) ~ '(a+)+b', repeat('a', 100000) ~ '(a|aa)*$'` is run
- **THEN** the row is `false, true`, returned without delay

#### Scenario: Too large
- **WHEN** `SELECT 'a' ~ '((a{1000}){1000}){1000}'` is run
- **THEN** it fails with category `execution` and a message containing "too large"

### Requirement: Boolean tests

The engine SHALL support the boolean tests `x IS TRUE`, `x IS NOT TRUE`,
`x IS FALSE`, `x IS NOT FALSE`, `x IS UNKNOWN` and `x IS NOT UNKNOWN`
(SQL feature F571), with the precedence of `IS [NOT] NULL`. Each SHALL have
type `BOOLEAN` and SHALL never be NULL: for `x` true, false and NULL the
results are

| test | true | false | NULL |
|---|---|---|---|
| `IS TRUE` | true | false | false |
| `IS NOT TRUE` | false | true | true |
| `IS FALSE` | false | true | false |
| `IS NOT FALSE` | true | false | true |
| `IS UNKNOWN` | false | false | true |
| `IS NOT UNKNOWN` | true | true | false |

The operand SHALL be `BOOLEAN`. A quoted literal or `NULL` SHALL take the
type `BOOLEAN`, as an operand of `AND` does (a quoted literal that is no
valid `BOOLEAN` fails with category `type`). An operand of any other type
SHALL fail with category `type` and a message naming the test and the
operand's type. `TRUE`, `FALSE` and `UNKNOWN` after `IS [NOT]` are no
expressions: `x IS (TRUE)` and `x IS 1` are syntax errors, as in
PostgreSQL.

#### Scenario: Truth table over true, false and NULL
- **WHEN** the query is `SELECT b IS TRUE, b IS NOT TRUE, b IS FALSE, b IS NOT FALSE, b IS UNKNOWN, b IS NOT UNKNOWN FROM (VALUES (true), (false), (NULL)) AS t(b)`
- **THEN** the rows are `true false false true false true`, `false true true false false true` and `false true false true true false`, in that order

#### Scenario: IS NOT TRUE keeps the rows a condition does not keep
- **WHEN** the query is `SELECT x FROM (VALUES (1), (2), (NULL)) AS t(x) WHERE x > 1 IS NOT TRUE ORDER BY x`
- **THEN** the rows are `1` and `NULL`

#### Scenario: Boolean tests bind tighter than NOT and looser than comparisons
- **WHEN** the query is `SELECT 1 = 1 IS TRUE, NOT false IS TRUE, 2 > NULL IS UNKNOWN`
- **THEN** the row is `true true true` (`(1 = 1) IS TRUE`, `NOT (false IS TRUE)`, `(2 > NULL) IS UNKNOWN`)

#### Scenario: NULL and quoted literals as operands
- **WHEN** the query is `SELECT NULL IS UNKNOWN, NULL IS NOT FALSE, 'true' IS TRUE, 'f' IS NOT FALSE`
- **THEN** the row is `true true true false`

#### Scenario: A quoted literal that is no BOOLEAN
- **WHEN** the query is `SELECT 'x' IS TRUE`
- **THEN** it fails with category `type` and a message containing `'x' is not a valid BOOLEAN`

#### Scenario: An operand of another type
- **WHEN** the query is `SELECT 1 IS TRUE`
- **THEN** it fails with category `type` and a message containing `IS TRUE needs a BOOLEAN operand, not BIGINT`
- **WHEN** the query is `SELECT 'x'::VARCHAR IS NOT UNKNOWN`
- **THEN** it fails with category `type` and a message containing `IS NOT UNKNOWN needs a BOOLEAN operand, not VARCHAR`

#### Scenario: The word after IS is no expression
- **WHEN** the query is `SELECT true IS (TRUE)`
- **THEN** it fails with category `syntax`

#### Scenario: Column names of boolean tests
- **WHEN** the query is `SELECT b IS NOT TRUE FROM (VALUES (true)) AS t(b)`
- **THEN** the result has one column named `b IS NOT TRUE` and the row `false`

### Requirement: List length functions
`len(l)`, `cardinality(l)` and `array_length(l)` SHALL return the number
of elements of the list `l` as `BIGINT`, NULL elements included; NULL for
a NULL list. `array_length(l, d)` SHALL return the same for `d = 1` and
NULL for any other dimension (PostgreSQL's dimension argument; PostgreSQL
gives NULL for an empty array, we give 0 as DuckDB does). An argument that
is not a list SHALL fail with category `type` and a message containing
the function's name.

#### Scenario: Lengths
- **WHEN** `SELECT len([1, NULL, 3]) AS a, cardinality([]) AS b, array_length([[1], [2]]) AS c, array_length([1, 2], 1) AS d, array_length([1, 2], 2) AS e, len(CAST(NULL AS INTEGER[])) AS f, typeof(len([1])) AS t` is executed
- **THEN** the row is `(3, 0, 2, 2, NULL, NULL, 'BIGINT')`

#### Scenario: Lengths of columns
- **WHEN** `SELECT n, len(i) AS a, len(nn[-1]) AS b FROM 'testdata/lists.parquet' ORDER BY n` is executed
- **THEN** the rows are `(1, 3, 2)`, `(2, 0, NULL)`, `(3, NULL, NULL)`, `(4, 2, 1)` in that order

#### Scenario: Length of a value that is no list
- **WHEN** `SELECT len(5)` is executed
- **THEN** an error with category `type` is returned and its message contains `len`

### Requirement: array_agg
The system SHALL provide the aggregate `array_agg(x [ORDER BY keys])` and
its alias `list(x [ORDER BY keys])`, which return, per group, the list of `x`'s values of the group's
rows, NULLs included, in the order of the `ORDER BY` keys (see "ORDER BY
inside aggregate calls"; ties in input order) or, without keys, in input
order; the type is `T[]` for `x` of type `T` (`NULL[]` for a NULL
literal). A group without rows SHALL give NULL. `DISTINCT` SHALL keep each
value once (with `ORDER BY` only when its keys are the argument itself),
`FILTER` SHALL apply, and `array_agg` SHALL be usable as a window function
over any frame. PostgreSQL and DuckDB keep NULLs and give NULL for no rows
in the same way.

#### Scenario: Collecting values
- **WHEN** `SELECT g, array_agg(x) AS a, array_agg(x ORDER BY x DESC) AS b, list(x ORDER BY x NULLS FIRST) AS c FROM (VALUES (1, 3), (1, NULL), (1, 1), (2, 5)) AS t(g, x) GROUP BY g ORDER BY g` is executed
- **THEN** the rows are `(1, '[3, NULL, 1]', '[3, 1, NULL]', '[NULL, 1, 3]')` and `(2, '[5]', '[5]', '[5]')` in that order

#### Scenario: No rows, DISTINCT and FILTER
- **WHEN** `SELECT array_agg(x) AS a FROM (VALUES (1)) AS t(x) WHERE x > 1`, `SELECT array_agg(DISTINCT x ORDER BY x) AS b, array_agg(x) FILTER (WHERE x > 1) AS c FROM (VALUES (2), (1), (2)) AS t(x)` and `SELECT typeof(array_agg(s)) AS t FROM 'testdata/lists.parquet'` are executed
- **THEN** the first returns `(NULL)`, the second `('[1, 2]', '[2, 2]')`, the third `('VARCHAR[][]')`

#### Scenario: array_agg as a window function
- **WHEN** `SELECT x, array_agg(x) OVER (ORDER BY x ROWS BETWEEN 1 PRECEDING AND CURRENT ROW) AS w, array_agg(x) OVER (ORDER BY x) AS r FROM (VALUES (1), (2), (3)) AS t(x) ORDER BY x` is executed
- **THEN** the rows are `(1, '[1]', '[1]')`, `(2, '[1, 2]', '[1, 2]')`, `(3, '[2, 3]', '[1, 2, 3]')` in that order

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

### Requirement: List functions
The system SHALL provide these scalar functions over lists (see the
`sql-types` spec, "List values"); names after `/` are aliases. Unless
stated otherwise a NULL list argument gives NULL, and element values
compare as in `ORDER BY` and `=` (NULL elements equal to each other where
noted).

- `list_concat(l1, l2, ...)` / `list_cat`, `array_cat`, `array_concat`:
  the elements of the lists in order; NULL arguments are skipped, and the
  result is NULL only when every argument is NULL. `l1 || l2` concatenates
  two lists too, but is NULL when either is NULL (PostgreSQL's `||` and
  DuckDB's agree on lists only in this strict form for `NULL` operands;
  DuckDB 2.0.1 tested). The lists' element types combine to their common
  type; lists with no common element type fail with category `type`.
- `list_append(l, x)` / `array_append`, `array_push_back`, and
  `list_prepend(x, l)` / `array_prepend`, `array_push_front`: `l` with `x`
  added at the end or the front; `x` may be NULL; a NULL list is an empty
  one (`list_append(NULL, 1)` is `[1]`, as in PostgreSQL and DuckDB).
- `list_contains(l, x)` / `array_contains`, `list_has`: whether a non-NULL
  element equals `x`; NULL when `x` is NULL.
- `list_position(l, x)` / `array_position`, `list_indexof`: the 1-based
  position of the first element not distinct from `x` (a NULL `x` finds a
  NULL element, as in DuckDB and PostgreSQL's `array_position`), NULL when
  there is none.
- `list_has_any(l1, l2)` / `array_has_any` and `list_has_all(l1, l2)` /
  `array_has_all`: whether some, or every, non-NULL element of `l2` is an
  element of `l1` (`list_has_all(l, [])` is `true`); NULL when either list
  is NULL.
- `list_distinct(l)` / `array_distinct`: the distinct non-NULL elements,
  in the order of their first occurrence (DuckDB 2.0.1 drops NULLs too,
  in no promised order); `list_unique(l)` / `array_unique`: their number.
- `list_sort(l [, order [, nulls]])` / `array_sort`, and
  `list_reverse_sort(l [, nulls])` / `array_reverse_sort`: the elements
  sorted; `order` is `'ASC'` (the default) or `'DESC'`, `nulls` is
  `'NULLS FIRST'` or `'NULLS LAST'`, both case-insensitive string
  literals; anything else fails with category `binding`. Without `nulls`,
  NULLs sort as `ORDER BY` puts them: last ascending, first descending
  (DuckDB 2.0.1 puts them last in both).
- `list_reverse(l)` / `array_reverse`: the elements in reverse order.
- `flatten(l)`: the elements of a list of lists, concatenated; NULL inner
  lists are skipped. A list that is not a list of lists fails with
  category `type`.
- `array_to_string(l, sep [, null_text])` / `list_to_string`: the
  elements' value text joined by `sep`; NULL elements are skipped, or
  written as `null_text` when it is given (PostgreSQL); NULL when `l` or
  `sep` is NULL.
- `string_to_array(s, sep)` / `string_split`, `str_split`: the parts of
  `s` between occurrences of `sep`, as a `VARCHAR[]`
  (`string_to_array('', ',')` is `['']`, as in DuckDB); an empty `sep`
  splits `s` into its characters; NULL when `s` or `sep` is NULL.
- `list_sum(l)`, `list_avg(l)`, `list_min(l)`, `list_max(l)`,
  `list_count(l)`: the aggregate `sum`, `avg`, `min`, `max`, `count` over
  the elements, with the aggregate's result type and NULL handling
  (`list_sum([])` is NULL, `list_count([])` is 0, `list_count` counts the
  non-NULL elements); `list_sum` and `list_avg` need a list of numbers,
  else they fail with category `type`.

Every function SHALL fail with category `type` when an argument that must
be a list is not one, and with category `binding` for a wrong number of
arguments. Lambdas (`list_transform`, `list_filter`) are not provided.

#### Scenario: Concatenating lists
- **WHEN** `SELECT [1, 2] || [3] AS a, list_concat([1], NULL, [2]) AS b, list_concat(NULL::INT[], NULL) AS c, list_append([1], 2) AS d, list_append(NULL::INT[], 2) AS e, list_prepend(0, [1]) AS f, array_cat([1], [2.5]) AS g` is executed
- **THEN** the row is `([1, 2, 3], [1, 2], NULL, [1, 2], [2], [0, 1], [1.0, 2.5])`

#### Scenario: Lists that do not combine
- **WHEN** `SELECT list_concat([1], ['a'])` and `SELECT list_append([1], 'x')` are executed
- **THEN** both fail with category `type`

#### Scenario: Searching a list
- **WHEN** `SELECT list_contains([1, NULL, 3], 3) AS a, list_contains([1], NULL) AS b, list_has([1], 2) AS c, list_position([1, NULL], NULL) AS d, list_position([1], 5) AS e, array_position(['a', 'b'], 'b') AS f, list_has_any([1, 2], [2, 9]) AS g, list_has_all([1, 2], [2, 9]) AS h, list_has_all([1], []) AS i` is executed
- **THEN** the row is `(true, NULL, false, 2, NULL, 2, true, false, true)`

#### Scenario: Distinct elements
- **WHEN** `SELECT list_distinct([3, 1, 3, NULL, 1]) AS a, list_unique([1, 1, NULL, 2]) AS b, list_distinct(['b', 'a', 'b']) AS c` is executed
- **THEN** the row is `([3, 1], 2, ['b', 'a'])`

#### Scenario: Sorting and reversing
- **WHEN** `SELECT list_sort([3, NULL, 1]) AS a, list_sort([3, NULL, 1], 'desc') AS b, list_sort([3, NULL, 1], 'ASC', 'NULLS FIRST') AS c, list_reverse_sort([3, NULL, 1], 'nulls last') AS d, list_reverse([1, 2, 3]) AS e` is executed
- **THEN** the row is `([1, 3, NULL], [NULL, 3, 1], [NULL, 1, 3], [3, 1, NULL], [3, 2, 1])`

#### Scenario: Wrong sort order
- **WHEN** `SELECT list_sort([1], 'up')` and `SELECT list_sort([1], x) FROM (VALUES ('asc')) AS t(x)` are executed
- **THEN** both fail with category `binding`

#### Scenario: Flattening
- **WHEN** `SELECT flatten([[1], [2, 3], NULL, []]) AS a` and then `SELECT flatten([1])` are executed
- **THEN** the first returns `([1, 2, 3])` and the second fails with category `type`

#### Scenario: Lists and strings
- **WHEN** `SELECT array_to_string([1, NULL, 3], '-') AS a, array_to_string([1, NULL, 3], '-', 'x') AS b, list_to_string(['a'], NULL) AS c, string_to_array('a,b,,c', ',') AS d, string_split('', ',') AS e, str_split('héj', '') AS f` is executed
- **THEN** the row is `('1-3', '1-x-3', NULL, ['a', 'b', '', 'c'], [''], ['h', 'é', 'j'])`

#### Scenario: List aggregates
- **WHEN** `SELECT id, list_sum(l), list_avg(l), list_min(l), list_max(l), list_count(l) FROM (VALUES (1, [1, 2, 2]), (2, NULL), (3, []), (4, [NULL, 5])) AS t(id, l) ORDER BY id` is executed
- **THEN** the rows are `(1, 5, 1.6666666666666667, 1, 2, 3)`, `(2, NULL, NULL, NULL, NULL, NULL)`, `(3, NULL, NULL, NULL, NULL, 0)` and `(4, 5, 5.0, 5, 5, 1)`

#### Scenario: List aggregates of other types
- **WHEN** `SELECT list_sum([1.5, 2.25]) AS a, list_max(['b', 'a']) AS b, list_min([[2], [1, 3]]) AS c, typeof(list_avg([1])) AS d` and then `SELECT list_sum(['a'])` are executed
- **THEN** the row is `(3.75, 'b', [1, 3], 'DOUBLE')`, and the second fails with category `type`

#### Scenario: List functions over rows
- **WHEN** `SELECT id, list_distinct(l) AS d, array_to_string(l, ', ') AS s FROM (VALUES (1, [1, 2, 2]), (2, NULL), (3, [])) AS t(id, l) ORDER BY id` is executed
- **THEN** the rows are `(1, [1, 2], '1, 2, 2')`, `(2, NULL, NULL)` and `(3, [], '')`

#### Scenario: Not a list
- **WHEN** `SELECT list_contains(1, 1)` and `SELECT list_reverse('abc')` are executed
- **THEN** both fail with category `type`

### Requirement: Parallel execution
A query SHALL use up to as many threads as the session's setting
`threads` says (see the `sql-admin` spec, "Threads setting") to read
Parquet files and tables, to filter and project their rows (also through
derived tables, CTEs and views between the source and the query level
that reads them), for grouped aggregation, for joins: building a
join's hash table from its right input and probing it with the rows of
its left input, also through several joins in a row, for `DISTINCT` and
`DISTINCT ON` without `ORDER BY`, for the operands of `UNION`,
`INTERSECT` and `EXCEPT`, and for `DISTINCT` aggregates of `count`,
`sum`, `avg`, `min`, `max`, `bool_and`, `bool_or` and the variances and
standard deviations, for sorts (`ORDER BY`, with and without `LIMIT`)
and for window functions: sorting each window's rows and computing its
partitions. Its results SHALL NOT depend on the number of threads:

- Without `ORDER BY`, rows SHALL come in the same order as with one
  thread: the order of the source (files in order, row groups in order;
  a table's rows in their order), filtered and projected. `LIMIT` and
  `OFFSET` without `ORDER BY` SHALL return the same rows.
- A join that does not spill to temporary files SHALL return its rows in
  the same order as with one thread: in the order of its left input,
  each left row's matches in the order of the right input, the unmatched
  right rows of a `RIGHT` or `FULL` join after all other rows, in the
  order of the right input. The rows of a join that spills (see the
  `memory-management` spec) SHALL come in an unspecified order, as with
  one thread.
- Grouped aggregation without `ORDER BY` SHALL return its groups in the
  order in which each group's first row appears in the source, unless the
  aggregation spills to temporary files (see the `memory-management`
  spec), when the order of groups is unspecified as with one thread.
- `DISTINCT` and `DISTINCT ON` without `ORDER BY` SHALL keep the first
  row of each group and return the rows in the same order as with one
  thread, also under `LIMIT`; set operations SHALL return their rows in
  the same order as with one thread: `UNION` the left operand's rows,
  then the right one's, `INTERSECT` and `EXCEPT` in the order of the
  left operand, unless they spill to temporary files (see the
  `memory-management` spec).
- `ORDER BY` SHALL return rows that are equal in every sort key in the
  same order as with one thread, also when the sort spills to temporary
  files (see the `memory-management` spec), unless they come from a join
  that spills, whose order is unspecified; `LIMIT` and `OFFSET` after
  `ORDER BY` SHALL return the same rows.
- Window functions SHALL return the same results as with one thread,
  also for rows equal in every `PARTITION BY` and `ORDER BY` key of the
  window (`row_number`, `lag`, `first_value`, `ROWS` frames over such
  peers), and without `ORDER BY` the rows SHALL come in the same order
  as with one thread, unless the window spills to temporary files (see
  the `memory-management` spec).
- Aggregate results SHALL be the same, except that `sum`, `avg` and the
  variances and standard deviations of `REAL` and `DOUBLE` values may
  differ in their last digits, since floating-point addition depends on
  its order.
- When rows in several parts of the source would fail, the error SHALL be
  the one a single thread reports: that of the first failing row in source
  order, with its category and message. When window functions fail in
  several partitions, the error SHALL be the one a single thread
  reports: that of the first failing call of the select list, in its
  first failing partition.

In the join scenarios of this requirement, `t` is the table of "Rows
keep their order", `d` is `CREATE TABLE d AS SELECT generate_series AS
k, 'v' || generate_series AS name FROM generate_series(1, 1000)`, `m` is
`CREATE TABLE m AS SELECT generate_series % 3 AS k, generate_series AS
seq FROM generate_series(1, 9000)`, `e` is `CREATE TABLE e AS SELECT
generate_series * 2 AS k FROM generate_series(100000, 200000)` and `n`
is `CREATE TABLE n AS SELECT CASE WHEN generate_series % 2 = 0 THEN NULL
ELSE generate_series END AS k FROM generate_series(1, 10000)`.

#### Scenario: Rows keep their order
- **WHEN** `CREATE TABLE t AS SELECT generate_series AS x FROM generate_series(1, 300000)` is executed, then for `threads` 1 and 4, `SET threads = <n>` and `SELECT x FROM t WHERE x % 50000 = 7` and `SELECT x FROM t WHERE x % 3 = 0 LIMIT 3 OFFSET 50000`
- **THEN** at both values the first query returns `7`, `50007`, `100007`, `150007`, `200007`, `250007` in this order, and the second `150003`, `150006`, `150009`

#### Scenario: Groups in order of first appearance
- **WHEN** the table `t` of "Rows keep their order" exists, and for `threads` 1 and 4, `SET threads = <n>` and `SELECT x % 5 AS k, count(*), sum(x), min(x), max(x) FROM t GROUP BY k` are executed
- **THEN** at both values the rows are `(1, 60000, 8999910000, 1, 299996)`, `(2, 60000, 8999970000, 2, 299997)`, `(3, 60000, 9000030000, 3, 299998)`, `(4, 60000, 9000090000, 4, 299999)`, `(0, 60000, 9000150000, 5, 300000)` in this order

#### Scenario: Aggregates over a whole table
- **WHEN** the table `t` of "Rows keep their order" exists, `SET threads = 4` and `SELECT count(*), count(DISTINCT x % 7), sum(x), string_agg(CAST(x AS VARCHAR), ',') FILTER (WHERE x <= 3 OR x > 299998) FROM t` are executed
- **THEN** the row is `(300000, 7, 45000150000, '1,2,3,299999,300000')`

#### Scenario: Parallel reads of Parquet files
- **WHEN** `SET threads = 4` and `SELECT count(*), sum(n), count(s) FROM 'testdata/many_rows.parquet'` and `SELECT n FROM 'testdata/many_rows.parquet' WHERE n % 1000 = 999` are executed (two row groups)
- **THEN** the first returns `(5000, 12497500, 4285)`, the second `999`, `1999`, `2999`, `3999`, `4999` in this order

#### Scenario: Through views and derived tables
- **WHEN** the table `t` of "Rows keep their order" exists, `SET threads = 4`, `CREATE VIEW v AS SELECT x, x % 10 AS d FROM t WHERE x > 100` and `SELECT d, count(*) FROM (SELECT d FROM v WHERE d < 3) AS s GROUP BY d` are executed
- **THEN** the rows are `(1, 29990)`, `(2, 29990)`, `(0, 29990)` in this order

#### Scenario: The error of the first failing row
- **WHEN** `SET threads = 4` and `SELECT CASE WHEN n < 3000 THEN 1 / (n - 5) ELSE CAST(s AS INTEGER) END FROM 'testdata/many_rows.parquet'` are executed, where the first row group (`n` below 3000) divides by zero at `n = 5` and the second fails to cast `s`
- **THEN** the query fails with category `execution` and a message containing `division by zero`, as with one thread

#### Scenario: Floating-point sums
- **WHEN** the table `t` of "Rows keep their order" exists, and for `threads` 1 and 4, `SET threads = <n>` and `SELECT round(sum(x / 7.0::DOUBLE), 3), round(avg(x * 0.5::DOUBLE), 3) FROM t` are executed
- **THEN** at both values the row is `(6428592857.143, 75000.25)`

#### Scenario: Spilling aggregation on several threads
- **WHEN** `CREATE TABLE u AS SELECT generate_series AS x FROM generate_series(1, 200000)`, `SET GLOBAL memory_limit = '24MiB'`, `SET threads = 4` and `SELECT count(*), sum(c), min(c), max(c) FROM (SELECT x, count(*) AS c FROM u GROUP BY x) AS g` are executed
- **THEN** the row is `(200000, 200000, 1, 1)`

#### Scenario: Joins keep their order
- **WHEN** for `threads` 1 and 4, `SET threads = <n>`, `SELECT t.x, d.name FROM t JOIN d ON t.x % 1000 = d.k WHERE t.x % 37000 = 1` and `SELECT t.x FROM t JOIN d ON t.x % 1000 = d.k LIMIT 3 OFFSET 100000` are executed
- **THEN** at both values the first query returns `(1, 'v1')`, `(37001, 'v1')`, `(74001, 'v1')`, `(111001, 'v1')`, `(148001, 'v1')`, `(185001, 'v1')`, `(222001, 'v1')`, `(259001, 'v1')`, `(296001, 'v1')` in this order, and the second `100101`, `100102`, `100103`

#### Scenario: Matches in the order of the right input
- **WHEN** for `threads` 1 and 4, `SET threads = <n>` and `SELECT x, string_agg(CAST(seq AS VARCHAR), ',') FILTER (WHERE seq < 20) FROM t JOIN m ON t.x = m.k GROUP BY x` are executed
- **THEN** at both values the rows are `(1, '1,4,7,10,13,16,19')` and `(2, '2,5,8,11,14,17')` in this order

#### Scenario: Several joins with aggregation
- **WHEN** for `threads` 1 and 4, `SET threads = <n>` and `SELECT d.k % 3 AS g, count(*), sum(t.x), sum(m.seq) FROM t JOIN d ON t.x % 1000 = d.k JOIN m ON d.k = m.k GROUP BY g` are executed
- **THEN** at both values the rows are `(1, 900000, 134550900000, 4049550000)` and `(2, 900000, 134551800000, 4050450000)` in this order

#### Scenario: Outer joins and NULL keys
- **WHEN** `SET threads = 4` and `SELECT count(*), count(e.k), count(t.x) FROM t FULL JOIN e ON t.x = e.k`, `SELECT count(*), count(e.k) FROM t LEFT JOIN e ON t.x = e.k`, `SELECT count(*), count(t.x) FROM t RIGHT JOIN e ON t.x = e.k`, `SELECT count(*), count(n.k) FROM t LEFT JOIN n ON t.x = n.k` and `SELECT count(*), count(n.k), count(t.x) FROM t FULL JOIN n ON t.x = n.k` are executed
- **THEN** the results are `(350000, 100001, 300000)`, `(300000, 50001)`, `(100001, 50001)`, `(300000, 5000)` and `(305000, 5000, 300000)`

#### Scenario: Unmatched right rows come last
- **WHEN** for `threads` 1 and 4, `SET threads = <n>` and `SELECT t.x, e.k FROM t RIGHT JOIN e ON t.x = e.k WHERE t.x IS NULL LIMIT 3` are executed
- **THEN** at both values the rows are `(NULL, 300002)`, `(NULL, 300004)`, `(NULL, 300006)` in this order

#### Scenario: An empty right input
- **WHEN** `SET threads = 4` and `SELECT count(*) FROM t JOIN (SELECT k FROM d WHERE k < 0) AS z ON t.x = z.k` and `SELECT count(*), count(z.k) FROM t LEFT JOIN (SELECT k FROM d WHERE k < 0) AS z ON t.x = z.k` are executed
- **THEN** the results are `0` and `(300000, 0)`

#### Scenario: The error of the first failing row in a join
- **WHEN** `SET threads = 4` and `SELECT CASE WHEN t.x < 200000 THEN 1 / (t.x - 100001) ELSE CAST(d.name AS INTEGER) END FROM t JOIN d ON t.x % 1000 = d.k` are executed, where rows below 200000 divide by zero at `x = 100001` and every later row fails to cast `'v…'`
- **THEN** the query fails with category `execution` and a message containing `division by zero`, as with one thread

#### Scenario: DISTINCT keeps its order
- **WHEN** for `threads` 1 and 4, `SET threads = <n>` and `SELECT DISTINCT x % 7 AS k FROM t`, `SELECT DISTINCT x % 1000 AS k FROM t WHERE x > 1000 LIMIT 3` and `SELECT DISTINCT ON (x % 4) x % 4 AS k, x FROM t WHERE x > 10` are executed
- **THEN** at both values the first query returns `1`, `2`, `3`, `4`, `5`, `6`, `0` in this order, the second `1`, `2`, `3`, and the third `(3, 11)`, `(0, 12)`, `(1, 13)`, `(2, 14)` in this order

#### Scenario: Set operations keep their order
- **WHEN** for `threads` 1 and 4, `SET threads = <n>` and `SELECT x % 3 AS r FROM t UNION SELECT k + 2 FROM d WHERE k < 4`, `SELECT x % 10 AS r FROM t INTERSECT SELECT k FROM d WHERE k < 5` and `SELECT x % 10 AS r FROM t EXCEPT SELECT k FROM d WHERE k < 5` are executed
- **THEN** at both values the first query returns `1`, `2`, `0`, `3`, `4`, `5` in this order, the second `1`, `2`, `3`, `4`, and the third `5`, `6`, `7`, `8`, `9`, `0`

#### Scenario: INTERSECT ALL and EXCEPT ALL count repeats
- **WHEN** `SET threads = 4` and `SELECT count(*) FROM (SELECT x % 1000 FROM t INTERSECT ALL SELECT k % 500 FROM d)` and `SELECT count(*) FROM (SELECT x % 1000 FROM t EXCEPT ALL SELECT k % 500 FROM d)` are executed
- **THEN** the results are `1000` and `299000`

#### Scenario: DISTINCT aggregates
- **WHEN** for `threads` 1 and 4, `SET threads = <n>` and `SELECT x % 5 AS g, count(DISTINCT x % 1000), sum(DISTINCT x % 7), count(DISTINCT x % 2) FILTER (WHERE x > 10) FROM t GROUP BY g` and `SELECT count(DISTINCT x), count(DISTINCT x % 100), avg(DISTINCT x % 10), min(DISTINCT x), max(DISTINCT x % 13) FROM t` are executed
- **THEN** at both values the first query returns `(1, 200, 21, 2)`, `(2, 200, 21, 2)`, `(3, 200, 21, 2)`, `(4, 200, 21, 2)`, `(0, 200, 21, 2)` in this order, and the second `(300000, 100, 4.5, 1, 12)`

#### Scenario: DISTINCT aggregates over a join
- **WHEN** for `threads` 1 and 4, `SET threads = <n>` and `SELECT d.k % 3 AS g, count(DISTINCT t.x % 1000), count(DISTINCT t.x) FROM t JOIN d ON t.x % 1000 = d.k GROUP BY g` are executed
- **THEN** at both values the rows are `(1, 333, 99900)`, `(2, 333, 99900)`, `(0, 333, 99900)` in this order

#### Scenario: Sorted rows
- **WHEN** for `threads` 1 and 4, `SET threads = <n>` and `SELECT x FROM t WHERE x % 1000 = 7 ORDER BY x DESC LIMIT 3` and `SELECT x % 7 AS k, x FROM t ORDER BY k, x DESC LIMIT 2 OFFSET 42856` are executed
- **THEN** at both values the first query returns `299007`, `298007`, `297007` in this order, and the second `(0, 7)`, `(1, 300000)`

#### Scenario: Tied rows keep their order
- **WHEN** for `threads` 1 and 4, `SET threads = <n>` and `SELECT x % 3 AS k, x FROM t ORDER BY k LIMIT 3 OFFSET 99999`, `SELECT x FROM t ORDER BY x % 2 LIMIT 3` and `SELECT x FROM (SELECT x FROM t ORDER BY x % 2) AS s LIMIT 3 OFFSET 150000` are executed
- **THEN** at both values the first query returns `(0, 300000)`, `(1, 1)`, `(1, 4)`, the second `2`, `4`, `6`, and the third `1`, `3`, `5`, each in this order

#### Scenario: A sorted join
- **WHEN** for `threads` 1 and 4, `SET threads = <n>` and `SELECT t.x, d.name FROM t JOIN d ON t.x % 1000 = d.k ORDER BY d.k DESC, t.x LIMIT 3` are executed
- **THEN** at both values the rows are `(999, 'v999')`, `(1999, 'v999')`, `(2999, 'v999')` in this order

#### Scenario: The error of the first failing row in a sort
- **WHEN** `SET threads = 4` and `SELECT CASE WHEN x < 200000 THEN 1 / (x - 100001) ELSE CAST('v' || x AS INTEGER) END AS v FROM t ORDER BY v` are executed
- **THEN** the query fails with category `execution` and a message containing `division by zero`, as with one thread

#### Scenario: Window functions over many partitions
- **WHEN** for `threads` 1 and 4, `SET threads = <n>` and `SELECT x, row_number() OVER (PARTITION BY x % 1000 ORDER BY x DESC) AS r, sum(x) OVER (PARTITION BY x % 1000) AS s, lag(x) OVER (PARTITION BY x % 1000 ORDER BY x) AS p FROM t QUALIFY x % 100000 = 0` are executed
- **THEN** at both values the rows are `(100000, 201, 45150000, 99000)`, `(200000, 101, 45150000, 199000)`, `(300000, 1, 45150000, 299000)` in this order

#### Scenario: Peers in a window keep their order
- **WHEN** for `threads` 1 and 4, `SET threads = <n>` and `SELECT x, row_number() OVER (PARTITION BY x % 2 ORDER BY x % 3) AS r FROM t QUALIFY r <= 2 ORDER BY x % 2, r` are executed
- **THEN** at both values the rows are `(6, 1)`, `(12, 2)`, `(3, 1)`, `(9, 2)` in this order

#### Scenario: A window without PARTITION BY
- **WHEN** for `threads` 1 and 4, `SET threads = <n>` and `SELECT x, sum(x) OVER (ORDER BY x DESC ROWS BETWEEN 1 PRECEDING AND 1 FOLLOWING) AS s, rank() OVER (ORDER BY x % 10) AS rk FROM t QUALIFY x IN (1, 150000, 300000) ORDER BY x` are executed
- **THEN** at both values the rows are `(1, 3, 30001)`, `(150000, 450000, 1)`, `(300000, 599999, 1)`

#### Scenario: The error of the first failing window call
- **WHEN** `SET threads = 4` and `SELECT ntile(CASE WHEN x = 299999 THEN 0 ELSE 2 END) OVER (PARTITION BY x % 1000 ORDER BY x), nth_value(x, CASE WHEN x = 1 THEN 0 ELSE 1 END) OVER (PARTITION BY x % 1000 ORDER BY x) FROM t` are executed, where `ntile` fails in the partition of `x % 1000 = 999` and `nth_value` in that of `x % 1000 = 1`
- **THEN** the query fails with category `execution` and a message containing `ntile`, as with one thread

### Requirement: Queries of several sessions run at the same time
Queries of different sessions of one database SHALL run at the same
time: `SELECT`, `VALUES`, `WITH`, set operations, `SHOW TABLES`, `SHOW
SCHEMAS`, `SHOW DATABASES`, `SHOW ALL` and `COPY ... TO`. While a
query runs, statements of other sessions SHALL NOT wait for it: other
queries, and statements that write (`INSERT`, `UPDATE`, `DELETE`,
`MERGE`, `CREATE`, `DROP`), `SET`, `BEGIN`, `COMMIT` and `ROLLBACK`.
Statements that write SHALL run one at a time, and a query SHALL wait to
start while one of them runs. `CHECKPOINT` and `DETACH` wait for running
queries (see persistence, "Checkpoints").

A query SHALL read the data as of its start (its transaction's snapshot,
see transactions, "Snapshot isolation"): changes committed while it runs
SHALL NOT change its result. Results, errors and their categories SHALL
be the same as when the statements run one after another; a query that
reaches `memory_limit` SHALL fail with `memory limit exceeded` also while
other sessions' statements run. Each query uses its session's `threads`.

PostgreSQL and DuckDB run queries and writes of several connections at
the same time (from documentation); SQLite in WAL mode runs readers at
the same time as one writer, as scratchdb does.

#### Scenario: Other sessions' statements do not wait for a running query
- **WHEN** `CREATE TABLE t (a INTEGER)` and `INSERT INTO t VALUES (1), (2), (3)` are executed, session A executes `SELECT sum(a) FROM t`, held running by a test hook, and meanwhile session B executes `INSERT INTO t VALUES (4)`, `SELECT sum(a) FROM t`, `CREATE TABLE u (b INTEGER)`, `SET threads = 2`, `BEGIN` and `COMMIT`
- **THEN** each of B's statements returns while A's query runs, B's query returns `10`, and A's query then returns `6`

#### Scenario: Two queries run together
- **WHEN** sessions A and B each execute `SELECT count(*) FROM generate_series(1, 1000)`, each held running by a test hook until the other one runs
- **THEN** both run at the same time, and both return `1000`

#### Scenario: A query sees its own transaction's changes
- **WHEN** `CREATE TABLE t (a INTEGER)` and `INSERT INTO t VALUES (1)` are executed, session A executes `BEGIN` and `INSERT INTO t VALUES (2)` and then `SELECT sum(a) FROM t`, held running by a test hook, and meanwhile session B executes `SELECT sum(a) FROM t`
- **THEN** B's query returns `1` while A's runs, and A's query returns `3`

#### Scenario: A failing query
- **WHEN** `CREATE TABLE t (a INTEGER)` and `INSERT INTO t VALUES (1)` are executed, session A executes `SELECT 1 / (a - a) FROM t`, held running by a test hook, and meanwhile session B executes `INSERT INTO t VALUES (2)`
- **THEN** B's insert returns while A's query runs, A's query fails with category `execution` and a message containing `division by zero`, and `SELECT count(*) FROM t` then returns `2`

#### Scenario: COPY TO runs at the same time
- **WHEN** `CREATE TABLE t (a INTEGER)` and `INSERT INTO t VALUES (1), (2)` are executed, session A executes `COPY t TO '<dir>/t.csv'`, held running by a test hook, and meanwhile session B executes `INSERT INTO t VALUES (3)`
- **THEN** B's insert returns while A's copy runs, the copy returns the count `2`, and the file holds the rows `1` and `2`

#### Scenario: The memory limit with other sessions
- **WHEN** `SET GLOBAL memory_limit = '8MiB'` and `SET GLOBAL temp_directory = ''` are executed, session A executes `SELECT list(x) FROM generate_series(1, 5000000) AS s(x)`, and meanwhile session B executes `SELECT 1` repeatedly
- **THEN** A's query fails with category `resources` and the message `memory limit exceeded` (not `out of memory`), and each of B's queries returns `1` or, when A has used up the limit, fails with `memory limit exceeded` too

### Requirement: Cancelling statements
A statement SHALL be stoppable while it runs. Execution SHALL check for a
cancellation at least once per batch of every query level (also each
level of a subquery, a CTE and a parallel region's threads), before each
batch reaches the statement's result or its writing sink, before each
run of a recursive CTE's recursive part, and while a query whose results
are streamed waits for its consumer to take them. A cancelled statement
SHALL fail with category `cancelled` and a message that says why: the
statement timeout (`sql-admin`, "Statement timeout setting") gives a
message containing `statement timeout` and the timeout as `SHOW` shows
it. Work that passes no batches (one sort or window computation of rows
in memory, the key checks and index rebuilds of a write) SHALL end
before the next check, so a cancellation takes effect after it.

A cancelled statement SHALL be undone like any failed statement: it
returns no partial result, changes nothing, and inside a transaction
(`BEGIN`) the transaction stays open with the changes of its earlier
statements (capability `transactions`). Once a statement's commit has
begun, it SHALL NOT be stopped. The session SHALL stay usable: its next
statement runs as usual.

PostgreSQL stops a statement at its next interrupt check (SQLSTATE
57014) and aborts the whole transaction, as on any error; scratchdb
keeps the transaction open, as on any failed statement (from
documentation).

#### Scenario: A query stopped by the timeout
- **WHEN** `SET statement_timeout = '50ms'`, `SELECT count(*) FROM range(10000000000)` and `SELECT 1 AS a` are executed
- **THEN** the query fails with category `cancelled` and a message containing `statement timeout` and `50ms`, and `SELECT 1 AS a` returns the single row `1`

#### Scenario: A recursive CTE without end
- **WHEN** `SET statement_timeout = '50ms'` and `WITH RECURSIVE r(n) AS (SELECT 1 UNION ALL SELECT n + 1 FROM r) SELECT count(*) FROM r` are executed
- **THEN** the query fails with category `cancelled`, not with the recursion limit's `execution` error

#### Scenario: Parallel threads stop too
- **WHEN** `SET threads = 4`, `CREATE TABLE big AS SELECT range AS x FROM range(1000000)`, `SET statement_timeout = '50ms'` and `SELECT count(*) FROM big a, big b WHERE a.x + b.x < 0` are executed
- **THEN** the query fails with category `cancelled`

#### Scenario: A write stopped by the timeout changes nothing
- **WHEN** `CREATE TABLE t (a BIGINT)`, `SET statement_timeout = '50ms'`, `INSERT INTO t SELECT range FROM range(10000000000)`, `RESET statement_timeout` and `SELECT count(*) FROM t` are executed
- **THEN** the insert fails with category `cancelled` and the count is 0

#### Scenario: The transaction stays open
- **WHEN** `CREATE TABLE t (a BIGINT)`, `BEGIN`, `INSERT INTO t VALUES (1)`, `SET statement_timeout = '50ms'`, `INSERT INTO t SELECT range FROM range(10000000000)`, `RESET statement_timeout`, `INSERT INTO t VALUES (2)`, `COMMIT` and `SELECT a FROM t ORDER BY a` are executed
- **THEN** the second insert fails with category `cancelled`, the others succeed, and the rows are `1` and `2`

#### Scenario: Waiting for the lock counts
- **WHEN** session B sets `statement_timeout` to `'50ms'` and executes `SELECT 1` while another holder keeps the database lock for 300 milliseconds
- **THEN** B's statement fails with category `cancelled` once it gets the lock

### Requirement: Explaining statements
`EXPLAIN <statement>` SHALL return how the statement would run, without
running it: one `VARCHAR` column `plan`, one row per line of the plan (see
"Plan rows"). It SHALL accept a query (also one in parentheses and one
starting with `WITH`), `INSERT` (also with `ON CONFLICT` and `OR
REPLACE`/`OR IGNORE`), `UPDATE`, `DELETE`, `MERGE`, `CREATE TABLE ... AS`
and `COPY ... TO` (see "Explaining writes"). The statement SHALL be bound
as if it ran, so its `binding`, `type` and `permission` errors are
`EXPLAIN`'s, and Parquet files it reads have their footers read; nothing
SHALL be written, no file created and no row computed. `EXPLAIN` of any
other statement (`SET`, `SHOW`, `CREATE TABLE` without `AS`, `DROP`,
`ALTER TABLE`, `BEGIN`, `EXPLAIN` itself, ...) SHALL fail with category
`binding` and a message containing `EXPLAIN` and naming the statements it
shows. `EXPLAIN` with nothing after it SHALL fail with category `syntax`.
Every scenario of this and the following requirements runs with the
session's `threads` set to 1 unless it says otherwise.

#### Scenario: A query's plan
- **WHEN** `CREATE TABLE t (g INTEGER, x INTEGER)` and `INSERT INTO t VALUES (1, 10), (1, 20), (2, 5), (3, -1)` are executed, then `EXPLAIN SELECT g, sum(x) AS s FROM t WHERE x > 0 GROUP BY g ORDER BY s DESC LIMIT 2`
- **THEN** the result has the one column `plan` and the rows `limit  limit: 2`, `  sort  keys: s DESC; top: 2`, `    aggregate  keys: g; aggregates: sum(x); where: x > 0`, `      table scan  table: public.t; columns: g, x`

#### Scenario: Nothing runs
- **WHEN** `EXPLAIN SELECT 1 / 0` is executed
- **THEN** it succeeds with the rows `project  columns: 1 / 0` and `  one row`

#### Scenario: Errors of the statement are EXPLAIN's
- **WHEN** `EXPLAIN SELECT * FROM missing_table` is executed
- **THEN** it fails with category `binding` and a message containing `missing_table`

#### Scenario: Statements without a plan
- **WHEN** `EXPLAIN SET threads = 2`, `EXPLAIN CREATE TABLE u (a INTEGER)`, `EXPLAIN DROP TABLE t` and `EXPLAIN EXPLAIN SELECT 1` are executed
- **THEN** each fails with category `binding` and a message containing `EXPLAIN`, and `SHOW threads` still returns `('threads', '1')`

#### Scenario: Nothing to explain
- **WHEN** `EXPLAIN` is executed
- **THEN** it fails with category `syntax`

#### Scenario: Privileges of the statement
- **WHEN** an admin creates the user `alice` and the table `t`, and `alice`, who has no privilege on `t`, executes `EXPLAIN SELECT * FROM t`
- **THEN** it fails with category `permission`

### Requirement: Plan rows
Each row of a plan SHALL be one operator: two spaces of indentation per
level of the tree, the operator's name, and, if it has details, two
spaces and its details separated by `; `, each `key: value` or a single
word. An operator's inputs SHALL follow it one level deeper; a join's
left input first, then its right input (the one its hash table is built
from). Expressions SHALL appear as the statement wrote them (for a view,
as the view's text wrote them); a column of a derived table, view or
`*` as its name. An expression the statement did not write (one the
engine adds for `MERGE`, an upsert or a correlated subquery) SHALL appear
as `(generated)`, a column of it as its name or as `#<n>`, a constant as
its value. Operators of a query level, from the top:

- `limit` (`limit: n`, `offset: n`, as written);
- `sort` (`keys:` the sort keys by output name, each with `DESC` when
  descending and `NULLS FIRST` when NULLs come first, NULLs sorting last
  in both directions by default; `top: n` when only the first `n` rows are kept for a
  `LIMIT`); `distinct on` (`keys:`) after the sort when the level has
  both;
- `distinct`, or `distinct on` (`keys:`) when the level has no `ORDER BY`;
- for a level with `unnest` in its select list, `project` (`columns:`),
  then `unnest`;
- for a level with window functions, `project` or `filter` with
  `qualify:` (the `QUALIFY` condition), then `window` (`calls:` the window
  function calls);
- `project` (`where:`, `having:` or `qualify:` when it filters, and
  `columns:` its expressions), or `filter` (the condition) when it only
  filters; no row when it does neither (its columns are its input's, in
  order), as for the inputs of a window;
- `aggregate` (`keys:`, `aggregates:`, `sets: n` for `GROUPING SETS`,
  `ROLLUP` and `CUBE`, `where:` the `WHERE` condition it applies);
- the level's source.

Sources: `parquet scan` (`file:` the path, or `files:` their number;
`row groups: k of n`, the row groups left after pruning by statistics and
partition values out of all; `columns:` those read), `table scan`
(`table:` the schema-qualified name, or catalog-qualified outside the main
catalog; `columns:` those read), `values` (`rows: n`), `one row` (a
`SELECT` without `FROM`), `hash join` and `nested loop join` (the join
type `inner`, `left`, `right`, `full`, `cross`, `semi`... as written,
`lateral` for a LATERAL input; `keys:` the equal pairs, `condition:` the
rest of the join condition), `union all`, `intersect`, `intersect all`,
`except`, `except all` (a `UNION` is a `distinct` above a `union all`),
`recursive union` (`name:`, `all` for `UNION ALL`; the starting part, then
the recursive part), `working table` (the rows the last run of a
recursive CTE added), `cte` (`name:`, `materialized` when its rows are
kept for several references; its query one level deeper, shown at its
first reference only, later ones adding `shown above`), `domain` (the
distinct outer values a correlated subquery or LATERAL input runs for),
and the table functions `generate_series`, `range` and `unnest`
(`ordinality` with `WITH ORDINALITY`). A derived table or view adds no row
of its own; its levels' operators follow.

A Parquet or table scan that would run on several threads SHALL show
`threads: n` (at most the session's `threads` and the morsels) and
`morsels: m`. Subqueries in expressions SHALL follow the statement's tree,
each as a row `subquery` (`scalar`, `exists`, `in`, `not in` or the
comparison such as `> all`; `correlated` when it uses outer values; then
`sql:` its text) and its plan one level deeper.

#### Scenario: Joins and filters
- **WHEN** `CREATE TABLE a (id INTEGER, v VARCHAR)` and `CREATE TABLE b (id INTEGER, w VARCHAR)` are executed, then `EXPLAIN SELECT a.v, b.w FROM a JOIN b ON a.id = b.id AND a.v < b.w WHERE b.id > 1`
- **THEN** the rows are `project  columns: v, w`, `  hash join  inner; keys: a.id = b.id; condition: a.v < b.w`, `    table scan  table: public.a; columns: id, v`, `    filter  b.id > 1`, `      table scan  table: public.b; columns: id, w`

#### Scenario: Parquet pruning
- **WHEN** `EXPLAIN SELECT n FROM 'testdata/pruning.parquet' WHERE n < 500` is executed
- **THEN** the rows are `project  where: n < 500; columns: n` and `  parquet scan  file: testdata/pruning.parquet; row groups: 1 of 2; columns: n`

#### Scenario: Several threads
- **WHEN** `SET threads = 4` and then `EXPLAIN SELECT n, s FROM 'testdata/many_rows.parquet'` are executed
- **THEN** the rows are `project  columns: n, s` and `  parquet scan  file: testdata/many_rows.parquet; row groups: 2 of 2; columns: n, s; threads: 2; morsels: 2`

#### Scenario: Set operations and CTEs
- **WHEN** `EXPLAIN WITH c AS MATERIALIZED (SELECT 1 AS x) SELECT x FROM c UNION SELECT x FROM c` is executed
- **THEN** the rows are `distinct`, `  union all`, `    cte  name: c; materialized`, `      project  columns: 1`, `        one row`, `    cte  name: c; materialized; shown above`

#### Scenario: Subqueries
- **WHEN** `CREATE TABLE t (x INTEGER)` is executed, then `EXPLAIN SELECT x FROM t WHERE x > (SELECT avg(x) FROM t)`
- **THEN** the rows are `filter  x > (SELECT avg(x) FROM t)`, `  table scan  table: public.t; columns: x`, `subquery  scalar; sql: (SELECT avg(x) FROM t)`, `  aggregate  aggregates: avg(x)`, `    table scan  table: public.t; columns: x`

#### Scenario: Window functions
- **WHEN** `CREATE TABLE t (g INTEGER, x INTEGER)` is executed, then `EXPLAIN SELECT g, rank() OVER (PARTITION BY g ORDER BY x) AS r FROM t QUALIFY r = 1`
- **THEN** the rows are `project  qualify: r = 1; columns: g, r`, `  window  calls: rank() OVER (PARTITION BY g ORDER BY x)`, `    table scan  table: public.t; columns: g, x`

### Requirement: Explaining writes
`EXPLAIN` of a write SHALL start with a row naming it and its target, the
plan of the rows it writes one level deeper: `insert` (`table:`; the word `on
conflict do nothing` with `ON CONFLICT DO NOTHING` or `OR IGNORE`),
`upsert` (`table:`; for `ON CONFLICT DO UPDATE` and `OR REPLACE`),
`update`, `delete` and `merge` (`table:`), `create table` (`table:` as
written), `copy` (`file:` the path as written, `format:` `csv`, `json` or
`parquet`). A plan of `UPDATE`, `DELETE`, `MERGE` and `ON CONFLICT DO
UPDATE` SHALL read its target's `table scan` with the detail `positions`.
Plain `EXPLAIN` of a write SHALL change nothing: no row is written, no
table created, no file created.

#### Scenario: Insert
- **WHEN** `CREATE TABLE t (x INTEGER)` is executed, then `EXPLAIN INSERT INTO t VALUES (1), (2)` and `SELECT count(*) FROM t`
- **THEN** the rows of the first are `insert  table: public.t` and `  values  rows: 2`, and the count is 0

#### Scenario: Delete
- **WHEN** `CREATE TABLE t (x INTEGER)` is executed, then `EXPLAIN DELETE FROM t WHERE x > 1`
- **THEN** the rows are `delete  table: public.t`, `  project  where: x > 1; columns: position`, `    table scan  table: public.t; columns: x; positions`

#### Scenario: Copy and create table
- **WHEN** `EXPLAIN COPY (SELECT 1 AS a) TO 'missing_dir/out.csv'` and `EXPLAIN CREATE TABLE u AS SELECT 1 AS a` are executed, then `SELECT count(*) FROM information_schema.tables WHERE table_name = 'u'`
- **THEN** the first succeeds although the directory `missing_dir` does not exist (nothing touches the file system), with the rows `copy  file: missing_dir/out.csv; format: csv`, `  project  columns: 1`, `    one row`; the second's rows are `create table  table: u`, `  project  columns: 1`, `    one row`; the count is 0

### Requirement: Explain analyze
`EXPLAIN ANALYZE <statement>` SHALL run the statement as it runs without
`EXPLAIN`, in the session's transaction or one of its own (a write
writes, a failing statement fails as it would), discard the rows a query
returns, and return the plan as `EXPLAIN` does with each row of an
operator followed by two spaces and `[rows: n; time: t ms]`: `n` the rows
the operator put out, over every run (a subquery or LATERAL input that
ran several times, every run of a recursive part, every thread), and `t`
the time spent in the operator itself, not in the operators it passes its
rows to, summed over the threads that ran it, with three decimals. An
operator that never ran SHALL show `[never executed]`. A Parquet or table
scan SHALL show `threads:` and `morsels:` when it ran on several threads,
as it did. A write's first row SHALL show the rows written, inserted,
updated, deleted, merged or copied. The last row SHALL be `total`, with
`spilled: <size>` (the bytes written to temporary files, as
`memory_limit` shows sizes) when the statement spilled, then `[rows: n;
time: t ms]`: the rows the statement returned (for a write, its count)
and its time.

#### Scenario: Rows per operator
- **WHEN** `EXPLAIN (ANALYZE, TIMING false) SELECT n FROM 'testdata/pruning.parquet' WHERE n < 500` is executed
- **THEN** the rows are `project  where: n < 500; columns: n  [rows: 500]`, `  parquet scan  file: testdata/pruning.parquet; row groups: 1 of 2; columns: n  [rows: 1000]`, `total  [rows: 500]`

#### Scenario: Times
- **WHEN** `EXPLAIN ANALYZE SELECT 1` is executed
- **THEN** every row ends with `time: ` followed by a number with three decimals and ` ms]`

#### Scenario: Never executed
- **WHEN** `CREATE TABLE t (x INTEGER)` is executed, then `EXPLAIN (ANALYZE, TIMING false) SELECT x FROM t WHERE x > (SELECT avg(x) FROM t)`
- **THEN** the rows are `filter  x > (SELECT avg(x) FROM t)  [rows: 0]`, `  table scan  table: public.t; columns: x  [rows: 0]`, `subquery  scalar; sql: (SELECT avg(x) FROM t)  [never executed]`, `  aggregate  aggregates: avg(x)  [never executed]`, `    table scan  table: public.t; columns: x  [never executed]`, `total  [rows: 0]`

#### Scenario: A write is performed
- **WHEN** `CREATE TABLE t (x INTEGER)` is executed, then `EXPLAIN (ANALYZE, TIMING false) INSERT INTO t VALUES (1), (2)` and `SELECT count(*) FROM t`
- **THEN** the rows of the first are `insert  table: public.t  [rows: 2]`, `  values  rows: 2  [rows: 2]`, `total  [rows: 2]`, and the count is 2

#### Scenario: Inside a transaction
- **WHEN** `CREATE TABLE t (x INTEGER)` and `INSERT INTO t VALUES (1), (2), (3)` are executed, then `BEGIN`, `EXPLAIN ANALYZE DELETE FROM t WHERE x > 1`, `ROLLBACK` and `SELECT count(*) FROM t`
- **THEN** the count is 3

#### Scenario: A failing statement
- **WHEN** `EXPLAIN ANALYZE SELECT 1 / x FROM (VALUES (0)) AS v(x)` is executed
- **THEN** it fails with category `execution` and a message containing `zero`

#### Scenario: Threads as run
- **WHEN** `SET threads = 4` and then `EXPLAIN (ANALYZE, TIMING false) SELECT count(*) FROM 'testdata/many_rows.parquet'` are executed
- **THEN** the rows are `aggregate  aggregates: count(*)  [rows: 1]`, `  parquet scan  file: testdata/many_rows.parquet; row groups: 2 of 2; columns: none; threads: 2; morsels: 2  [rows: 5000]`, `total  [rows: 1]`

#### Scenario: Spilled bytes
- **WHEN** a query that sorts more rows than `memory_limit` holds runs under `EXPLAIN ANALYZE`
- **THEN** its `total` row contains `spilled: ` followed by a size

### Requirement: Explain options
`EXPLAIN` SHALL take PostgreSQL's option list before the statement:
`EXPLAIN (option [value], ...) <statement>`, where `ANALYZE` and `TIMING`
take `TRUE`, `FALSE`, `ON` or `OFF` (none: `TRUE`) and `FORMAT` takes
`TEXT` or `JSON`, all case-insensitive. `EXPLAIN ANALYZE <statement>` is
`EXPLAIN (ANALYZE) <statement>`. `TIMING` (default `TRUE`) SHALL decide
whether `EXPLAIN ANALYZE` shows times (`[rows: n]` without it). A `(`
after `EXPLAIN` that starts a query (`SELECT`, `VALUES`, `WITH` or another
`(`) SHALL be the statement, not an option list. `FORMAT JSON` SHALL
return one row whose `plan` is a JSON array of the plan's top-level
operators in the order of the text format, each an object with
`"operator"` (its name), `"details"` (an object of its details in order;
a single-word detail is `true`), with `EXPLAIN ANALYZE` `"executed"`
(a boolean) and, when executed, `"rows"` (a number) and with timing
`"time_ms"` (a number), and `"children"` (an array of its inputs). An
unknown option, an unknown value, an option given twice, and `TIMING`
without `ANALYZE` SHALL fail with category `syntax`.

#### Scenario: Option list
- **WHEN** `CREATE TABLE t (x INTEGER)` and `INSERT INTO t VALUES (1)` are executed, then `EXPLAIN (analyze true, timing off) SELECT x FROM t` and `EXPLAIN (ANALYZE false) SELECT x FROM t`
- **THEN** the first's rows are `table scan  table: public.t; columns: x  [rows: 1]` and `total  [rows: 1]`; the second's is `table scan  table: public.t; columns: x`

#### Scenario: A query in parentheses
- **WHEN** `EXPLAIN (SELECT 1)` is executed
- **THEN** the rows are `project  columns: 1` and `  one row`

#### Scenario: JSON
- **WHEN** `EXPLAIN (FORMAT JSON) SELECT 1` is executed
- **THEN** the result is one row whose `plan` is `[{"operator":"project","details":{"columns":"1"},"children":[{"operator":"one row","details":{},"children":[]}]}]`

#### Scenario: JSON with analyze
- **WHEN** `EXPLAIN (ANALYZE, TIMING FALSE, FORMAT JSON) SELECT 1` is executed
- **THEN** the result is one row whose `plan` is `[{"operator":"project","details":{"columns":"1"},"executed":true,"rows":1,"children":[{"operator":"one row","details":{},"executed":true,"rows":1,"children":[]}]},{"operator":"total","details":{},"executed":true,"rows":1,"children":[]}]`

#### Scenario: Wrong options
- **WHEN** `EXPLAIN (VERBOSE) SELECT 1`, `EXPLAIN (FORMAT xml) SELECT 1`, `EXPLAIN (ANALYZE, ANALYZE) SELECT 1`, `EXPLAIN (TIMING false) SELECT 1` and `EXPLAIN (ANALYZE maybe) SELECT 1` are executed
- **THEN** each fails with category `syntax`

