## MODIFIED Requirements

### Requirement: Literals and their types
The system SHALL support the types `BOOLEAN`, the numeric types of the
`sql-types` spec ("Numeric types": `TINYINT`, `SMALLINT`, `INTEGER`,
`BIGINT`, `REAL`, `DOUBLE`, `DECIMAL(p,s)`), `VARCHAR` (UTF-8 text), `BYTEA`
(binary strings, see the `sql-types` spec, "Binary strings"), `UUID`
(see the `sql-types` spec, "UUID type"), list types
`T[]` (values only from files, see the `sql-types` spec, "List values"), the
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
`VARCHAR` operand, or with a list operand, fails with category `type`.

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

### Requirement: Casts
`CAST(x AS t)` and `x::t` SHALL convert between all supported types, with
these type names: `BOOLEAN` (`BOOL`), the names of the numeric types in the
`sql-types` spec ("Numeric types"), where `DECIMAL(p,s)` and `NUMERIC(p,s)`
take their parameters as follows (`DECIMAL(p)` means scale 0; `DECIMAL`
alone means `DECIMAL(18,3)`), `VARCHAR` (`TEXT`, `STRING`), `BYTEA` (`BLOB`, `VARBINARY`, `BINARY`), `UUID`, and
the names of the date and time types in the `sql-types` spec ("Date and
time types"). List types have no name in casts until step 11.
Conversions:
- between `VARCHAR` and `BYTEA`: as the `sql-types` spec says ("Binary
  string text"); surrounding whitespace is part of the text;
- from a list type to `VARCHAR`: the list text (see the `sql-types` spec,
  "List text");
- between `VARCHAR` and `UUID`: as the `sql-types` spec says ("UUID
  text"); surrounding whitespace is refused;
- `BYTEA`, `UUID` and list types convert to and from no other type, so such a cast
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
