## MODIFIED Requirements

### Requirement: Row-group pruning
The system SHALL NOT read a row group (or a whole file) when the statistics
in the file's footer prove that no row of it satisfies the query's `WHERE`
condition; results SHALL be the same as when every row group is read.
Statistics SHALL be used for conditions of these forms on a column `c` and
a constant `k`: `c = k`, `c < k`, `c <= k`, `c > k`, `c >= k` (either side),
`c IS NULL`, `c IS NOT NULL`, `c BETWEEN k1 AND k2` (as `c >= k1 AND
c <= k2`), and `c IN (k1, ..., kn)` (skipping when every non-NULL `ki`
would skip as `c = ki`, so a list of only NULLs always skips), and
`c LIKE k` and `c LIKE k ESCAPE k2` for a `VARCHAR` column `c` (skipping
when no value between the column's bounds can start with the characters of
the pattern before its first unescaped `%` or `_`; a pattern without
wildcards skips as `c = k` would), where
`c` may be converted only to a wider type of the same order (an integer to
a wider integer, a decimal or a double, a `REAL` to a `DOUBLE`, a `DATE` to
a `TIMESTAMP`); a conjunction (`AND`) SHALL skip a
row group when any of its parts does, a disjunction (`OR`) only when every
branch does. Other conditions (arithmetic or functions on a column, two
columns, `NOT`, `NOT BETWEEN`, `NOT IN`, `IN` with a non-constant item,
`NOT LIKE`, `ILIKE`, `LIKE` with a pattern that starts with a wildcard)
SHALL NOT skip row groups. A condition on `filename` of the
forms above SHALL skip whole files. The statistics used SHALL be a column
chunk's `min_value`, `max_value` and `null_count`; the deprecated `min` and
`max` SHALL be used only for `BOOLEAN` columns and for `INT32` and `INT64`
columns without an unsigned annotation (writers wrote them in signed order,
which is wrong for unsigned values); statistics of unsigned columns SHALL be
read as unsigned; a `REAL` or `DOUBLE` bound that is NaN SHALL NOT skip
anything, and -0.0 and +0.0 SHALL count as equal. Statistics of `DATE`,
`TIME` and `TIMESTAMP` columns SHALL be read in the column's unit and
converted as its values are (nanoseconds rounded); a bound outside the
type's range SHALL NOT skip anything. Statistics of `BYTEA` columns SHALL
compare byte by byte as unsigned numbers, as `BYTEA` values do. Statistics
of `INT96` columns SHALL NOT be used (their order is undefined in the
Parquet format), nor those of list columns (they describe the elements, not
the lists).

Fixtures for this requirement (in `testdata/`): `pruning.parquet`, 2,000 rows
in two row groups of 1,000, uncompressed, with statistics: `n INT64
REQUIRED` 0 to 1999 in order; `s STRING` `'v'` followed by `n` as five digits;
`d DOUBLE` `n * 0.5`; `x DECIMAL(38,10)` (`FIXED_LEN_BYTE_ARRAY`) equal to
`n`; `b BOOLEAN` `n < 1000`; `z INT32` `n` for `n < 1000`, else NULL; `t INT16` `n - 1000`; `u UINT32`
`n + 2147483648`; `ul UINT64` `n + 9223372036854775808`; `f FLOAT`
`n * 0.5`; `dt DATE` `2024-01-01` plus `n` days; `ts TIMESTAMP(MILLIS)` (not
adjusted to UTC) `2024-01-01 00:00:00` plus `n` hours; `tm TIME(MICROS)`
(not adjusted to UTC) `n` seconds after midnight; `bin BYTE_ARRAY`
(no annotation) `n` as two bytes, big-endian. After
writing, the bytes of every column chunk of the second row group are
overwritten with `0xAB`, so reading any of them fails with category `io`,
while the footer and its statistics are intact. `garbage/good.parquet`
holds `n INT64` with rows `(1)`, `(2)`, `(3)`; `garbage/broken.parquet` has
the same schema and a valid footer, but its column chunk bytes are
overwritten with `0xAB`.

#### Scenario: Comparisons skip a row group
- **WHEN** the queries `SELECT n FROM 'testdata/pruning.parquet' WHERE n < 3` and `SELECT n FROM 'testdata/pruning.parquet' WHERE 3 > n` are executed
- **THEN** each returns `(0)`, `(1)`, `(2)` in that order

#### Scenario: Ranges skip a row group
- **WHEN** the query `SELECT n FROM 'testdata/pruning.parquet' WHERE n >= 5 AND n <= 7` is executed
- **THEN** the result rows are `(5)`, `(6)`, `(7)` in that order

#### Scenario: Every column type skips a row group
- **WHEN** the queries `SELECT n FROM 'testdata/pruning.parquet' WHERE s < 'v00002'`, `... WHERE d <= 0.5`, `... WHERE x = 1`, `... WHERE b = true AND n > 997` and `... WHERE z IS NOT NULL AND n > 997` (all over `'testdata/pruning.parquet'`) are executed
- **THEN** they return `(0)`, `(1)`; `(0)`, `(1)`; `(1)`; `(998)`, `(999)`; and `(998)`, `(999)` respectively

