## ADDED Requirements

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

## MODIFIED Requirements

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
