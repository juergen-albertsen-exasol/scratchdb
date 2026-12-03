## MODIFIED Requirements

### Requirement: Literals and their types
The system SHALL support the types `BOOLEAN`, the numeric types of the
`sql-types` spec ("Numeric types": `TINYINT`, `SMALLINT`, `INTEGER`,
`BIGINT`, `REAL`, `DOUBLE`, `DECIMAL(p,s)`), `VARCHAR` (UTF-8 text), and the
type `NULL` of the `NULL` literal; `typeof(expr)` reports their names (see
the `sql-types` spec, "typeof function").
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
  context").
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

#### Scenario: Quotes inside strings
- **WHEN** `SELECT 'it''s' AS s, length('it''s') AS n` is executed
- **THEN** the row is `('it''s', 4)`, i.e. the text `it's` and `4`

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
containing the operator and both type names.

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

#### Scenario: REAL division by zero
- **WHEN** `SELECT CAST(1 AS REAL) / 0` is executed
- **THEN** an error with category `execution` is returned and its message contains `division by zero` (case-insensitive)

### Requirement: Literals adapt to their context
A quoted string literal SHALL take the type its context needs, in
comparisons, arithmetic, `CASE` branches and function arguments alike: next
to an operand of type T it is read as a T literal, and if its text is not a
valid T value the statement fails with category `type` and a message
containing the text. `NULL` likewise takes the type its context needs. The
values of one `VALUES` column are each other's context: their common type
decides, and a column of only quoted literals is `VARCHAR`. A literal whose
context gives no type (`SELECT '5'`) is `VARCHAR`. Typed
values SHALL never convert implicitly between type families (numbers,
`VARCHAR`, `BOOLEAN`): such a mix fails with category `type`, with a message
containing both type names and the hint `CAST`. Within the numbers, values
widen to their common type (see the `sql-types` spec, "Numeric types"):
`TINYINT` to `SMALLINT` to `INTEGER` to `BIGINT` to `DECIMAL` to `DOUBLE`,
and `REAL` to `DOUBLE`. `||` SHALL accept one non-`VARCHAR` operand and use its value text;
`||` with no `VARCHAR` operand fails with category `type`.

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

#### Scenario: Literals adapt to the small types
- **WHEN** `SELECT CAST(1 AS TINYINT) = '1' AS a, CAST(1.1 AS REAL) = '1.1' AS b, CAST(1.1 AS REAL) = 1.1 AS c, typeof(coalesce(CAST(1 AS SMALLINT), '2')) AS d` is executed, and then `SELECT CAST(1 AS TINYINT) = '300'`
- **THEN** the row is `(true, true, false, 'SMALLINT')`, and the second fails with category `type` and a message containing `300`

### Requirement: Casts
`CAST(x AS t)` and `x::t` SHALL convert between all supported types, with
these type names: `BOOLEAN` (`BOOL`), the names of the numeric types in the
`sql-types` spec ("Numeric types"), where `DECIMAL(p,s)` and `NUMERIC(p,s)`
take their parameters as follows (`DECIMAL(p)` means scale 0; `DECIMAL`
alone means `DECIMAL(18,3)`), and `VARCHAR` (`TEXT`, `STRING`).
Conversions:
- from `VARCHAR`: surrounding whitespace is ignored; numbers are read in
  decimal or exponent notation; `BOOLEAN` accepts `true`, `false`, `t`, `f`,
  `yes`, `no`, `on`, `off`, `1`, `0` in any case;
- to `VARCHAR`: the value text (see "Value text");
- `REAL` and `DOUBLE` to an integer type round half to even; `DECIMAL` to
  an integer type or to a smaller scale rounds half away from zero;
  integers, decimals, `DOUBLE` and text to `REAL` round to the nearest
  `REAL`; integers to `BOOLEAN` give `false` for 0 and `true` otherwise,
  and back 0 and 1;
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

#### Scenario: Narrowing out of range
- **WHEN** `SELECT CAST(128 AS TINYINT)`, `SELECT CAST(CAST(40000 AS INTEGER) AS SMALLINT)`, `SELECT CAST('1e39' AS REAL)` and `SELECT CAST(CAST('1e300' AS DOUBLE) AS REAL)` are executed
- **THEN** each fails with category `type`, with messages containing `128`, `40000`, `1e39` and `1e+300` respectively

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
- `VARCHAR`: the text itself.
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

#### Scenario: REAL values as text
- **WHEN** `SELECT CAST(CAST(1.1 AS REAL) AS VARCHAR) AS a, CAST(CAST(3 AS REAL) AS VARCHAR) AS b, CAST(CAST(1e-5 AS REAL) AS VARCHAR) AS c, CAST(CAST(1e16 AS REAL) AS VARCHAR) AS d, CAST(CAST(16777217 AS REAL) AS VARCHAR) AS e, 'x' || CAST(-0.5 AS REAL) AS f, CAST(CAST(-128 AS TINYINT) AS VARCHAR) AS g` is executed
- **THEN** the row is `('1.1', '3.0', '1e-05', '1e+16', '16777216.0', 'x-0.5', '-128')`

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

#### Scenario: Result types of the small types
- **WHEN** `SELECT typeof(sum(t)), typeof(sum(s)), typeof(sum(r)), typeof(avg(r)), typeof(min(t)), typeof(max(r)), sum(t), sum(r) FROM (VALUES (CAST(100 AS TINYINT), CAST(30000 AS SMALLINT), CAST(0.5 AS REAL)), (CAST(100 AS TINYINT), CAST(30000 AS SMALLINT), CAST(0.25 AS REAL))) AS v(t, s, r)` is executed
- **THEN** the row is `('BIGINT', 'BIGINT', 'DOUBLE', 'DOUBLE', 'TINYINT', 'REAL', 200, 0.75)`
