## MODIFIED Requirements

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
| binary strings | `BYTEA` |
| dates | `DATE` |
| times of day | `TIME` |
| timestamps without time zone | `TIMESTAMP` |
| instants (timestamps with time zone) | `TIMESTAMP WITH TIME ZONE` |
| intervals | `INTERVAL` |
| universally unique identifiers | `UUID` |
| lists of element type T | `T[]` (`INTEGER[]`, `VARCHAR[][]`) |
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

#### Scenario: Date and time types
- **WHEN** `SELECT typeof(DATE '2024-01-01'), typeof(TIME '10:30:00'), typeof(TIMESTAMP '2024-01-01 00:00:00'), typeof(INTERVAL '1 day'), typeof(CAST('2024-01-01' AS DATETIME))` is executed
- **THEN** the row is `('DATE', 'TIME', 'TIMESTAMP', 'INTERVAL', 'TIMESTAMP')`

#### Scenario: Timestamps with time zone
- **WHEN** `SELECT typeof(TIMESTAMPTZ '2024-01-01 00:00:00+00'), typeof(CAST('2024-01-01' AS TIMESTAMP WITH TIME ZONE)), typeof(now())` is executed
- **THEN** the row is `('TIMESTAMP WITH TIME ZONE', 'TIMESTAMP WITH TIME ZONE', 'TIMESTAMP WITH TIME ZONE')`

#### Scenario: Strings read from Parquet
- **WHEN** `SELECT typeof(name) FROM 'testdata/people.parquet' LIMIT 1` is executed
- **THEN** the result is `'VARCHAR'`

#### Scenario: Binary strings and lists
- **WHEN** `SELECT typeof(X'AB'), typeof(i), typeof(nn), typeof(bb) FROM 'testdata/lists.parquet' LIMIT 1` is executed
- **THEN** the row is `('BYTEA', 'INTEGER[]', 'BIGINT[][]', 'BYTEA[]')`

#### Scenario: UUID type name
- **WHEN** `SELECT typeof(CAST('a0eebc99-9c0b-4ef8-bb6d-6bb9bd380a11' AS UUID)), typeof('a0eebc99-9c0b-4ef8-bb6d-6bb9bd380a11'::uuid), typeof(u) FROM 'testdata/uuid.parquet' LIMIT 1` is executed
- **THEN** the row is `('UUID', 'UUID', 'UUID')`

#### Scenario: Type names in error messages
- **WHEN** `SELECT CAST(1 AS TINYINT) + x FROM (VALUES ('a')) AS t(x)` is executed
- **THEN** an error with category `type` is returned and its message contains `TINYINT` and `VARCHAR`

#### Scenario: No unsigned types
- **WHEN** `SELECT CAST(1 AS UBIGINT)` is executed
- **THEN** an error with category `binding` is returned and its message contains `UBIGINT`

## ADDED Requirements

