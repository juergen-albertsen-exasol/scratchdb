# sql-types Specification

## Purpose
The SQL types users see and their names: the names `typeof()` and error
messages report, the names and aliases `CAST` and `::` accept, and the
numeric types (`TINYINT`, `SMALLINT`, `INTEGER`, `BIGINT`, `REAL`, `DOUBLE`,
`DECIMAL(p,s)`) with their ranges and common types. scratchdb has no
unsigned types. Dates and times, time zones, binary data and lists join with
steps 5.2 to 5.4 (their target behavior is in
`openspec/reference/sql-types/`).

## Requirements
### Requirement: SQL type names
The system SHALL use these SQL type names wherever it reports a type to
users (`typeof()`, error messages):

| Values | Name |
|---|---|
| booleans | `BOOLEAN` |
| 8/16/32/64-bit signed integers | `TINYINT`, `SMALLINT`, `INTEGER`, `BIGINT` |
| 32/64-bit floating point | `REAL`, `DOUBLE` |
| decimals with precision p and scale s | `DECIMAL(p,s)` |
| character strings (any internal representation) | `VARCHAR` |
| the NULL literal | `NULL` |

There SHALL be no unsigned integer types (decided 2026-12-03, as in
PostgreSQL, SQLite and Snowflake; DuckDB has `UTINYINT` to `UBIGINT`,
ClickHouse `UInt8` to `UInt64`, MySQL `INT UNSIGNED`, from documentation and
tested in DuckDB 2.0.1). Unsigned values read from files become the next
wider signed type (see the `parquet-reader` spec, "Parquet type mapping").
This deviates from the reference spec, which named `TINYINT UNSIGNED` to
`BIGINT UNSIGNED`.

#### Scenario: Numeric types
- **WHEN** `SELECT typeof(CAST(1 AS TINYINT)), typeof(CAST(1 AS SMALLINT)), typeof(CAST(1 AS INTEGER)), typeof(1), typeof(CAST(1 AS REAL)), typeof(1.5), typeof(CAST(1 AS DECIMAL(10,2)))` is executed
- **THEN** the row is `('TINYINT', 'SMALLINT', 'INTEGER', 'BIGINT', 'REAL', 'DECIMAL(2,1)', 'DECIMAL(10,2)')`

#### Scenario: Other scalar types
- **WHEN** `SELECT typeof(true), typeof('a'), typeof(NULL), typeof(CAST(1 AS DOUBLE))` is executed
- **THEN** the row is `('BOOLEAN', 'VARCHAR', 'NULL', 'DOUBLE')`

#### Scenario: Strings read from Parquet
- **WHEN** `SELECT typeof(name) FROM 'testdata/people.parquet' LIMIT 1` is executed
- **THEN** the result is `'VARCHAR'`

#### Scenario: Type names in error messages
- **WHEN** `SELECT CAST(1 AS TINYINT) + x FROM (VALUES ('a')) AS t(x)` is executed
- **THEN** an error with category `type` is returned and its message contains `TINYINT` and `VARCHAR`

#### Scenario: No unsigned types
- **WHEN** `SELECT CAST(1 AS UBIGINT)` is executed
- **THEN** an error with category `binding` is returned and its message contains `UBIGINT`

### Requirement: typeof function
`typeof(expr)` SHALL return the SQL type name of `expr` as a `VARCHAR`. It
SHALL accept exactly one argument of any type, and SHALL return the name also
when `expr` is NULL. Its name SHALL match case-insensitively.

#### Scenario: typeof of a NULL value
- **WHEN** `SELECT typeof(x), TYPEOF(x) FROM (VALUES (CAST(NULL AS SMALLINT))) AS t(x)` is executed
- **THEN** the row is `('SMALLINT', 'SMALLINT')`

#### Scenario: Wrong number of arguments
- **WHEN** `SELECT typeof(1, 2)` is executed
- **THEN** an error with category `binding` is returned and its message contains `typeof`

### Requirement: Numeric types
The numeric types SHALL be:

| Type | Values | Names in `CAST` |
|---|---|---|
| `TINYINT` | integers from -128 to 127 | `TINYINT`, `INT1` |
| `SMALLINT` | integers from -32768 to 32767 | `SMALLINT`, `INT2` |
| `INTEGER` | 32-bit integers | `INTEGER`, `INT`, `INT4` |
| `BIGINT` | 64-bit integers | `BIGINT`, `INT8` |
| `REAL` | IEEE 754 single precision | `REAL`, `FLOAT4`, `FLOAT(p)` for 1 ≤ p ≤ 24 |
| `DOUBLE` | IEEE 754 double precision | `DOUBLE`, `DOUBLE PRECISION`, `FLOAT8`, `FLOAT`, `FLOAT(p)` for 25 ≤ p ≤ 53 |
| `DECIMAL(p,s)` | exact decimals, 1 ≤ p ≤ 38, 0 ≤ s ≤ p | `DECIMAL`, `NUMERIC` |

`FLOAT(p)` follows PostgreSQL and DuckDB (tested); another `p` SHALL fail
with category `type` and a message containing `FLOAT`. Plain `FLOAT` is
`DOUBLE`, as in PostgreSQL and the SQL standard (DuckDB reads it as `REAL`,
tested).

