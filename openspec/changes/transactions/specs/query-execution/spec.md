## MODIFIED Requirements

### Requirement: Categorized errors
Every failed statement SHALL produce an error with exactly one category from
`syntax`, `binding`, `type`, `execution`, `io`, `constraint`, `conflict`,
`resources`, `internal`, and a message, and MAY carry a hint that says how to avoid the
error. Messages that concern a named object (table, column, function, type)
SHALL contain that name. A failed statement SHALL NOT
return a partial result. Running out of memory SHALL fail with category
`resources`; a defect in scratchdb itself SHALL be reported with category
`internal` rather than ending the process where it can be caught. A
transaction that cannot commit because of a concurrent transaction's change
SHALL fail with category `conflict` (capability `transactions`), which means
that retrying the transaction may succeed.

#### Scenario: Syntax error
- **WHEN** the statement `SELEC 1` is executed
- **THEN** an error with category `syntax` is returned

#### Scenario: Unterminated string
- **WHEN** the statement `SELECT 'abc` is executed
- **THEN** an error with category `syntax` is returned

#### Scenario: Unknown column
- **WHEN** the query `SELECT foo` is executed
- **THEN** an error with category `binding` is returned and its message contains `foo`

#### Scenario: Unknown table
- **WHEN** the query `SELECT * FROM missing_table` is executed
- **THEN** an error with category `binding` is returned and its message contains `missing_table`

#### Scenario: No partial result
- **WHEN** `SELECT 10 / x AS q FROM (VALUES (5), (0), (2)) AS t(x)` is executed
- **THEN** an error with category `execution` is returned and no rows are returned

#### Scenario: Constraint violation
- **WHEN** `CREATE TABLE t (id INTEGER NOT NULL)` and `INSERT INTO t VALUES (NULL)` are executed
- **THEN** the insert fails with category `constraint` and a message containing `id`

#### Scenario: Conflict
- **WHEN** session A executes `BEGIN` and `CREATE TABLE c (a INTEGER)`, session B executes `CREATE TABLE c (b INTEGER)`, and session A executes `COMMIT`
- **THEN** the commit fails with category `conflict` and a message containing `c`

### Requirement: Clock functions
The system SHALL provide the clock functions of PostgreSQL and DuckDB
(decided 2026-12-03):

| Function | Type | Value |
|---|---|---|
| `current_timestamp`, `now()` | `TIMESTAMP WITH TIME ZONE` | the instant the transaction started |
| `localtimestamp` | `TIMESTAMP` | that instant's local time in the session's time zone |
| `current_date` | `DATE` | that instant's local date in the session's time zone |

The instant SHALL be read from the operating system's clock once per
transaction, in microseconds, when the transaction begins: at `BEGIN`, or,
outside a transaction, when the statement starts (decided 2026-12-06, as
PostgreSQL and DuckDB). Every use in a transaction (every statement, row
and subquery) sees the same value; the local values follow the session's
time zone at the moment they are evaluated. `current_timestamp`, `localtimestamp` and `current_date` are
written without parentheses, as in the SQL standard, `now` with empty
parentheses; names match case-insensitively. A column, alias or CTE
column of the same name SHALL take precedence over `current_date`,
`current_timestamp` and `localtimestamp`, as in DuckDB 2.0.1 (tested;
PostgreSQL reserves the words). `now` with arguments SHALL fail with
category `binding` and a message containing `now`.

#### Scenario: Types of the clock functions
- **WHEN** `SELECT typeof(current_timestamp), typeof(now()), typeof(localtimestamp), typeof(current_date), typeof(CURRENT_TIMESTAMP)` is executed
- **THEN** the row is `('TIMESTAMP WITH TIME ZONE', 'TIMESTAMP WITH TIME ZONE', 'TIMESTAMP', 'DATE', 'TIMESTAMP WITH TIME ZONE')`

#### Scenario: One instant per statement
- **WHEN** `SELECT count(DISTINCT now()) AS a, min(now() = current_timestamp) AS b, min(CAST(now() AS DATE) = current_date) AS c, min(localtimestamp = CAST(now() AS TIMESTAMP)) AS d, min((SELECT now()) = now()) AS e FROM (VALUES (1), (2), (3)) AS t(x)` is executed
- **THEN** the row is `(1, true, true, true, true)`

#### Scenario: The clock is read
- **WHEN** `SELECT now() > TIMESTAMPTZ '2026-01-01 00:00:00+00' AND now() < TIMESTAMPTZ '2200-01-01 00:00:00+00'` is executed
- **THEN** the result is `(true)`

#### Scenario: Local values follow the session's time zone
- **WHEN** `SET TimeZone = '+14:00'` and `SELECT localtimestamp - (now() AT TIME ZONE 'UTC') AS a`, then `SET TimeZone = '-12:00'` and the same query are executed
- **THEN** the first returns `('14:00:00')` and the second `('-12:00:00')`

#### Scenario: Columns take precedence
- **WHEN** `SELECT current_date, current_timestamp FROM (VALUES (1, 2)) AS t(current_date, current_timestamp)` and `SELECT now(1)` are executed
- **THEN** the first returns `(1, 2)`; the second fails with category `binding` and a message containing `now`

#### Scenario: One instant per transaction
- **WHEN** `BEGIN`, `CREATE TABLE c AS SELECT now() AS t, current_date AS d`, `SELECT count(*) FROM 'testdata/dictionary_fallback.parquet'`, `SELECT t = now() AS a, d = current_date AS b FROM c` and `ROLLBACK` are executed
- **THEN** the last select returns `(true, true)`
