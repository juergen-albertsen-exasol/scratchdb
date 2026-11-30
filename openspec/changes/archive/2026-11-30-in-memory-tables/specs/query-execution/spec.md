## MODIFIED Requirements

### Requirement: Categorized errors
Every failed statement SHALL produce an error with exactly one category from
`syntax`, `binding`, `type`, `execution`, `io`, `constraint`, `internal`, and a
message. Messages that concern a named object (table, column, file) SHALL
contain that name. A failed statement SHALL NOT return a partial result.

#### Scenario: Syntax error
- **WHEN** the statement `SELEC 1` is executed
- **THEN** an error with category `syntax` is returned

#### Scenario: Unknown column
- **WHEN** the query `SELECT foo` is executed
- **THEN** an error with category `binding` is returned and its message contains `foo`

#### Scenario: Unknown table
- **WHEN** the query `SELECT * FROM missing_table` is executed
- **THEN** an error with category `binding` is returned and its message contains `missing_table`

#### Scenario: Invalid cast
- **WHEN** the query `SELECT CAST('abc' AS INTEGER)` is executed
- **THEN** an error with category `type` is returned and its message contains `abc`

#### Scenario: Division by zero
- **WHEN** the query `SELECT x / 0 FROM (VALUES (1)) AS t(x)` is executed
- **THEN** an error with category `execution` is returned and its message contains `zero` (case-insensitive)

#### Scenario: Constraint violation
- **WHEN** `CREATE TABLE t (id INTEGER NOT NULL)` and then `INSERT INTO t VALUES (NULL)` are executed
- **THEN** the insert fails with category `constraint` and its message contains `id`
