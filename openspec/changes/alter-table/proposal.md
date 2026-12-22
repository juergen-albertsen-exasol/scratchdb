## Why

A table's definition is fixed once it is created: a column cannot be
added, dropped, renamed or retyped, a default or `NOT NULL` cannot be
changed, and a key cannot be added after loading. The only way out is
`CREATE TABLE ... AS` and a swap, which loses keys, defaults, owners and
grants, and rewrites every row. Step 20 of `ROADMAP.md` makes table
definitions changeable, in memory and in a data directory, and makes the
result checkable: `DESCRIBE` shows keys and defaults, `SHOW CREATE TABLE`
gives the definition as SQL.

## What Changes

- New statement `ALTER TABLE [IF EXISTS] <name> <action> [, <action> ...]`,
  all actions applied together or none (decided 2026-12-22, as PostgreSQL
  and MySQL; DuckDB takes one action), with the actions:
  - `ADD [COLUMN] [IF NOT EXISTS] <column definition>` (type, `NOT NULL`,
    `DEFAULT`, `PRIMARY KEY`, `UNIQUE`; existing rows get the default)
  - `DROP [COLUMN] [IF EXISTS] <column>`
  - `RENAME [COLUMN] <column> TO <name>` and `RENAME TO <name>`
  - `ALTER [COLUMN] <column> [SET DATA] TYPE <type> [USING <expr>]`
    (explicit-`CAST` conversions, as DuckDB, decided 2026-12-22)
  - `ALTER [COLUMN] <column> SET DEFAULT <expr>` / `DROP DEFAULT`
  - `ALTER [COLUMN] <column> SET NOT NULL` / `DROP NOT NULL`
  - `ADD PRIMARY KEY (<columns>)`, `ADD UNIQUE (<columns>)`,
    `DROP CONSTRAINT [IF EXISTS] <name>` (the key names
    `information_schema` shows, `<table>_<columns>_pkey`/`_key`)
- Views follow renames (their stored text is rewritten); a `DROP COLUMN`
  or `SET DATA TYPE` that would break a view is refused, naming the view
  (decided 2026-12-22, as PostgreSQL and SQLite). `SELECT *` views gain
  added columns (they bind late, as today).
- A dropped key column is refused while the key exists (as DuckDB).
- An `ALTER TABLE` conflicts at `COMMIT` with any concurrent change of
  the table (first committer wins).
- Only the table's owner (or an admin) may alter it; a renamed table keeps
  its owner and grants.
- `DESCRIBE` gains the columns `key` (`PRI`/`UNI`) and `default`.
- New statements `SHOW CREATE TABLE <name>` and `SHOW CREATE VIEW <name>`:
  one row, one `VARCHAR` column `sql`.
- Persistence: a new log change records the new definition; checkpoints
  evolve the table's Iceberg schema, columns keeping their Iceberg field
  ids (a retyped column gets a new one); the catalog file keeps field ids.

## Capabilities

### New Capabilities

None.

### Modified Capabilities

- `table-storage`: `ALTER TABLE` and its actions, who may alter a table
  (renames keep owners and grants).
- `catalog`: views under `ALTER TABLE`.
- `transactions`: conflicts of `ALTER TABLE`.
- `persistence`: altered tables survive restarts and checkpoints; Iceberg
  schema evolution.
- `sql-admin`: `DESCRIBE` with keys and defaults; `SHOW CREATE`.

## SQL surface

Statements `ALTER TABLE ...` (actions above), `SHOW CREATE TABLE`, `SHOW
CREATE VIEW`; `DESCRIBE`'s two new columns. No functions, settings or
system tables.

## Non-goals

- `ALTER VIEW`, `ALTER SCHEMA`, `SET SCHEMA` (moving a table between
  schemas), `ALTER TABLE ... OWNER TO`; candidates of the step 24 audit.
- `DROP COLUMN ... CASCADE` (dropping dependent views); option (c) of the
  decision, not taken.
- `CHECK`, `FOREIGN KEY` and named constraints (`CONSTRAINT name ...`).
- Metadata-only `ADD COLUMN`/`DROP COLUMN`/`SET DATA TYPE` over stored
  rows: these rebuild the table's rows (as `INSERT ... SELECT` does, with
  streaming loads); a later change may keep files and use Iceberg
  defaults.
- Views in other catalogs than the altered table's are not checked or
  rewritten; they bind late as before.
- `DROP TABLE` keeps leaving dependent views to fail at their next use.

## Dependencies

None.
