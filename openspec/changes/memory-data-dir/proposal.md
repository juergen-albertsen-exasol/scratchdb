## Why

A config file can set every setting a server needs except one: that its
database lives in memory. `scratchdb serve` refuses to start without a
data directory unless `--memory` is given, so a server set up by a config
file alone (`scratchdb serve --config s.toml`) cannot run in memory, and
the CLI cannot be pointed at "no data directory" by a file or a variable
that otherwise names one. The owner asked for the memory option in the
config file (2026-12-18), and chose the form: the data directory
`:memory:`, as SQLite and DuckDB name an in-memory database.

The server password stays out of the config file (decided 2026-12-18): a
secret does not belong in a file that is copied around and checked in;
it comes from `SCRATCHDB_PASSWORD` or is generated, and with users (step
18) passwords live in the catalog.

## What Changes

- The data directory `:memory:` (exactly that text) means a database
  held in memory, wherever a data directory is named: `--data-dir
  :memory:`, `SCRATCHDB_DATA_DIR=:memory:`, and `data_dir = ":memory:"`
  in a config file. The precedence stays: option, variable, file.
- In a config file, `:memory:` is not taken relative to the file's
  directory.
- For `serve`, `:memory:` from any source counts as `--memory`: the
  server starts without a data directory. `--memory` with `--data-dir`
  (any value) stays a usage error.
- `current_setting('data_dir')` stays NULL for a database in memory, as
  today; no data directory's `scratchdb.toml` is read.
- A directory actually named `:memory:` is still reachable as
  `./:memory:`.

SQL surface: none new. The setting `data_dir` reads NULL for such a
database, as it does today with `--memory`; the change is in how the
process is started (bootstrap), which principle 7 exempts.

## Capabilities

### New Capabilities

None.

### Modified Capabilities

- `cli-shell`: "Data directory option": `:memory:` from the option, the
  variable or a config file means a database in memory.
- `server`: "Database of the server": `:memory:` counts as `--memory`.
- `sql-admin`: "Config file": `data_dir = ":memory:"` is not resolved
  against the file's directory.

## Non-goals

- `ATTACH ':memory:'` (attached in-memory catalogs): not asked for;
  `ATTACH` takes data directories only.
- The server password in a config file (decided against, above).
- A key `memory = true` (rejected, design D1), and config keys for the
  client options (`--connect`, `--tls-ca`, `--format`).

## Impact

`src/session/config.zig` (the key `data_dir`), `src/cli/run.zig` and
`src/cli/serve.zig` (choosing the data directory), their tests, README
and help text. No dependency.
