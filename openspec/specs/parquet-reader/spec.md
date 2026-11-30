# parquet-reader Specification

## Purpose
Querying Parquet files directly with SQL: by quoted path in `FROM` and through
the `read_parquet(path_or_glob)` table function, including empty files, NULLs
and failure cases.

Fixtures referenced below live in `testdata/` (regenerate with `just testdata`):
- `people.parquet`: columns `id INTEGER NOT NULL`, `name VARCHAR`, `age INTEGER`;
  rows `(1, 'alice', 34)`, `(2, 'bob', NULL)`, `(3, 'carol', 27)`.
- `empty.parquet`: same schema as `people.parquet`, zero rows.
- `sales/part-0.parquet`: columns `region VARCHAR`, `amount INTEGER`; rows `('eu', 10)`, `('us', 20)`.
- `sales/part-1.parquet`: same schema; row `('eu', 5)`.
- `not_parquet.parquet`: a plain text file, not valid Parquet.

Relative paths are resolved against the process's working directory.

## Requirements
### Requirement: Query a Parquet file by path
The system SHALL accept a quoted file path ending in `.parquet` in the `FROM`
clause and read that file as a table whose columns, types and nullability come
from the file's schema.

#### Scenario: Select all rows
- **WHEN** the query `SELECT id, name, age FROM 'testdata/people.parquet' ORDER BY id` is executed
- **THEN** the result rows are `(1, 'alice', 34)`, `(2, 'bob', NULL)`, `(3, 'carol', 27)`

#### Scenario: Filter on a nullable column
- **WHEN** the query `SELECT name FROM 'testdata/people.parquet' WHERE age IS NULL` is executed
- **THEN** the result is the single row `('bob')`

#### Scenario: Expressions on file columns
- **WHEN** the query `SELECT upper(name) AS n, age + 1 AS next FROM 'testdata/people.parquet' WHERE id = 1` is executed
- **THEN** the result is the single row `('ALICE', 35)`

#### Scenario: Empty file
- **WHEN** the query `SELECT id, name FROM 'testdata/empty.parquet'` is executed
- **THEN** the result has columns `id` and `name` and zero rows

### Requirement: read_parquet table function
The system SHALL provide a table function `read_parquet(path)` where `path` is a
file path or a glob pattern (`*`, `?`, `**`). All matched files SHALL be read as
one table; matched files MUST share the same schema.

#### Scenario: Single file
- **WHEN** the query `SELECT COUNT(*) AS n FROM read_parquet('testdata/people.parquet')` is executed
- **THEN** the result is the single row `(3)`

#### Scenario: Glob over several files
- **WHEN** the query `SELECT region, SUM(amount) AS total FROM read_parquet('testdata/sales/*.parquet') GROUP BY region ORDER BY region` is executed
- **THEN** the result rows are `('eu', 15)`, `('us', 20)`

#### Scenario: Glob matches no files
- **WHEN** the query `SELECT * FROM read_parquet('testdata/nothing/*.parquet')` is executed
- **THEN** an error with category `io` is returned and its message contains `testdata/nothing/*.parquet`

#### Scenario: Wrong argument type
- **WHEN** the query `SELECT * FROM read_parquet(42)` is executed
- **THEN** an error with category `binding` is returned and its message contains `read_parquet`

### Requirement: Parquet read failures
Reading a missing or invalid Parquet file SHALL fail with category `io`.

#### Scenario: Missing file
- **WHEN** the query `SELECT * FROM 'testdata/does_not_exist.parquet'` is executed
- **THEN** an error with category `io` is returned and its message contains `does_not_exist.parquet`

#### Scenario: Missing file through read_parquet
- **WHEN** the query `SELECT * FROM read_parquet('testdata/does_not_exist.parquet')` is executed
- **THEN** an error with category `io` is returned and its message contains `does_not_exist.parquet`

#### Scenario: File is not Parquet
- **WHEN** the query `SELECT * FROM read_parquet('testdata/not_parquet.parquet')` is executed
- **THEN** an error with category `io` is returned and its message contains `parquet` (case-insensitive)

