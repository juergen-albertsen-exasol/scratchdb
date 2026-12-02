## MODIFIED Requirements

### Requirement: Row-group pruning
The system SHALL NOT read a row group (or a whole file) when the statistics
in the file's footer prove that no row of it satisfies the query's `WHERE`
condition; results SHALL be the same as when every row group is read.
Statistics SHALL be used for conditions of these forms on a column `c` and
a constant `k`: `c = k`, `c < k`, `c <= k`, `c > k`, `c >= k` (either side),
`c IS NULL`, `c IS NOT NULL`, `c BETWEEN k1 AND k2` (as `c >= k1 AND
c <= k2`), and `c IN (k1, ..., kn)` (skipping when every non-NULL `ki`
would skip as `c = ki`, so a list of only NULLs always skips), where
`c` may be converted only to a wider type of the same order (an integer to
a wider integer, a decimal or a double); a conjunction (`AND`) SHALL skip a
row group when any of its parts does, a disjunction (`OR`) only when every
branch does. Other conditions (arithmetic or functions on a column, two
columns, `NOT`, `NOT BETWEEN`, `NOT IN`, `IN` with a non-constant item)
SHALL NOT skip row groups. A condition on `filename` of the
forms above SHALL skip whole files. The statistics used SHALL be a column
chunk's `min_value`, `max_value` and `null_count`; the deprecated `min` and
`max` SHALL be used only for `BOOLEAN`, `INT32` and `INT64` columns; a
`DOUBLE` bound that is NaN SHALL NOT skip anything, and -0.0 and +0.0 SHALL
count as equal.

Fixtures for this requirement (in `testdata/`): `pruning.parquet`, 2,000 rows
in two row groups of 1,000, uncompressed, with statistics: `n INT64
REQUIRED` 0 to 1999 in order; `s STRING` `'v'` followed by `n` as five digits;
`d DOUBLE` `n * 0.5`; `x DECIMAL(38,10)` (`FIXED_LEN_BYTE_ARRAY`) equal to
`n`; `b BOOLEAN` `n < 1000`; `z INT32` `n` for `n < 1000`, else NULL. After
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

### Requirement: Skipping files by partition value
The system SHALL NOT read a file's row groups when its partition values
prove that no row of it satisfies the query's `WHERE` condition; results
SHALL be the same as when every file is read. A partition column SHALL be
treated as a column whose every value in the file is the file's partition
value (NULL in every row where the value is NULL or the path lacks the key),
for the condition forms of "Row-group pruning": a column compared with a
constant (`=`, `<`, `<=`, `>`, `>=`, either side), `IS NULL`, `IS NOT NULL`,
`BETWEEN` and `IN` with constants,
joined by `AND` (skipping when any part does) and `OR` (only when every
branch does). Other conditions on partition columns SHALL NOT skip files.
The footers of skipped files are still read.

Fixtures for this requirement (in `testdata/hive/garbage/`):
`year=2024/good.parquet` holds `n INT64` with rows `(1)`, `(2)`, `(3)`;
`year=2025/broken.parquet` and `nokey/broken.parquet` have the same schema
and a valid footer, but their column chunk bytes are overwritten with
`0xAB`, so reading them fails with category `io`.

#### Scenario: A partition condition skips files
- **WHEN** the queries `SELECT n FROM 'testdata/hive/garbage/*/*.parquet' WHERE year = 2024`, `... WHERE year < 2025` and `... WHERE 2024 >= year AND n > 1` (same table) are executed
- **THEN** they return `(1)`, `(2)`, `(3)`; `(1)`, `(2)`, `(3)`; and `(2)`, `(3)`, each in that order

#### Scenario: BETWEEN and IN on partition columns skip files
- **WHEN** the queries `SELECT n FROM 'testdata/hive/garbage/*/*.parquet' WHERE year BETWEEN 2020 AND 2024` and `... WHERE year IN (2024, 2030)` (same table) are executed
- **THEN** each returns `(1)`, `(2)`, `(3)` in that order

#### Scenario: NULL partition values skip files
- **WHEN** the queries `SELECT n FROM 'testdata/hive/garbage/*/*.parquet' WHERE year IS NULL AND year IS NOT NULL` and `SELECT n FROM 'testdata/hive/garbage/*/*.parquet' WHERE (year IS NULL OR year = 2024) AND year IS NOT NULL` are executed
- **THEN** the first returns zero rows, and the second returns `(1)`, `(2)`, `(3)` in that order

#### Scenario: Other conditions read every file
- **WHEN** the queries `SELECT n FROM 'testdata/hive/garbage/*/*.parquet' WHERE year + 0 = 2024`, `... WHERE year = 2024 OR n = 5`, `... WHERE NOT (year <> 2024)`, `... WHERE year IN (2024, 2025)` and `SELECT n FROM 'testdata/hive/garbage/*/*.parquet'` (same table) are executed
- **THEN** each fails with category `io` and a message containing `broken.parquet`

## ADDED Requirements

### Requirement: LIMIT stops reading
A query with a `LIMIT` and without `ORDER BY` SHALL stop reading Parquet data once
the limit is reached: no further row groups or files are read, so their
read errors cannot occur. A query that sorts SHALL read every row group the
filter does not prune, even with a `LIMIT`. This holds through derived
tables.

#### Scenario: LIMIT stops before a broken row group
- **WHEN** `SELECT n FROM 'testdata/pruning.parquet' LIMIT 3`, `SELECT n FROM 'testdata/pruning.parquet' OFFSET 998 LIMIT 2`, `SELECT n FROM 'testdata/pruning.parquet' WHERE n % 100 = 0 LIMIT 10` and `SELECT n * 2 AS m FROM (SELECT n FROM 'testdata/pruning.parquet' LIMIT 2) AS s` are executed
- **THEN** they return `(0)`, `(1)`, `(2)`; `(998)`, `(999)`; the ten rows `(0)`, `(100)`, ..., `(900)`; and `(0)`, `(2)`, each in that order

#### Scenario: Reading past the limit's rows fails
- **WHEN** `SELECT n FROM 'testdata/pruning.parquet' LIMIT 1001` and `SELECT n FROM 'testdata/pruning.parquet' ORDER BY n LIMIT 3` are executed
- **THEN** each fails with category `io`
