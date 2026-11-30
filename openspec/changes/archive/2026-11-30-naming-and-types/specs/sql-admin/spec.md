## MODIFIED Requirements

### Requirement: Describe a Parquet source
`DESCRIBE` SHALL accept a quoted Parquet path or a `read_parquet(...)` call and
return one row per column in file order, with columns `column_name`,
`data_type` and `is_nullable` (`'YES'` or `'NO'`). `data_type` SHALL use the
SQL type names defined by the `sql-types` capability.

#### Scenario: Describe a file
- **WHEN** `DESCRIBE 'testdata/people.parquet'` is executed (fixture as defined in the parquet-reader spec)
- **THEN** the rows are `('id', 'INTEGER', 'NO')`, `('name', 'VARCHAR', 'YES')`, `('age', 'INTEGER', 'YES')` in that order

#### Scenario: Describe a glob
- **WHEN** `DESCRIBE read_parquet('testdata/sales/*.parquet')` is executed
- **THEN** the `column_name`/`data_type` pairs are `('region', 'VARCHAR')`, `('amount', 'INTEGER')` in that order

#### Scenario: Describe a missing file
- **WHEN** `DESCRIBE 'testdata/does_not_exist.parquet'` is executed
- **THEN** an error with category `io` is returned and its message contains `does_not_exist.parquet`

## ADDED Requirements

### Requirement: Describe a table by name
The system SHALL support `DESCRIBE <name>`, where `<name>` is an optionally
qualified table or view name, returning the same columns as describing a Parquet source, using SQL type
names. An unknown name SHALL fail with category `binding` and a message
containing the name.

#### Scenario: Describe an information_schema view
- **WHEN** `DESCRIBE information_schema.tables` is executed
- **THEN** the result contains the row with `column_name = 'table_name'` and `data_type = 'VARCHAR'`

#### Scenario: Describe an unknown table
- **WHEN** `DESCRIBE no_such_table` is executed
- **THEN** an error with category `binding` is returned and its message contains `no_such_table`
