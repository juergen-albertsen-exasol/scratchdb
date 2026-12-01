# sql-types Specification

## Purpose
The SQL type names scratchdb shows users for values, independent of the
internal Arrow representation, and the `typeof()` function that reports them.
Every place that shows a type to users uses these names.

## Requirements
### Requirement: SQL type names
Wherever scratchdb reports a type to users (`DESCRIBE`, `typeof()`), it SHALL
use these SQL type names:

| Values | Name |
|---|---|
| booleans | `BOOLEAN` |
| 8/16/32/64-bit signed integers | `TINYINT`, `SMALLINT`, `INTEGER`, `BIGINT` |
| unsigned integers | `TINYINT UNSIGNED`, `SMALLINT UNSIGNED`, `INTEGER UNSIGNED`, `BIGINT UNSIGNED` |
| 32/64-bit floating point | `REAL`, `DOUBLE` |
| decimals with precision p and scale s | `DECIMAL(p,s)` |
| character strings (any internal representation) | `VARCHAR` |
| binary strings | `BYTEA` |
| dates | `DATE` |
| times of day | `TIME` |
| timestamps without / with time zone | `TIMESTAMP`, `TIMESTAMP WITH TIME ZONE` |
| intervals | `INTERVAL` |
| lists of element type T | `T[]` |
| the NULL literal | `NULL` |

Types without an entry SHALL be reported by their internal (Arrow) name.

#### Scenario: Numeric types
- **WHEN** `SELECT typeof(CAST(1 AS TINYINT)), typeof(CAST(1 AS SMALLINT)), typeof(CAST(1 AS INTEGER)), typeof(1), typeof(CAST(1 AS REAL)), typeof(1.5), typeof(CAST(1 AS DECIMAL(10,2)))` is executed
- **THEN** the row is `('TINYINT', 'SMALLINT', 'INTEGER', 'BIGINT', 'REAL', 'DOUBLE', 'DECIMAL(10,2)')`

#### Scenario: Other scalar types
- **WHEN** `SELECT typeof(true), typeof('a'), typeof(DATE '2024-01-01'), typeof(TIMESTAMP '2024-01-01 00:00:00'), typeof(NULL)` is executed
- **THEN** the row is `('BOOLEAN', 'VARCHAR', 'DATE', 'TIMESTAMP', 'NULL')`

#### Scenario: Lists
- **WHEN** `SELECT typeof(make_array(1, 2))` is executed
- **THEN** the result is `'BIGINT[]'`

#### Scenario: Strings read from Parquet
- **WHEN** `SELECT typeof(name) FROM 'testdata/people.parquet' LIMIT 1` is executed
- **THEN** the result is `'VARCHAR'`

### Requirement: typeof function
`typeof(expr)` SHALL return the SQL type name of `expr` as a `VARCHAR`. It SHALL
accept exactly one argument of any type.

#### Scenario: Wrong number of arguments
- **WHEN** `SELECT typeof(1, 2)` is executed
- **THEN** an error with category `binding` is returned and its message contains `typeof`