### Requirement: UUID type
`UUID` SHALL hold a 128-bit universally unique identifier (any 16 bytes;
the version and variant bits are not checked), written `UUID` in `CAST`
and `::`, as in PostgreSQL 18 and DuckDB 2.0.1 (tested) and ClickHouse
(from documentation). `UUID` is a type family of its own: it SHALL NOT
combine with `VARCHAR`, `BYTEA` or any other typed value without a cast
(category `type`, a message containing both type names and the hint
`CAST`), as in PostgreSQL 18 (tested; DuckDB 2.0.1 compares a `UUID` with
a typed `VARCHAR`), while a quoted literal or `NULL` next to a `UUID` takes
the type `UUID` (see the `query-execution` spec, "Literals adapt to their
context"). `UUID` values SHALL compare as their 16 bytes, byte by byte as
unsigned numbers, which is the order of their text, as in PostgreSQL 18
and DuckDB 2.0.1 (tested), with the usual NULL rules; so they work in
comparisons, `IN`, `BETWEEN`, `ORDER BY`, `GROUP BY`, `DISTINCT`, join
keys, `CASE`, `coalesce`, `nullif`, `count` (also `count(DISTINCT ...)`),
`min` and `max` (`min` and `max` as in DuckDB 2.0.1; PostgreSQL 18 has
none for `uuid`, both tested). Casts: `VARCHAR` to `UUID` reads "UUID
text"; `UUID` to `VARCHAR` gives the value text; casts between `UUID` and
any other type (`BYTEA` included, as in PostgreSQL 18, tested) SHALL fail
with category `type` and a message containing both type names. `||` with
a `VARCHAR` operand uses the value text (see the `query-execution` spec,
"Literals adapt to their context"). Arithmetic and other functions on
`UUID` values fail with category `type`.

#### Scenario: Comparing and sorting UUIDs
- **WHEN** `SELECT u FROM (VALUES (CAST('ffffffff-ffff-ffff-ffff-ffffffffffff' AS UUID)), ('80000000-0000-0000-0000-000000000000'), (NULL), ('7fffffff-ffff-ffff-ffff-ffffffffffff'), ('00000000-0000-0000-0000-000000000000')) AS t(u) ORDER BY u` is executed
- **THEN** the rows are `('00000000-0000-0000-0000-000000000000')`, `('7fffffff-ffff-ffff-ffff-ffffffffffff')`, `('80000000-0000-0000-0000-000000000000')`, `('ffffffff-ffff-ffff-ffff-ffffffffffff')`, `(NULL)` in that order

#### Scenario: Literals adapt to UUID
- **WHEN** `SELECT u = 'A0EEBC99-9C0B-4EF8-BB6D-6BB9BD380A11' AS a, u < 'b0000000-0000-0000-0000-000000000000' AS b, u IN ('a0eebc999c0b4ef8bb6d6bb9bd380a11', NULL) AS c, u = NULL AS d, coalesce(NULL, u) AS e FROM (VALUES (CAST('a0eebc99-9c0b-4ef8-bb6d-6bb9bd380a11' AS UUID))) AS t(u)` is executed
- **THEN** the row is `(true, true, true, NULL, 'a0eebc99-9c0b-4ef8-bb6d-6bb9bd380a11')`

#### Scenario: Grouping, joining and aggregating UUIDs
- **WHEN** `SELECT u, count(*) AS c FROM (VALUES (CAST('a0eebc99-9c0b-4ef8-bb6d-6bb9bd380a11' AS UUID)), ('A0EEBC99-9C0B-4EF8-BB6D-6BB9BD380A11'), ('00000000-0000-0000-0000-000000000001')) AS t(u) GROUP BY u ORDER BY u`, `SELECT k FROM (VALUES (CAST('00000000-0000-0000-0000-000000000001' AS UUID), 1), ('00000000-0000-0000-0000-000000000002', 2)) AS a(u, k) JOIN (VALUES (CAST('00000000-0000-0000-0000-000000000002' AS UUID))) AS b(u) USING (u)` and `SELECT min(u) AS lo, max(u) AS hi, count(u) AS n, count(DISTINCT u) AS d FROM 'testdata/uuid.parquet'` are executed
- **THEN** they return `('00000000-0000-0000-0000-000000000001', 1)`, `('a0eebc99-9c0b-4ef8-bb6d-6bb9bd380a11', 2)` in that order; `(2)`; and `('00000000-0000-0000-0000-000000000000', 'ffffffff-ffff-ffff-ffff-ffffffffffff', 4, 3)`

#### Scenario: UUID casts
- **WHEN** `SELECT CAST(CAST('A0EEBC99-9C0B-4EF8-BB6D-6BB9BD380A11' AS UUID) AS VARCHAR) AS a, CAST(CAST(NULL AS VARCHAR) AS UUID) AS b, 'id: ' || CAST('a0eebc99-9c0b-4ef8-bb6d-6bb9bd380a11' AS UUID) AS c` is executed, and then `SELECT CAST(1 AS UUID)`, `SELECT CAST(CAST('a0eebc99-9c0b-4ef8-bb6d-6bb9bd380a11' AS UUID) AS BYTEA)` and `SELECT CAST(X'00' AS UUID)`
- **THEN** the row is `('a0eebc99-9c0b-4ef8-bb6d-6bb9bd380a11', NULL, 'id: a0eebc99-9c0b-4ef8-bb6d-6bb9bd380a11')`; the next three fail with category `type` and messages containing `BIGINT` and `UUID`, `UUID` and `BYTEA`, and `BYTEA` and `UUID`

#### Scenario: UUIDs and other types do not mix
- **WHEN** `SELECT u = s FROM (VALUES (CAST('a0eebc99-9c0b-4ef8-bb6d-6bb9bd380a11' AS UUID), 'a0eebc99-9c0b-4ef8-bb6d-6bb9bd380a11')) AS t(u, s)`, `SELECT CAST('a0eebc99-9c0b-4ef8-bb6d-6bb9bd380a11' AS UUID) = 1`, `SELECT CAST('a0eebc99-9c0b-4ef8-bb6d-6bb9bd380a11' AS UUID) + 1` and `SELECT upper(CAST('a0eebc99-9c0b-4ef8-bb6d-6bb9bd380a11' AS UUID))` are executed
- **THEN** the first fails with category `type` and a message containing `UUID`, `VARCHAR` and `CAST`; the second with category `type` and a message containing `UUID` and `BIGINT`; the third and fourth with category `type`

### Requirement: UUID text
A `UUID` value's text SHALL be its 32 hexadecimal digits in lower case,
grouped 8-4-4-4-12 by hyphens (`a0eebc99-9c0b-4ef8-bb6d-6bb9bd380a11`), as
PostgreSQL 18 and DuckDB 2.0.1 write it (tested). Text SHALL convert to
`UUID` (in `CAST`, `::` and for a quoted literal next to a `UUID`) when it
is 32 hexadecimal digits in either case, optionally with a hyphen after
any group of four digits except the last and optionally enclosed in
braces (`{...}`), as PostgreSQL 18 accepts (tested; DuckDB 2.0.1 accepts
these too, and also hyphens anywhere else, as in `'-a0eebc99...'`, tested).
Anything else, including surrounding whitespace (refused by both, tested),
SHALL fail with category
`type` and a message containing the text and `UUID`. **Deviation**: casts
from `VARCHAR` to the other types ignore surrounding whitespace (see the
`query-execution` spec, "Casts"); for `UUID` it is refused, as in
PostgreSQL and DuckDB.

#### Scenario: Accepted spellings
- **WHEN** `SELECT CAST('A0EEBC99-9C0B-4EF8-BB6D-6BB9BD380A11' AS UUID) AS a, CAST('{a0eebc99-9c0b-4ef8-bb6d-6bb9bd380a11}' AS UUID) AS b, CAST('a0eebc999c0b4ef8bb6d6bb9bd380a11' AS UUID) AS c, CAST('a0ee-bc99-9c0b-4ef8-bb6d-6bb9-bd38-0a11' AS UUID) AS d` is executed
- **THEN** the row is `('a0eebc99-9c0b-4ef8-bb6d-6bb9bd380a11', 'a0eebc99-9c0b-4ef8-bb6d-6bb9bd380a11', 'a0eebc99-9c0b-4ef8-bb6d-6bb9bd380a11', 'a0eebc99-9c0b-4ef8-bb6d-6bb9bd380a11')`

#### Scenario: Invalid UUID text
- **WHEN** `SELECT CAST(' a0eebc99-9c0b-4ef8-bb6d-6bb9bd380a11' AS UUID)`, `SELECT CAST('a0eebc99-9c0b-4ef8-bb6d-6bb9bd380a1' AS UUID)`, `SELECT CAST('a0eebc99-9c0b-4ef8-bb6d-6bb9bd380a11-' AS UUID)`, `SELECT CAST('{a0eebc99-9c0b-4ef8-bb6d-6bb9bd380a11' AS UUID)`, `SELECT CAST('g0eebc99-9c0b-4ef8-bb6d-6bb9bd380a11' AS UUID)`, `SELECT CAST('a0eeb-c99-9c0b-4ef8-bb6d-6bb9bd380a11' AS UUID)` and `SELECT u = 'zz' FROM 'testdata/uuid.parquet'` are executed
- **THEN** each fails with category `type` and a message containing `UUID`, the first six also containing their text and the last `zz`