The common type of two numeric types (for `CASE` branches, `coalesce`,
`nullif`, `VALUES` columns, `IN` lists, comparison operands and combined file
schemas) SHALL be:
- of two integer types, the wider one (`TINYINT` with `SMALLINT` is
  `SMALLINT`), as in PostgreSQL and DuckDB (tested);
- of an integer type and a `DECIMAL`, the decimal rule of "Arithmetic",
  where `TINYINT` counts as `DECIMAL(3,0)`, `SMALLINT` as `DECIMAL(5,0)`,
  `INTEGER` as `DECIMAL(10,0)` and `BIGINT` as `DECIMAL(19,0)`;
- of two `REAL`s, `REAL`;
- of `REAL` and any other numeric type, `DOUBLE`, as in PostgreSQL and
  ClickHouse (tested; DuckDB gives `REAL` for `REAL` with an integer or a
  decimal); so `CAST(1.1 AS REAL) = 1.1` is false, because the `REAL`
  nearest to 1.1 is not the `DOUBLE` nearest to 1.1;
- of `DOUBLE` and any numeric type, `DOUBLE`.

Values of every numeric type SHALL be compared, sorted, grouped, made
distinct, joined on, and used as window keys (including `RANGE` frames with
offsets) by their numeric value, as the other numeric types are.

#### Scenario: Common types
- **WHEN** `SELECT typeof(CASE WHEN true THEN CAST(1 AS TINYINT) ELSE CAST(2 AS SMALLINT) END) AS a, typeof(coalesce(CAST(1 AS SMALLINT), 2)) AS b, typeof(coalesce(CAST(1 AS REAL), CAST(2 AS REAL))) AS c, typeof(coalesce(CAST(1 AS REAL), 2)) AS d, typeof(coalesce(CAST(1 AS TINYINT), 2.5)) AS e` is executed
- **THEN** the row is `('SMALLINT', 'BIGINT', 'REAL', 'DOUBLE', 'DECIMAL(4,1)')`

#### Scenario: REAL compares with a decimal as DOUBLE
- **WHEN** `SELECT CAST(1.1 AS REAL) = 1.1 AS a, CAST(1.5 AS REAL) = 1.5 AS b, CAST(CAST(1.1 AS REAL) AS DOUBLE) AS c` is executed
- **THEN** the row is `(false, true, 1.100000023841858)`

#### Scenario: Mixed integer VALUES column
- **WHEN** `SELECT typeof(x) AS t, x FROM (VALUES (CAST(1 AS TINYINT)), (CAST(300 AS SMALLINT)), (NULL)) AS v(x) ORDER BY x` is executed
- **THEN** the rows are `('SMALLINT', 1)`, `('SMALLINT', 300)`, `('SMALLINT', NULL)` in that order

#### Scenario: FLOAT with a precision
- **WHEN** `SELECT typeof(CAST(1 AS FLOAT(24))) AS a, typeof(CAST(1 AS FLOAT(25))) AS b, typeof(CAST(1 AS FLOAT)) AS c, typeof(CAST(1 AS FLOAT4)) AS d, typeof(CAST(1 AS INT1)) AS e, typeof(CAST(1 AS INT2)) AS f` is executed, and then `SELECT CAST(1 AS FLOAT(54))`
- **THEN** the row is `('REAL', 'DOUBLE', 'DOUBLE', 'REAL', 'TINYINT', 'SMALLINT')`, and the second fails with category `type` and a message containing `FLOAT`

#### Scenario: Small types in every operator
- **WHEN** `SELECT t, count(*) AS n, max(r) AS hi FROM (VALUES (CAST(2 AS TINYINT), CAST(0.5 AS REAL)), (CAST(1 AS TINYINT), CAST(1.5 AS REAL)), (CAST(2 AS TINYINT), CAST(-1 AS REAL)), (NULL, NULL)) AS v(t, r) GROUP BY t ORDER BY t DESC` is executed
- **THEN** the rows are `(2, 2, 0.5)`, `(1, 1, 1.5)`, `(NULL, 1, NULL)` in that order

#### Scenario: Joins and DISTINCT over small types
- **WHEN** `SELECT DISTINCT a.s FROM (VALUES (CAST(1 AS SMALLINT)), (CAST(2 AS SMALLINT)), (CAST(2 AS SMALLINT))) AS a(s) JOIN (VALUES (CAST(2 AS TINYINT)), (CAST(3 AS TINYINT))) AS b(t) ON a.s = b.t` is executed
- **THEN** the result is the single row `(2)`

#### Scenario: RANGE frames over REAL keys
- **WHEN** `SELECT r, sum(r) OVER (ORDER BY r RANGE BETWEEN 1 PRECEDING AND CURRENT ROW) AS s FROM (VALUES (CAST(0.5 AS REAL)), (CAST(1.0 AS REAL)), (CAST(2.5 AS REAL))) AS v(r) ORDER BY r` is executed
- **THEN** the rows are `(0.5, 0.5)`, `(1.0, 1.5)`, `(2.5, 2.5)` in that order

