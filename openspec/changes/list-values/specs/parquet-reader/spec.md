## MODIFIED Requirements

### Requirement: read_parquet table function
The system SHALL provide a table function `read_parquet(path)` in `FROM`,
where `path` is one string literal, a file path or a glob pattern (see
"Parquet file sets"), or a list literal of such string literals
(`read_parquet(['a.parquet', 'b/*.parquet'])`). All matched files SHALL
be read as one table (see "Combining file schemas"): for a list, the files
of each element in the order "Parquet file sets" gives, elements in the
order written, a file matched by two elements read twice (as DuckDB
does). The file name need not end in `.parquet`. Without an alias the
table SHALL be named `read_parquet`; it MAY be followed by `[AS] alias`
and a column list as a quoted path can. Any other argument (another type,
NULL, an expression that is not a string literal, an empty list, a list
with an element that is not a string literal, none or more than one
argument) SHALL fail with category `binding` and a message containing
`read_parquet`.

#### Scenario: Single file
- **WHEN** the query `SELECT id, name FROM read_parquet('testdata/people.parquet') WHERE age IS NOT NULL` is executed
- **THEN** the result rows are `(1, 'alice')`, `(3, 'carol')` in that order

#### Scenario: Glob over several files
- **WHEN** the query `SELECT region, amount FROM read_parquet('testdata/sales/*.parquet')` is executed
- **THEN** the result rows are `('eu', 10)`, `('us', 20)`, `('eu', 5)` in that order

#### Scenario: Count over a single file
- **WHEN** the query `SELECT COUNT(*) AS n FROM read_parquet('testdata/people.parquet')` is executed
- **THEN** the result is the single row `(3)`

#### Scenario: Aggregate over a glob
- **WHEN** the query `SELECT region, SUM(amount) AS total FROM read_parquet('testdata/sales/*.parquet') GROUP BY region ORDER BY region` is executed
- **THEN** the result rows are `('eu', 15)`, `('us', 20)`

#### Scenario: Table named read_parquet
- **WHEN** the query `SELECT read_parquet.name FROM read_parquet('testdata/people.parquet') WHERE id = 2` is executed
- **THEN** the result is the single row `('bob')`

#### Scenario: Alias
- **WHEN** the query `SELECT s.amount FROM read_parquet('testdata/sales/*.parquet') AS s WHERE s.region = 'us'` is executed
- **THEN** the result is the single row `(20)`

#### Scenario: Any file name
- **WHEN** the query `SELECT name FROM read_parquet('testdata/upper_ext.PARQUET') WHERE id = 3` is executed
- **THEN** the result is the single row `('carol')`

#### Scenario: A list of paths
- **WHEN** the queries `SELECT count(*) AS n FROM read_parquet(['testdata/people.parquet', 'testdata/sales/*.parquet', 'testdata/people.parquet'])` and `SELECT name FROM read_parquet(['testdata/upper_ext.PARQUET', 'testdata/people.parquet']) WHERE id = 1` are executed
- **THEN** the first returns `(9)` and the second `('alice')`, `('alice')` in that order

#### Scenario: Wrong lists
- **WHEN** the queries `SELECT * FROM read_parquet([])`, `SELECT * FROM read_parquet(['testdata/people.parquet', NULL])` and `SELECT * FROM read_parquet([1])` are executed
- **THEN** each returns an error with category `binding` whose message contains `read_parquet`

#### Scenario: Wrong argument type
- **WHEN** the query `SELECT * FROM read_parquet(42)` is executed
- **THEN** an error with category `binding` is returned and its message contains `read_parquet`

#### Scenario: NULL argument
- **WHEN** the query `SELECT * FROM read_parquet(NULL)` is executed
- **THEN** an error with category `binding` is returned and its message contains `read_parquet`

#### Scenario: Wrong number of arguments
- **WHEN** the queries `SELECT * FROM read_parquet()` and `SELECT * FROM read_parquet('testdata/people.parquet', 'testdata/empty.parquet')` are executed
- **THEN** each returns an error with category `binding` whose message contains `read_parquet`
