## MODIFIED Requirements

### Requirement: Single binary
The system SHALL ship as one executable named `scratchdb`. `scratchdb
--version` SHALL print `scratchdb <version>` and exit with code 0. `scratchdb
--help` SHALL print a usage message to stdout listing `-c`, `--format` with
its values `table`, `csv` and `json`, `--data-dir`, `--version` and `--help`, and stating
that without `-c` SQL is read from stdin, or an interactive shell starts when
stdin is a terminal; it SHALL exit with code 0. An unknown option, a missing
option value, or an unknown `--format` value SHALL write a usage message
naming the problem to stderr and exit with code 2.

#### Scenario: Version
- **WHEN** `scratchdb --version` is run
- **THEN** stdout is `scratchdb ` followed by the package version and a line break, and the exit code is 0

#### Scenario: Help
- **WHEN** `scratchdb --help` is run
- **THEN** stdout contains `-c`, `--format`, `table`, `csv`, `json`, `--data-dir`, `SCRATCHDB_DATA_DIR` and `interactive`, and the exit code is 0

#### Scenario: Unknown option
- **WHEN** `scratchdb --no-such-flag` is run
- **THEN** stderr contains `--no-such-flag` and a usage message, and the exit code is 2

#### Scenario: Unknown format
- **WHEN** `scratchdb -c "SELECT 1" --format xml` is run
- **THEN** stderr contains `xml`, nothing is executed, and the exit code is 2

## ADDED Requirements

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
