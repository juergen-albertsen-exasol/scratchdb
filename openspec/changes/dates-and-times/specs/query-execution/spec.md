## MODIFIED Requirements

### Requirement: Literals and their types
The system SHALL support the types `BOOLEAN`, the numeric types of the
`sql-types` spec ("Numeric types": `TINYINT`, `SMALLINT`, `INTEGER`,
`BIGINT`, `REAL`, `DOUBLE`, `DECIMAL(p,s)`), `VARCHAR` (UTF-8 text), the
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
the hint `CAST`. Within the numbers, values
widen to their common type (see the `sql-types` spec, "Numeric types"):
`TINYINT` to `SMALLINT` to `INTEGER` to `BIGINT` to `DECIMAL` to `DOUBLE`,
and `REAL` to `DOUBLE`; a `DATE` widens to `TIMESTAMP`. `||` SHALL accept one non-`VARCHAR` operand and use its value text;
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

#### Scenario: Literals adapt to dates and times
- **WHEN** `SELECT d FROM (VALUES (DATE '2024-01-01'), (DATE '2024-02-01')) AS t(d) WHERE d >= '2024-01-15'`, `SELECT typeof(x) AS t FROM (VALUES ('2024-01-01'), (DATE '2024-02-01')) AS v(x) LIMIT 1`, `SELECT i FROM (VALUES (INTERVAL '1 day'), (INTERVAL '2 days')) AS t(i) WHERE i IN ('48 hours')` and `SELECT TIME '10:00' < '9:30' AS a` are executed
- **THEN** they return `('2024-02-01')`; `('DATE')`; `('2 days')`; and `(false)`

#### Scenario: Dates and text do not mix
- **WHEN** `SELECT DATE '2024-01-01' = 'yesterday'` and `SELECT d = s FROM (VALUES (DATE '2024-01-01', '2024-01-01')) AS t(d, s)` are executed
- **THEN** the first fails with category `type` and a message containing `yesterday`, and the second with category `type` and a message containing `DATE`, `VARCHAR` and `CAST`

#### Scenario: Literals adapt to the small types
- **WHEN** `SELECT CAST(1 AS TINYINT) = '1' AS a, CAST(1.1 AS REAL) = '1.1' AS b, CAST(1.1 AS REAL) = 1.1 AS c, typeof(coalesce(CAST(1 AS SMALLINT), '2')) AS d` is executed, and then `SELECT CAST(1 AS TINYINT) = '300'`
- **THEN** the row is `(true, true, false, 'SMALLINT')`, and the second fails with category `type` and a message containing `300`

### Requirement: Casts
`CAST(x AS t)` and `x::t` SHALL convert between all supported types, with
these type names: `BOOLEAN` (`BOOL`), the names of the numeric types in the
`sql-types` spec ("Numeric types"), where `DECIMAL(p,s)` and `NUMERIC(p,s)`
take their parameters as follows (`DECIMAL(p)` means scale 0; `DECIMAL`
alone means `DECIMAL(18,3)`), `VARCHAR` (`TEXT`, `STRING`), and the names
of the date and time types in the `sql-types` spec ("Date and time types").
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

#### Scenario: Dates, times and intervals as text
- **WHEN** `SELECT CAST(DATE '2024-01-05' AS VARCHAR) AS a, 'at ' || TIME '10:00:01.50' AS b, CAST(TIMESTAMP '2024-01-05 10:00' AS VARCHAR) AS c, 'took ' || INTERVAL '1 day 2 hours' AS d` is executed
- **THEN** the row is `('2024-01-05', 'at 10:00:01.5', '2024-01-05 10:00:00', 'took 1 day 02:00:00')`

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

## ADDED Requirements

### Requirement: Date and time functions
The system SHALL provide these functions over the date and time types of
the `sql-types` spec (decided 2026-12-03; the rest of the date and time
library comes with step 9, `current_date` and the clock functions with
step 5.3). Their names SHALL match case-insensitively, a NULL argument SHALL
give NULL, and an argument of another type SHALL fail with category `type`
and a message containing the function name and the type.

`EXTRACT(field FROM x)` and `date_part('field', x)` SHALL return the field
of `x`, a `DATE`, `TIMESTAMP`, `TIME` or `INTERVAL`. The field is a name in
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
| `epoch` | the seconds since `1970-01-01 00:00:00` (`DATE`: from its midnight), since midnight (`TIME`), or the interval's length counting a year as 365.25 days and the remaining months as 30 days (as PostgreSQL) | `DECIMAL(24,6)` |

A `DATE` has the time fields of its midnight (all 0). Interval fields keep
the sign of their part (`EXTRACT(hour FROM INTERVAL '-25 hours')` is -25).
`TIME` SHALL have only `hour`, `minute`, `second`, `millisecond`,
`microsecond` and `epoch`, and `INTERVAL` no `isoyear`, `week`, `dow`,
`isodow` or `doy`: another field, or an unknown one, SHALL fail with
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
PostgreSQL and DuckDB, a `DATE` gives a `TIMESTAMP`.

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
function name.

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
