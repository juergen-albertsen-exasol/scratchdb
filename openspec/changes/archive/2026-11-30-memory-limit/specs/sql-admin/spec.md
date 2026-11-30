## ADDED Requirements

### Requirement: Global settings
`SET GLOBAL <name> = <value>` SHALL change a setting that applies to the whole
process, for all sessions including those already open. Only global settings
SHALL be accepted; today the only global setting is `memory_limit` (see the
`memory-management` spec). `SET GLOBAL` on a session setting SHALL fail with
category `binding` and a message containing the name and `not a global
setting`. `SET GLOBAL` on an unknown name SHALL fail with category `binding`
and a message containing the name. `SET <name> = <value>` without `GLOBAL` on a
global setting SHALL fail with category `binding` and a message containing `SET
GLOBAL`. A failed `SET GLOBAL` SHALL leave the setting unchanged. `SHOW <name>`
and `SHOW ALL` SHALL show global settings like session settings.

#### Scenario: Session setting with SET GLOBAL
- **WHEN** `SET GLOBAL datafusion.execution.batch_size = 1024` is executed
- **THEN** it fails with category `binding` and a message containing `datafusion.execution.batch_size` and `not a global setting`, and `SHOW datafusion.execution.batch_size` returns the default value

#### Scenario: Unknown global setting
- **WHEN** `SET GLOBAL nope.missing = 1` is executed
- **THEN** it fails with category `binding` and a message containing `nope.missing`

#### Scenario: Global setting without GLOBAL
- **WHEN** `SET memory_limit = '1GiB'` is executed
- **THEN** it fails with category `binding` and a message containing `SET GLOBAL`, and `SHOW memory_limit` returns the previous value

#### Scenario: Global setting is shared
- **WHEN** session A executes `SET GLOBAL memory_limit = '2GiB'`, then a new session B of the same database executes `SHOW memory_limit`
- **THEN** session B's result is the single row `('memory_limit', '2.0 GiB')`

#### Scenario: Global settings are per database
- **WHEN** a session of one database executes `SET GLOBAL memory_limit = '2GiB'` and a session of a second, separately created database executes `SELECT memory_limit FROM scratchdb_memory()`
- **THEN** the second value is the default, not `2147483648`
