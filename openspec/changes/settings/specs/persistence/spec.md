## ADDED Requirements

### Requirement: Saved settings
With a data directory, `SET GLOBAL` and `RESET GLOBAL` SHALL be saved in
the data directory before they take effect, so that after the database
is opened again every database-wide value is as it was. Saving goes
through the write-ahead log and checkpoints (it survives a stop without
a checkpoint, and checkpoints keep it). If saving fails, the statement
SHALL fail with category `io` and the value stay unchanged. A saved
value that no longer reads as a valid value of its setting (a time
zone this system does not have) SHALL be ignored when the database is
opened: the setting keeps its default. Attached catalogs keep no
settings. Without a data directory, database-wide values last until the
database is closed.

#### Scenario: A saved setting survives a restart
- **WHEN** with a data directory, `SET GLOBAL TimeZone = 'Asia/Tokyo'` and `SET GLOBAL checkpoint_threshold = '1MiB'` are executed, the process stops without a checkpoint, the database is opened again, and `SHOW TimeZone`, `SHOW checkpoint_threshold` and `SELECT source FROM information_schema.settings WHERE name = 'checkpoint_threshold'` are executed
- **THEN** the results are `('TimeZone', 'Asia/Tokyo')`, `('checkpoint_threshold', '1.0 MiB')` and `('SET GLOBAL')`

#### Scenario: Checkpoints keep saved settings, RESET GLOBAL drops them
- **WHEN** with a data directory, `SET GLOBAL checkpoint_threshold = '1MiB'`, `SET GLOBAL TimeZone = 'Asia/Tokyo'`, `CHECKPOINT` and `RESET GLOBAL TimeZone` are executed, the database is closed and opened again, and `SHOW checkpoint_threshold` and `SHOW TimeZone` are executed
- **THEN** the results are `('checkpoint_threshold', '1.0 MiB')` and the database's default zone

#### Scenario: The threshold starts checkpoints
- **WHEN** with a data directory, `SET GLOBAL checkpoint_threshold = '1KiB'`, `CREATE TABLE t (a VARCHAR)` and an insert of 1,000 rows of 10-byte values are executed
- **THEN** after the insert returns, `scratchdb.wal` holds no commit and the table's Iceberg directory holds a data file
