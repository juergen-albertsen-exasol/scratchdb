## ADDED Requirements

### Requirement: Config file option
`scratchdb --config <path>` (also `--config=<path>`) SHALL read the
config file `<path>` (see the `sql-admin` spec, "Config file") before
the database is opened. Without the option, the environment variable
`SCRATCHDB_CONFIG` SHALL name the file; the option wins over the
variable, and an empty variable SHALL count as unset. A relative path
SHALL be taken relative to the working directory. A named file that does
not exist or cannot be read SHALL fail with category `io` and a message
containing the path. Without either, and with a data directory, the file
`scratchdb.toml` in the data directory SHALL be read if it exists; there
the key `data_dir` SHALL fail with category `binding` and a message
containing `data_dir` and `--data-dir`. A database in memory reads no
file unless one is named. Only one file is read.

When the file sets `data_dir` and neither `--data-dir` nor
`SCRATCHDB_DATA_DIR` gives one, the database SHALL be opened with the
file's data directory. `--config` without a value SHALL be a usage error
(exit code 2). When the file cannot be read or has a problem, the binary
SHALL write the error to stderr as "Error output" specifies, execute
nothing, open no data directory, and exit with code 1.

#### Scenario: A named file
- **WHEN** `scratchdb --config <tmp>/a.toml -c "SELECT current_setting('checkpoint_threshold') AS t" --format csv` is run, where `<tmp>/a.toml` holds `checkpoint_threshold = "64MiB"`
- **THEN** it prints `t\n64.0 MiB\n` and exits with code 0

#### Scenario: The variable, and the option wins
- **WHEN** the same command without `--config` is run with `SCRATCHDB_CONFIG` set to `<tmp>/a.toml`, and then with `--config <tmp>/b.toml`, where `<tmp>/b.toml` holds `checkpoint_threshold = "2MiB"`, and `SCRATCHDB_CONFIG` still set to `<tmp>/a.toml`
- **THEN** the first prints `t\n64.0 MiB\n` and the second `t\n2.0 MiB\n`

#### Scenario: The data directory from the file
- **WHEN** `scratchdb --config <tmp>/c.toml -c "CREATE TABLE t AS SELECT 1 AS a"` is run, where `<tmp>/c.toml` holds `data_dir = "db"`, and then `scratchdb --data-dir <tmp>/db -c "SELECT a FROM t" --format csv`
- **THEN** both exit with code 0, the second prints `a\n1\n`, and `<tmp>/db` is a data directory

#### Scenario: The data directory's file
- **WHEN** `<tmp>/d/scratchdb.toml` holds `TimeZone = "Asia/Tokyo"`, and `scratchdb --data-dir <tmp>/d -c "SELECT current_setting('TimeZone') AS z, current_setting('config_file') LIKE '%/d/scratchdb.toml' AS f" --format csv` is run, where `<tmp>/d` holds nothing else
- **THEN** it prints `z,f\nAsia/Tokyo,true\n`, exits with code 0, and `<tmp>/d` is a data directory that still holds `scratchdb.toml`

#### Scenario: data_dir in the data directory's file
- **WHEN** `<tmp>/e/scratchdb.toml` holds `data_dir = "/elsewhere"` and `scratchdb --data-dir <tmp>/e -c "SELECT 1"` is run
- **THEN** stderr contains `Error [binding]:`, `data_dir` and `--data-dir`, stdout is empty, and the exit code is 1

#### Scenario: A missing file
- **WHEN** `scratchdb --config <tmp>/none.toml --data-dir <tmp>/f -c "SELECT 1"` is run
- **THEN** stderr contains `Error [io]:` and `none.toml`, stdout is empty, the exit code is 1, and `<tmp>/f` does not exist

#### Scenario: Missing value
- **WHEN** `scratchdb --config` is run
- **THEN** stderr contains `--config` and a usage message, and the exit code is 2
