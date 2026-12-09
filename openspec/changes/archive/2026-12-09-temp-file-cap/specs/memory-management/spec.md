## ADDED Requirements

### Requirement: Cap on temporary files
The global setting `max_temp_directory_size` SHALL cap the bytes that
the temporary files of all statements of a database hold together. Its
value SHALL be a size as for `memory_limit` (a string such as `'1GiB'`
or an integer number of bytes; `0` allowed) or a percentage greater
than 0 and at most 100 (`'50%'`) of the disk space available to
temporary files: the free space of the file system of `temp_directory`
plus what the database's temporary files already hold. The default SHALL
be `90%`. `SHOW max_temp_directory_size` SHALL return a size as
`memory_limit` shows one and a percentage as `<n>% of available disk
space`. It SHALL be changed with `SET GLOBAL` and `RESET GLOBAL`, set in
the config file, and saved in a data directory like every global
setting; an invalid value SHALL fail with category `type` and a message
containing `max_temp_directory_size`. A statement whose temporary files
would make the total exceed the cap SHALL fail with category
`resources` and a message containing `max_temp_directory_size`; its
temporary files SHALL be gone when it ends, so that later statements
can use the space. The total MAY exceed the cap by what one write of a
spilling operator adds before the statement fails.

#### Scenario: Default
- **WHEN** `SHOW max_temp_directory_size` is executed in a new database
- **THEN** the result is `('max_temp_directory_size', '90% of available disk space')`

#### Scenario: Set, shown and reset
- **WHEN** `SET GLOBAL max_temp_directory_size = '1MiB'`, `SHOW max_temp_directory_size`, `SET GLOBAL max_temp_directory_size = 2097152`, `SELECT current_setting('max_temp_directory_size')`, `SET GLOBAL max_temp_directory_size = '50%'`, `SELECT current_setting('max_temp_directory_size')`, `RESET GLOBAL max_temp_directory_size` and `SELECT current_setting('max_temp_directory_size')` are executed
- **THEN** the results are `('max_temp_directory_size', '1.0 MiB')`, `'2.0 MiB'`, `'50% of available disk space'` and `'90% of available disk space'`

#### Scenario: Invalid values
- **WHEN** `SET GLOBAL max_temp_directory_size = 'lots'`, `SET GLOBAL max_temp_directory_size = '0%'`, `SET GLOBAL max_temp_directory_size = '101%'` and `SET GLOBAL max_temp_directory_size = -1` are executed
- **THEN** each fails with category `type` and a message containing `max_temp_directory_size`

#### Scenario: A spill beyond the cap fails
- **WHEN** `SET GLOBAL memory_limit = '8MiB'`, `SET GLOBAL max_temp_directory_size = '1MiB'` and `SELECT generate_series FROM generate_series(1, 2000000) ORDER BY generate_series DESC LIMIT 1 OFFSET 1999999` and `SELECT count(*), sum(b.v) FROM (SELECT generate_series AS k FROM generate_series(1, 1000000)) a JOIN (SELECT generate_series AS k, generate_series * 2 AS v FROM generate_series(1, 1000000)) b ON a.k = b.k` are executed
- **THEN** each query fails with category `resources` and a message containing `max_temp_directory_size`

#### Scenario: The space is free again after a failure
- **WHEN** the queries of "A spill beyond the cap fails" have failed, and then `SET GLOBAL max_temp_directory_size = '1GiB'` and the sort query are executed
- **THEN** the result is the single row `1`

#### Scenario: A cap of zero
- **WHEN** `SET GLOBAL memory_limit = '8MiB'`, `SET GLOBAL max_temp_directory_size = 0`, `SELECT count(*) FROM generate_series(1, 1000)` and the sort query of "A spill beyond the cap fails" are executed
- **THEN** the count is `1000` (nothing spills) and the sort fails with category `resources` and a message containing `max_temp_directory_size`

#### Scenario: A percentage
- **WHEN** `SET GLOBAL memory_limit = '8MiB'`, `SET GLOBAL max_temp_directory_size = '50%'` and the sort query of "A spill beyond the cap fails" are executed on a disk with at least 100 MB free
- **THEN** the result is the single row `1`