#### Scenario: BETWEEN and IN skip a row group
- **WHEN** the queries `SELECT n FROM 'testdata/pruning.parquet' WHERE n BETWEEN 5 AND 7`, `... WHERE n IN (2, 1)`, `... WHERE n IN (1, NULL)` and `... WHERE n IN (NULL)` (all over `'testdata/pruning.parquet'`) are executed
- **THEN** they return `(5)`, `(6)`, `(7)`; `(1)`, `(2)`; `(1)`; and zero rows respectively

#### Scenario: Negated and partial BETWEEN and IN read every row group
- **WHEN** the queries `SELECT n FROM 'testdata/pruning.parquet' WHERE n NOT BETWEEN 5 AND 1999`, `... WHERE n IN (1, 1500)` and `... WHERE n NOT IN (1000, 1999)` (all over `'testdata/pruning.parquet'`) are executed
- **THEN** each fails with category `io`

#### Scenario: A widened column skips a row group
- **WHEN** the query `SELECT n FROM 'testdata/pruning.parquet' WHERE n < 2.5` is executed
- **THEN** the result rows are `(0)`, `(1)`, `(2)` in that order

#### Scenario: OR skips only when every branch does
- **WHEN** the queries `SELECT n FROM 'testdata/pruning.parquet' WHERE n < 2 OR n > 1000000` and `SELECT n FROM 'testdata/pruning.parquet' WHERE n < 2 OR n = 1500` are executed
- **THEN** the first returns `(0)`, `(1)`, and the second fails with category `io`

#### Scenario: Other conditions read every row group
- **WHEN** the queries `SELECT n FROM 'testdata/pruning.parquet' WHERE n + 0 < 3`, `... WHERE NOT (n >= 3)` and `... WHERE n = 1500` (all over `'testdata/pruning.parquet'`) are executed
- **THEN** each fails with category `io`

#### Scenario: A condition on filename skips files
- **WHEN** the queries `SELECT n FROM read_parquet('testdata/garbage/*.parquet') WHERE filename = 'testdata/garbage/good.parquet'` and `SELECT n FROM read_parquet('testdata/garbage/*.parquet')` are executed
- **THEN** the first returns `(1)`, `(2)`, `(3)` in that order, and the second fails with category `io` and a message containing `broken.parquet`

#### Scenario: Date and time columns skip a row group
- **WHEN** the queries `SELECT n FROM 'testdata/pruning.parquet' WHERE dt < DATE '2024-01-03'`, `... WHERE ts < '2024-01-01 02:00'`, `... WHERE tm <= TIME '00:00:01'`, `... WHERE dt < TIMESTAMP '2024-01-02 12:00'` and `... WHERE dt BETWEEN '2023-12-01' AND '2024-01-02'` (all over `'testdata/pruning.parquet'`) are executed
- **THEN** each returns `(0)`, `(1)` in that order

#### Scenario: Small, unsigned and float columns skip a row group
- **WHEN** the queries `SELECT n FROM 'testdata/pruning.parquet' WHERE t < -998`, `... WHERE u < 2147483650`, `... WHERE ul <= 9223372036854775809` and `... WHERE f <= 0.5` (all over `'testdata/pruning.parquet'`) are executed
- **THEN** each returns `(0)`, `(1)` in that order

#### Scenario: Binary columns skip a row group
- **WHEN** the queries `SELECT n FROM 'testdata/pruning.parquet' WHERE bin < X'0002'` and `... WHERE bin BETWEEN '\x0001' AND '\x0002'` (over `'testdata/pruning.parquet'`) are executed
- **THEN** they return `(0)`, `(1)`; and `(1)`, `(2)` respectively

#### Scenario: LIKE with a literal prefix skips a row group
- **WHEN** the queries `SELECT n FROM 'testdata/pruning.parquet' WHERE s LIKE 'v0099%'`, `SELECT count(*) FROM 'testdata/pruning.parquet' WHERE s LIKE 'v00%'`, `SELECT n FROM 'testdata/pruning.parquet' WHERE s LIKE 'v0000_'`, `SELECT n FROM 'testdata/pruning.parquet' WHERE s LIKE 'v00001'` and `SELECT n FROM 'testdata/pruning.parquet' WHERE s LIKE 'v0!_%' ESCAPE '!' OR n = 3` are executed
- **THEN** the first returns `(990)` to `(999)` (10 rows in order), the second `(1000)`, the third `(0)` to `(9)` (10 rows in order), the fourth `(1)`, and the fifth `(3)`

#### Scenario: Other pattern conditions read every row group
- **WHEN** the queries `SELECT n FROM 'testdata/pruning.parquet' WHERE s LIKE '%00001'`, `... WHERE s NOT LIKE 'v01%'`, `... WHERE s ILIKE 'V0000%'` and `... WHERE s LIKE '_0000%'` (all over `'testdata/pruning.parquet'`) are executed
- **THEN** each fails with category `io`
