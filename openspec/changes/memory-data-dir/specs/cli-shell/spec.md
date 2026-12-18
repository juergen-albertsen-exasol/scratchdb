## MODIFIED Requirements

### Requirement: Data directory option
`scratchdb --data-dir <dir>` (also `--data-dir=<dir>`) SHALL open the
database with the data directory `<dir>` (see the `persistence` spec) for
`-c`, stdin and the interactive shell alike. Without the option, the
environment variable `SCRATCHDB_DATA_DIR` SHALL name the directory; the
option wins over the variable, and an empty variable SHALL count as unset.
With neither, the database is in memory, as before. A relative path SHALL
be taken relative to the working directory. `--data-dir` without a value
SHALL be a usage error (exit code 2). When the directory cannot be opened,
the binary SHALL write the error to stderr as "Error output" specifies,
execute nothing, and exit with code 1. Closing the database at the end of
the script, stdin or the shell SHALL release the directory.

The data directory `:memory:` (exactly that text) SHALL mean a database
held in memory wherever a data directory is named: `--data-dir :memory:`,
`SCRATCHDB_DATA_DIR=:memory:` and the key `data_dir = ":memory:"` of a
config file (see "Config file option"), with the same precedence as any
other directory (option, variable, file). No directory and no file SHALL
be created or read for it, also no `scratchdb.toml`, and
`current_setting('data_dir')` SHALL be NULL. A directory named `:memory:`
SHALL be reachable with another spelling of its path, such as
`./:memory:` or `<dir>/:memory:`.

#### Scenario: Tables persist between runs
- **WHEN** `scratchdb --data-dir <tmp>/db -c "CREATE TABLE t AS SELECT 42 AS a"` is run, and then `scratchdb --data-dir <tmp>/db -c "SELECT a FROM t" --format csv`
- **THEN** both exit with code 0, and the second prints `a\n42\n`

#### Scenario: Environment variable
- **WHEN** after the previous scenario, `scratchdb -c "SELECT a FROM t" --format csv` is run with `SCRATCHDB_DATA_DIR` set to `<tmp>/db`
- **THEN** it prints `a\n42\n` and exits with code 0

#### Scenario: The option wins over the variable
- **WHEN** `scratchdb --data-dir <tmp>/db -c "SELECT a FROM t" --format csv` is run with `SCRATCHDB_DATA_DIR` set to `<tmp>/other`
- **THEN** it prints `a\n42\n`, exits with code 0, and `<tmp>/other` does not exist

#### Scenario: In memory without either
- **WHEN** `scratchdb -c "SELECT current_setting('data_dir') IS NULL AS mem" --format csv` is run with `SCRATCHDB_DATA_DIR` set to the empty string
- **THEN** it prints `mem\ntrue\n` and exits with code 0

#### Scenario: A directory that cannot be opened
- **WHEN** `scratchdb --data-dir <tmp>/f -c "SELECT 1"` is run, where `<tmp>/f` contains only the file `notes.txt`
- **THEN** stderr contains `Error [io]:` and `not a scratchdb data directory`, stdout is empty, and the exit code is 1

#### Scenario: Missing value
- **WHEN** `scratchdb --data-dir` is run
- **THEN** stderr contains `--data-dir` and a usage message, and the exit code is 2

#### Scenario: In memory by the option and the variable
- **WHEN** `scratchdb --data-dir :memory: -c "SELECT current_setting('data_dir') IS NULL AS mem" --format csv` is run, and then the same command without `--data-dir` and with `SCRATCHDB_DATA_DIR` set to `:memory:`
- **THEN** both print `mem\ntrue\n` and exit with code 0, and the working directory holds no entry `:memory:`

#### Scenario: In memory by the config file
- **WHEN** `scratchdb --config <tmp>/m.toml -c "CREATE TABLE t AS SELECT 1 AS a; SELECT current_setting('data_dir') IS NULL AS mem, count(*) AS n FROM t" --format csv` is run, where `<tmp>/m.toml` holds `data_dir = ":memory:"`
- **THEN** it prints `count\n1\n\nmem,n\ntrue,1\n`, exits with code 0, and `<tmp>` holds only `m.toml`

#### Scenario: The variable wins over the file's memory, the option over the variable's
- **WHEN** `scratchdb --config <tmp>/m.toml -c "SELECT current_setting('data_dir') LIKE '%/db2' AS d" --format csv` is run with `SCRATCHDB_DATA_DIR` set to `<tmp>/db2`, and then `scratchdb --data-dir <tmp>/db3 -c "SELECT current_setting('data_dir') LIKE '%/db3' AS d" --format csv` with `SCRATCHDB_DATA_DIR` set to `:memory:`
- **THEN** both print `d\ntrue\n`, and `<tmp>/db2` and `<tmp>/db3` are data directories

#### Scenario: A directory named :memory:
- **WHEN** `scratchdb --data-dir <tmp>/:memory: -c "SELECT current_setting('data_dir') LIKE '%/:memory:' AS d" --format csv` is run
- **THEN** it prints `d\ntrue\n`, and `<tmp>/:memory:` is a data directory
