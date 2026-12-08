## Why

A server's setup should live in one file, not in a long command line or
in `SET GLOBAL` statements run after every new install. Step 12.3 of
`ROADMAP.md` adds the TOML config file decided on 2026-12-02 ("Config file
for bootstrap settings"): it sets bootstrap values (today `data_dir`)
and defaults for every `SET GLOBAL` setting, read by our own TOML parser
(decided 2026-12-03).

## What Changes

- `scratchdb --config <path>` (also `--config=<path>`) and the variable
  `SCRATCHDB_CONFIG` name a config file; the option wins. Without them,
  `<data-dir>/scratchdb.toml` is read if it exists. The in-memory CLI
  reads no file unless one is named.
- The file is TOML: `key = value` lines, comments, `[tables]` and dotted
  keys, whose full dotted path is a setting's name. Strings, integers,
  floats and booleans are read; arrays, inline tables, multi-line strings
  and dates are refused with an error naming the line, since no setting
  needs them yet.
- `data_dir` may be set in a named file, not in `<data-dir>/scratchdb.toml`
  (an error there).
- Precedence: a bootstrap value comes from the option, else the variable,
  else the file, else the default. Other settings come from a value saved
  with `SET GLOBAL`, else the file, else the default; `RESET GLOBAL`
  makes the file's value apply again.
- A key that names no setting, a value a setting does not accept, a
  setting given twice or a TOML syntax error stops startup with an error
  naming the file and line (with a hint for a near-miss name), before
  the data directory is opened.
- `information_schema.settings` shows the source `config file` and the
  file's path in `source_file`. The new read-only setting `config_file`
  holds the path of the file read, or NULL.
- An existing directory that holds only `scratchdb.toml` is set up as a
  new data directory.
- `SHOW ALL` lists one more row (`config_file`).

SQL surface: the bootstrap setting `config_file`; the `config file`
source and `source_file` in `information_schema.settings` and `SHOW ALL`.

## Capabilities

### New Capabilities

None.

### Modified Capabilities

- `sql-admin`: new requirements "Config file" and "Config file setting";
  "Listing settings" and "Data directory setting" modified (sources,
  `source_file`, `config_file`, `data_dir` from the file).
- `cli-shell`: new requirement "Config file option".
- `persistence`: "Opening a data directory" modified (a directory with
  only `scratchdb.toml` is new).

## Non-goals

- Keys of extension settings (`[s3]` with `region`), checked once the
  extension has loaded (step 23).
- Reloading the file while the process runs (a restart applies changes).
- Bootstrap values of the server (`--listen`, ports, TLS paths; step 16).
- Writing the file from SQL (`SET GLOBAL` saves into the data directory
  instead).
- TOML arrays, inline tables, arrays of tables, multi-line strings and
  date-time values, until a setting needs them.

## Impact

- `src/types/toml.zig` (new): the TOML parser, with fuzz tests.
- `src/session/config.zig` (new): reading a file into setting values;
  `src/session/settings.zig` (the file as a source, `config_file`);
  `src/session/session.zig` (`Database.loadConfig`).
- `src/cli/run.zig`, `src/main.zig`: `--config`, `SCRATCHDB_CONFIG`,
  `<data-dir>/scratchdb.toml`.
- `src/storage/directory.zig`: `scratchdb.toml` in a new directory.
- No new dependency.
