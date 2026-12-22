## MODIFIED Requirements

### Requirement: Errors as gRPC status
A failed call SHALL fail with a gRPC status whose message is the error as
the CLI renders it, `Error [<category>]: <message>`, followed by
`\nHint: <hint>` when the error has a hint. The status code SHALL be
determined by the category:
- `syntax`, `binding`, `type`, `execution` and `io` → `INVALID_ARGUMENT`;
- `constraint` → `FAILED_PRECONDITION`;
- `permission` → `PERMISSION_DENIED`;
- `conflict` → `ABORTED` (a concurrent transaction's change: retrying may
  succeed; the category did not exist when the reference was written);
- `cancelled` → `CANCELLED` (a statement stopped while it ran: by its
  timeout, and with later steps by `KILL QUERY` or the client);
- `resources` → `RESOURCE_EXHAUSTED`;
- `internal` → `INTERNAL`.

Errors SHALL NOT end the session.

#### Scenario: Error categories as status codes
- **WHEN** a client executes, one by one, `SELEC 1`, `SELECT foo`, `SELECT CAST('abc' AS INTEGER)`, `SELECT 1 / 0`, `SELECT * FROM 'testdata/does_not_exist.parquet'`
- **THEN** each call fails with `INVALID_ARGUMENT` and messages starting with `Error [syntax]:`, `Error [binding]:`, `Error [type]:`, `Error [execution]:` and `Error [io]:`, the second message contains `foo`, the fourth contains `Hint:` and `NULLIF`, and afterwards `SELECT 1 AS a` with the same token returns the single row `1`

#### Scenario: Constraint errors
- **WHEN** a client executes `CREATE TABLE nn (id INTEGER NOT NULL)` and `INSERT INTO nn VALUES (NULL)`
- **THEN** the insert fails with `FAILED_PRECONDITION` and a message starting with `Error [constraint]:` and containing `id`

#### Scenario: Conflict errors
- **WHEN** token A executes `BEGIN` and `CREATE TABLE c (a INTEGER)`; token B executes `BEGIN` and `CREATE TABLE c (b INTEGER)`; token A executes `COMMIT`; token B executes `COMMIT`
- **THEN** token B's `COMMIT` fails with `ABORTED` and a message starting with `Error [conflict]:`

#### Scenario: Resources errors
- **WHEN** a client executes `SET GLOBAL memory_limit = '8MiB'` and `SELECT length(string_agg(generate_series::VARCHAR, ',')) AS n FROM generate_series(1, 5000000)` (one string of about 39 MB)
- **THEN** the query fails with `RESOURCE_EXHAUSTED` and a message containing `memory limit`, and after `RESET GLOBAL memory_limit` the token's `SELECT 1 AS a` returns the single row `1`

#### Scenario: Permission errors
- **WHEN** a client signed in as `scratchdb` executes `CREATE USER alice PASSWORD 'pw'` and `CREATE TABLE t (a INTEGER)`, and a client signed in as `alice` executes `SELECT * FROM t`, then `SELECT 1 AS a`
- **THEN** the query fails with `PERMISSION_DENIED` and a message starting with `Error [permission]:` and containing `t`, and `SELECT 1 AS a` returns the single row `1`

#### Scenario: Cancelled errors
- **WHEN** a client executes `SET statement_timeout = '50ms'` and `SELECT count(*) FROM range(10000000000)`, then `RESET statement_timeout` and `SELECT 1 AS a`
- **THEN** the query fails with `CANCELLED` and a message starting with `Error [cancelled]:` and containing `statement timeout`, and `SELECT 1 AS a` returns the single row `1`

#### Scenario: A stream its client does not read
- **WHEN** a client executes `SET statement_timeout = '200ms'`, asks for `SELECT range FROM range(100000000)` with `GetFlightInfo`, waits one second, and then reads its ticket with `DoGet`
- **THEN** the stream ends with `CANCELLED` and a message containing `statement timeout`, after the batches sent before the timeout
