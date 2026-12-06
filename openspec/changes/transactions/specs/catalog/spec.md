## MODIFIED Requirements

### Requirement: Shared database
All sessions of one database SHALL share its catalog: tables, views and
schemas created in any session SHALL be visible to every session of that
database as soon as the statement creating them commits (at once outside a
transaction, at `COMMIT` inside one; capability `transactions`). Settings changed with `SET` SHALL remain per session.

#### Scenario: Table visible in another session
- **WHEN** session A executes `CREATE TABLE shared (a INTEGER)` and `INSERT INTO shared VALUES (1)`, and session B of the same database executes `SELECT a FROM shared`
- **THEN** session B gets the row `(1)`

#### Scenario: Schemas and views visible in another session
- **WHEN** session A executes `CREATE SCHEMA s` and `CREATE VIEW s.v AS SELECT 1 AS one`, and session B of the same database executes `SELECT one FROM s.v`
- **THEN** session B gets the row `(1)`

#### Scenario: Settings stay per session
- **WHEN** session A executes `SET TimeZone = 'UTC'` and session B of the same database executes `SET TimeZone = 'Europe/Berlin'`, then session A executes `SHOW TimeZone`
- **THEN** session A gets the value `UTC`
