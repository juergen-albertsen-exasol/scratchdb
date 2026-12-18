## MODIFIED Requirements

### Requirement: One process per data directory
While a database has a data directory open, it SHALL hold an exclusive lock
on the file `scratchdb.lock` in that directory, which holds the process id
of the holder. A second open of the same directory, by another process or
by the same one, SHALL fail with category `io` and a message containing the
path, `in use` and the holder's process id, and SHALL change nothing in the
directory. Its hint SHALL say that only one process may open a data
directory and name `scratchdb --connect`, since the holder is often a
running `scratchdb serve` that the CLI can reach as a client (see the
`cli-shell` spec, "Client mode"). DuckDB 2.0.1 names the conflicting
process id too (tested); PostgreSQL names it from `postmaster.pid` (from
documentation). The lock SHALL be released when the database is closed and
when the process ends in any way, so a crash leaves no lock behind.

#### Scenario: A second open fails
- **WHEN** a database is open with the data directory `<tmp>/d` and a second database is opened with `<tmp>/d` in the same process
- **THEN** the second open fails with category `io`, a message containing `<tmp>/d`, `in use` and the process's id, and a hint containing `scratchdb --connect`, and the first database still works

#### Scenario: Open again after closing
- **WHEN** a database with the data directory `<tmp>/d` is closed and another is opened with `<tmp>/d`
- **THEN** the open succeeds
