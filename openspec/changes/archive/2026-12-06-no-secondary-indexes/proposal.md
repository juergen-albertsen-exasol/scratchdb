## Why

scratchdb will have no general-purpose secondary indexes (decided
2026-12-05, "No secondary indexes" in `ROADMAP.md`): columnar scans and
skipping data by statistics replace them. Today `CREATE INDEX` fails with
`CREATE INDEX statements are not supported yet`, which promises a feature
we decided not to build. ORMs and migration tools emit `CREATE INDEX`
without asking, so the error should say plainly that scratchdb has no
such indexes and what to use instead.

## What Changes

- `CREATE [OR REPLACE] [UNIQUE] INDEX ...` and `DROP INDEX ...` fail with
  category `syntax`, the message `scratchdb has no secondary indexes`
  (prefixed by the statement), and a hint pointing to `PRIMARY KEY` and
  `UNIQUE` in `CREATE TABLE`. The rest of the statement is not checked.
- Nothing else changes; the statement is never accepted and ignored.

## Capabilities

### New Capabilities

None.

### Modified Capabilities

- `table-storage`: a requirement that index statements are refused.

## Non-goals

- Index providers (`CREATE INDEX ... USING <method>` from extensions,
  after step 10.2); that step will modify this requirement.
- Skipping `CREATE INDEX` in the SQLite sqllogictest corpus; its files
  keep listing these records as known failures.
