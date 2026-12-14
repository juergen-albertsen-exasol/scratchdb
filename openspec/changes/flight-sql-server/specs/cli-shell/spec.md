## MODIFIED Requirements

### Requirement: Single binary
The system SHALL ship as one executable named `scratchdb`. `scratchdb
--version` SHALL print `scratchdb <version>` and exit with code 0. `scratchdb
--help` SHALL print a usage message to stdout listing `-c`, `--format` with
its values `table`, `csv` and `json`, `--data-dir`, `--version` and `--help`,
the subcommand `serve` with its options `--listen` and `--memory` (see the
`server` spec), and stating that without `-c` SQL is read from stdin, or an
interactive shell starts when stdin is a terminal; it SHALL exit with code 0.
`scratchdb serve --help` SHALL print the same message. An unknown option, a
missing option value, or an unknown `--format` value SHALL write a usage
message naming the problem to stderr and exit with code 2.

#### Scenario: Version
- **WHEN** `scratchdb --version` is run
- **THEN** stdout is `scratchdb ` followed by the package version and a line break, and the exit code is 0

#### Scenario: Help
- **WHEN** `scratchdb --help` is run
- **THEN** stdout contains `-c`, `--format`, `table`, `csv`, `json`, `--data-dir`, `SCRATCHDB_DATA_DIR`, `interactive`, `serve`, `--listen`, `--memory` and `SCRATCHDB_PASSWORD`, and the exit code is 0

#### Scenario: Help of serve
- **WHEN** `scratchdb serve --help` is run
- **THEN** stdout contains `serve`, `--listen` and `--memory`, no server starts, and the exit code is 0

#### Scenario: Unknown option
- **WHEN** `scratchdb --no-such-flag` is run
- **THEN** stderr contains `--no-such-flag` and a usage message, and the exit code is 2

#### Scenario: Unknown format
- **WHEN** `scratchdb -c "SELECT 1" --format xml` is run
- **THEN** stderr contains `xml`, nothing is executed, and the exit code is 2

#### Scenario: A missing --listen value
- **WHEN** `scratchdb serve --memory --listen` is run
- **THEN** stderr contains `--listen` and a usage message, and the exit code is 2
