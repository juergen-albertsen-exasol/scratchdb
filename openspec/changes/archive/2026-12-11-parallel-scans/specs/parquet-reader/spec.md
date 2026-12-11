## MODIFIED Requirements

### Requirement: LIMIT stops reading
A query with a `LIMIT` and without `ORDER BY` SHALL stop reading Parquet data once
the limit is reached: no further files are opened and no further row
groups are handed to threads. Row groups that other threads read ahead
of the limit's rows (see "Parallel execution" in the `query-execution`
spec) SHALL NOT report their read errors, so the result is the one of a
single thread. A query that sorts SHALL read every row group the
filter does not prune, even with a `LIMIT`. This holds through derived
tables.

#### Scenario: LIMIT stops before a broken row group
- **WHEN** `SELECT n FROM 'testdata/pruning.parquet' LIMIT 3`, `SELECT n FROM 'testdata/pruning.parquet' OFFSET 998 LIMIT 2`, `SELECT n FROM 'testdata/pruning.parquet' WHERE n % 100 = 0 LIMIT 10` and `SELECT n * 2 AS m FROM (SELECT n FROM 'testdata/pruning.parquet' LIMIT 2) AS s` are executed, at `threads` 1 and at 4
- **THEN** they return `(0)`, `(1)`, `(2)`; `(998)`, `(999)`; the ten rows `(0)`, `(100)`, ..., `(900)`; and `(0)`, `(2)`, each in that order

#### Scenario: Reading past the limit's rows fails
- **WHEN** `SELECT n FROM 'testdata/pruning.parquet' LIMIT 1001` and `SELECT n FROM 'testdata/pruning.parquet' ORDER BY n LIMIT 3` are executed
- **THEN** each fails with category `io`
