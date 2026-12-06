## ADDED Requirements

### Requirement: No secondary indexes
scratchdb SHALL refuse `CREATE [OR REPLACE] [UNIQUE] INDEX` and `DROP INDEX`
statements, whatever follows the word `INDEX`, with category `syntax`, a
message containing `no secondary indexes`, and a hint naming `PRIMARY KEY`
and `UNIQUE`. Such a statement SHALL change nothing.

#### Scenario: CREATE INDEX is refused
- **WHEN** `CREATE TABLE t (a INTEGER)`, `CREATE INDEX i ON t (a)` and `SELECT count(*) FROM t` are executed
- **THEN** the second fails with category `syntax`, the message `CREATE INDEX: scratchdb has no secondary indexes` and a hint containing `PRIMARY KEY` and `UNIQUE`, and the third returns `0`

#### Scenario: Every form of index statement is refused
- **WHEN** `CREATE UNIQUE INDEX i ON t (a)`, `CREATE INDEX IF NOT EXISTS i ON t (a)`, `CREATE OR REPLACE INDEX i ON t (a)`, `CREATE INDEX i ON t USING hnsw (a)`, `CREATE INDEX`, `DROP INDEX i` and `DROP INDEX IF EXISTS i` are executed
- **THEN** each fails with category `syntax` and a message containing `no secondary indexes`
