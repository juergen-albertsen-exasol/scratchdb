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

#### Scenario: Type names in error messages
- **WHEN** `SELECT CAST(1 AS TINYINT) + x FROM (VALUES ('a')) AS t(x)` is executed
- **THEN** an error with category `type` is returned and its message contains `TINYINT` and `VARCHAR`

#### Scenario: No unsigned types
- **WHEN** `SELECT CAST(1 AS UBIGINT)` is executed
- **THEN** an error with category `binding` is returned and its message contains `UBIGINT`

## ADDED Requirements

### Requirement: Binary strings
`BYTEA` SHALL hold a string of bytes (any length, any byte values),
written `BYTEA` or with the aliases `BLOB`, `VARBINARY` and `BINARY` (as
in DuckDB 2.0.1, tested); `BINARY(n)` and `VARBINARY(n)` with a length
SHALL fail with category `binding` and a message containing the name.
`BYTEA` is a type family of its own: it SHALL NOT combine with `VARCHAR`
or any other typed value without a cast (category `type`, a message
containing both type names and the hint `CAST`), while a quoted literal or
`NULL` next to a `BYTEA` takes the type `BYTEA` (see the
`query-execution` spec, "Literals adapt to their context"). `BYTEA`
values SHALL compare byte by byte as unsigned numbers, a value that is a
prefix of another ordering first (`X''` < `X'00'` < `X'0001'` < `X'80'`
< `X'FF'`), as in PostgreSQL 18 and DuckDB 2.0.1 (tested), with the usual
NULL rules; so they work in comparisons, `IN`, `BETWEEN`, `ORDER BY`,
`GROUP BY`, `DISTINCT`, join keys, `CASE`, `coalesce`, `nullif`, `count`,
`min` and `max`. `b1 || b2` SHALL concatenate two `BYTEA` values into a
`BYTEA`, and `length(b)` SHALL return the number of bytes as `BIGINT`
(PostgreSQL's `length(bytea)`); both return NULL for a NULL operand.

#### Scenario: Binary type names
- **WHEN** `SELECT typeof(CAST('a' AS BYTEA)), typeof(CAST('a' AS BLOB)), typeof(CAST('a' AS VARBINARY)), typeof('a'::binary)` is executed, and then `SELECT CAST('a' AS BINARY(4))`
- **THEN** the row is `('BYTEA', 'BYTEA', 'BYTEA', 'BYTEA')`, and the second fails with category `binding` and a message containing `BINARY`

#### Scenario: Unsigned byte order
- **WHEN** `SELECT b FROM (VALUES (X'FF'), (X'00'), (X''), (X'0001'), (NULL), (X'80')) AS t(b) ORDER BY b` is executed
- **THEN** the rows are `('\x')`, `('\x00')`, `('\x0001')`, `('\x80')`, `('\xff')`, `(NULL)` in that order

#### Scenario: Grouping, joining and aggregating binary values
- **WHEN** `SELECT b, count(*) AS c FROM (VALUES (X'01'), ('\x01'), (X'02')) AS t(b) GROUP BY b ORDER BY b`, `SELECT k FROM (VALUES (X'01', 1), (X'02', 2)) AS a(b, k) JOIN (VALUES (X'02')) AS c(b) USING (b)` and `SELECT min(b) AS lo, max(b) AS hi, count(b) AS n FROM (VALUES (X'80'), (X'7F'), (NULL)) AS t(b)` are executed
- **THEN** they return `('\x01', 2)`, `('\x02', 1)` in that order; `(2)`; and `('\x7f', '\x80', 2)`

#### Scenario: Concatenation and length
- **WHEN** `SELECT X'01' || X'02' AS a, X'01' || '\x02' AS b, length(X'0102') AS c, length(X'') AS d, X'01' || NULL AS e, 'id: ' || X'AB' AS f` is executed
- **THEN** the row is `('\x0102', '\x0102', 2, 0, NULL, '\x69643a20ab')`: the literal `'id: '` next to a `BYTEA` is a `BYTEA` of its bytes

#### Scenario: Binary values and text do not mix
- **WHEN** `SELECT b = s FROM (VALUES (X'61', 'a')) AS t(b, s)`, `SELECT X'01' = 1` and `SELECT upper(X'01')` are executed
- **THEN** the first fails with category `type` and a message containing `BYTEA`, `VARCHAR` and `CAST`; the second with category `type` and a message containing `BYTEA` and `BIGINT`; the third with category `type`

### Requirement: Binary string text
A `BYTEA` value's text SHALL be PostgreSQL's hex format (decided
2026-12-04; PostgreSQL 18's default `bytea_output = hex`, tested): `\x`
followed by two lower-case hexadecimal digits per byte (`\xab0161`; the
empty value is `\x`). Text SHALL convert to `BYTEA` (in `CAST`, `::` and
for a quoted literal next to a `BYTEA`) as follows: text that starts with
`\x` is hexadecimal, two digits per byte in either case, with nothing else
after the `\x`; any other text is its UTF-8 bytes, taken as written
(surrounding whitespace and backslashes included). Text that starts with
`\x` but has an odd number of digits or a character that is not a
hexadecimal digit SHALL fail with category `type` and a message
containing the text. **Deviation**: PostgreSQL reads non-hex text in its
escape input format, where a backslash starts an octal escape; DuckDB
2.0.1 reads `\xAB` escapes anywhere and refuses non-ASCII characters
(both tested). Rejected for the output: DuckDB's form (`\xAB\x01a`,
printable ASCII as itself) and PostgreSQL's older escape output format
(`\253\001a`).

#### Scenario: BYTEA as text
- **WHEN** `SELECT CAST(X'AB0161' AS VARCHAR) AS a, CAST(X'' AS VARCHAR) AS b, 'v=' || CAST(X'0F' AS VARCHAR) AS c` is executed
- **THEN** the row is `('\xab0161', '\x', 'v=\x0f')`

#### Scenario: Text to BYTEA
- **WHEN** `SELECT CAST('\xAB01' AS BYTEA) AS a, CAST('\x' AS BYTEA) AS b, CAST('abc' AS BYTEA) AS c, CAST('é' AS BYTEA) AS d, CAST(' \xab' AS BYTEA) AS e, CAST(CAST(NULL AS VARCHAR) AS BYTEA) AS f` is executed
- **THEN** the row is `('\xab01', '\x', '\x616263', '\xc3a9', '\x205c786162', NULL)`

#### Scenario: Invalid hexadecimal text
- **WHEN** `SELECT CAST('\xabc' AS BYTEA)` and `SELECT X'01' = '\xzz'` are executed
- **THEN** each fails with category `type`, with messages containing `\xabc` and `\xzz` respectively

### Requirement: List values
A list type `T[]` SHALL hold, per row, NULL or a list of zero or more
elements of type `T`, each of which may be NULL; `T` may itself be a list
type. In this step lists come only from Parquet files (see the
`parquet-reader` spec, "Parquet list columns"); list literals, list
functions, element access and `UNNEST` are step 10. List values SHALL be
selected (also through `*`), carried through filters, joins, sorts,
`LIMIT`, CTEs, derived tables, subqueries (scalar subqueries included),
`LATERAL`, and the window functions `lag`, `lead`, `first_value`,
`last_value` and `nth_value`; `IS [NOT] NULL`, `typeof`, `count(l)`,
`CAST(l AS VARCHAR)` (see "List text"), `CASE` and `coalesce` SHALL accept
them. Two list types combine only when their element types are the same
(or one side is `NULL`). Every other operation on a list (comparison, `IN`,
`BETWEEN`, `ORDER BY`, `GROUP BY`, `DISTINCT`, a join key, `PARTITION BY`
or a window's `ORDER BY`, aggregates other than `count(l)`, `||`,
arithmetic, functions, casts to types other than `VARCHAR`) SHALL fail
with category `type` and a message containing the list type's name; for
the operations step 10 brings, the message SHALL say that lists do not
support it yet.

Fixture for this requirement and "List text" (in `testdata/`, Snappy):
`lists.parquet`, columns `n INT64 REQUIRED`; `i` list of `INT32`, `s`
list of `STRING`, `nn` list of lists of `INT64`, `d` list of `DATE`, `bb`
list of `BYTE_ARRAY` (no annotation), each list and element `OPTIONAL`;
and `r` list of `INT32`, list and elements `REQUIRED`; rows (`n`, `i`,
`s`, `nn`, `d`, `bb`, `r`):
`(1, [1, 2, 3], ['a', 'b c'], [[1], [2, 3]], [2024-01-15, 2024-02-29], [0xab, empty], [1])`,
`(2, [], [], [], [], [], [])`,
`(3, NULL, NULL, NULL, NULL, NULL, [2, 3])`,
`(4, [NULL, -5], [NULL, "it's", ''], [NULL, [], [NULL]], [NULL], [NULL], [4])`.

#### Scenario: Lists through filters and sorts
- **WHEN** `SELECT n, i FROM 'testdata/lists.parquet' WHERE n > 1 ORDER BY n DESC` is executed
- **THEN** the rows are `(4, '[NULL, -5]')`, `(3, NULL)`, `(2, '[]')` in that order

#### Scenario: Lists through joins and CTEs
- **WHEN** `WITH t AS MATERIALIZED (SELECT n, s FROM 'testdata/lists.parquet') SELECT a.n, b.s FROM t AS a JOIN t AS b ON a.n = b.n + 1 ORDER BY a.n` is executed
- **THEN** the rows are `(2, '[''a'', ''b c'']')`, `(3, '[]')`, `(4, NULL)` in that order, i.e. the texts `['a', 'b c']`, `[]` and NULL

#### Scenario: Lists through windows and subqueries
- **WHEN** `SELECT n, lag(nn) OVER (ORDER BY n) AS p FROM 'testdata/lists.parquet' ORDER BY n` and `SELECT (SELECT r FROM 'testdata/lists.parquet' WHERE n = 3) AS r` are executed
- **THEN** the first returns `(1, NULL)`, `(2, '[[1], [2, 3]]')`, `(3, '[]')`, `(4, NULL)` in that order, and the second `('[2, 3]')`

#### Scenario: NULL lists, counting and conditionals
- **WHEN** `SELECT count(i) AS c, count(*) AS a, sum(CASE WHEN i IS NULL THEN 1 ELSE 0 END) AS z FROM 'testdata/lists.parquet'` and `SELECT n, coalesce(i, r) AS l FROM 'testdata/lists.parquet' ORDER BY n` are executed
- **THEN** the first returns `(3, 4, 1)`, and the second `(1, '[1, 2, 3]')`, `(2, '[]')`, `(3, '[2, 3]')`, `(4, '[NULL, -5]')` in that order

#### Scenario: Refused list operations
- **WHEN** each of `SELECT n FROM 'testdata/lists.parquet' ORDER BY i`, `SELECT DISTINCT s FROM 'testdata/lists.parquet'`, `SELECT i = r FROM 'testdata/lists.parquet'`, `SELECT count(*) FROM 'testdata/lists.parquet' GROUP BY i`, `SELECT min(i) FROM 'testdata/lists.parquet'`, `SELECT row_number() OVER (PARTITION BY s) FROM 'testdata/lists.parquet'`, `SELECT i || 'x' FROM 'testdata/lists.parquet'` and `SELECT CAST(i AS INTEGER) FROM 'testdata/lists.parquet'` is executed
- **THEN** each fails with category `type` and a message containing `INTEGER[]` (`VARCHAR[]` for the second and sixth)

#### Scenario: List types combine only with the same type
- **WHEN** `SELECT coalesce(i, nn) FROM 'testdata/lists.parquet'` is executed
- **THEN** an error with category `type` is returned and its message contains `INTEGER[]` and `BIGINT[][]`

### Requirement: List text
The text of a list value SHALL be its SQL literal form (decided
2026-12-04), in `CAST(l AS VARCHAR)` and in every interface's text
output: `[`, the elements separated by `, `, `]`; the empty list is
`[]`; a NULL element is `NULL`; a number or boolean element is its value
text; a nested list is its list text; any other element (`VARCHAR`,
`BYTEA`, dates, times, intervals) is its value text as a quoted SQL
string, with `'` doubled (`['a', 'it''s']`, `['\xab']`,
`['2024-01-15']`). So output reads back as a list literal of step 10, and
the string `'NULL'` never looks like NULL. ClickHouse quotes strings in
arrays the same way (from documentation). Rejected: DuckDB 2.0.1's
`[a, b c, NULL, 'it\'s']`, quoting only where needed, and PostgreSQL's
`{a,"b c",NULL,it's}` (both tested).

#### Scenario: Lists as text
- **WHEN** `SELECT CAST(i AS VARCHAR) AS i, CAST(s AS VARCHAR) AS s, CAST(nn AS VARCHAR) AS nn, CAST(d AS VARCHAR) AS d, CAST(bb AS VARCHAR) AS bb FROM 'testdata/lists.parquet' WHERE n = 1 OR n = 4 ORDER BY n` is executed
- **THEN** the rows are `('[1, 2, 3]', '[''a'', ''b c'']', '[[1], [2, 3]]', '[''2024-01-15'', ''2024-02-29'']', '[''\xab'', ''\x'']')` and `('[NULL, -5]', '[NULL, ''it''''s'', '''']', '[NULL, [], [NULL]]', '[NULL]', '[NULL]')` in that order, i.e. the texts `[1, 2, 3]`, `['a', 'b c']`, `[[1], [2, 3]]`, `['2024-01-15', '2024-02-29']`, `['\xab', '\x']` and `[NULL, -5]`, `[NULL, 'it''s', '']`, `[NULL, [], [NULL]]`, `[NULL]`, `[NULL]`

#### Scenario: Empty and NULL lists as text
- **WHEN** `SELECT CAST(i AS VARCHAR) AS a, typeof(CAST(i AS VARCHAR)) AS t FROM 'testdata/lists.parquet' WHERE n = 2 OR n = 3 ORDER BY n` is executed
- **THEN** the rows are `('[]', 'VARCHAR')` and `(NULL, 'VARCHAR')` in that order
