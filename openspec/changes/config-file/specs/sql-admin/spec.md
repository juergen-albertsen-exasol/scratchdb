## MODIFIED Requirements

### Requirement: Data directory setting
The read-only setting `data_dir` SHALL hold the absolute path of the
database's data directory, or SQL `NULL` for a database in memory (see the
`persistence` spec). It is process bootstrap (the `--data-dir` option,
the variable `SCRATCHDB_DATA_DIR`, or the key `data_dir` of a config file
named by `--config` or `SCRATCHDB_CONFIG`; see "Config file"), readable
through SQL as the reference `sql-admin` spec makes bootstrap settings
readable. PostgreSQL shows `data_directory` (from documentation)
and MySQL `@@datadir` (from documentation); DuckDB lists database paths in
`duckdb_databases()` (from documentation). The name follows the option, as
the config file key `data_dir` does (`ROADMAP.md`, "Config file for
bootstrap settings"). The name SHALL match case-insensitively.
- `SHOW data_dir` SHALL return one row with the `VARCHAR` columns `name`
  and `value`: `('data_dir', <path>)`;
- `current_setting('data_dir')` SHALL return the path as `VARCHAR`;
- `SET data_dir = ...`, `SET GLOBAL data_dir = ...` and `RESET data_dir`
  SHALL fail with category `binding` and a message containing `data_dir`,
  `read-only` and `--data-dir`, and SHALL leave the value unchanged.

#### Scenario: In memory
- **WHEN** `SHOW data_dir` and `SELECT current_setting('DATA_DIR') IS NULL AS mem, typeof(current_setting('data_dir')) AS t` are executed in a database without a data directory
- **THEN** the results are `('data_dir', NULL)` and `(true, 'VARCHAR')`

#### Scenario: With a data directory
- **WHEN** a database is opened with the relative data directory `<rel>/db` and `SELECT current_setting('data_dir')` is executed
- **THEN** the result is the absolute path of `<rel>/db`: it starts with `/` and ends with `/db`

#### Scenario: Read-only
- **WHEN** `SET data_dir = '/tmp/x'`, `SET GLOBAL data_dir = '/tmp/x'` and `RESET data_dir` are executed in a database without a data directory, followed by `SHOW data_dir`
- **THEN** the three fail with category `binding` and messages containing `data_dir`, `read-only` and `--data-dir`, and `SHOW data_dir` returns `('data_dir', NULL)`

### Requirement: Listing settings
`information_schema` SHALL also have the table `settings`, one row per
setting with the `VARCHAR` columns `name` (as the setting writes it),
`value` (as `SHOW` returns it), `scope` (`'session'`, `'global'` or
`'bootstrap'`), `source`, `source_file` and `description`. `source`
SHALL be `'default'`; `'SET'` for a session's own value; `'SET GLOBAL'`
for a database-wide value, also one saved in a data directory; `'config
file'` for a value the config file gave (see "Config file"); or, for a
bootstrap setting given when the process starts, `'command line'` or
`'environment'`. `source_file` SHALL be the absolute path of the config
file when the source is `'config file'`, else NULL. The rows SHALL
reflect the session that reads them.

`SHOW ALL` SHALL return the columns `name`, `value` and `source`, one row
per setting, ordered by name ignoring case.

#### Scenario: SHOW ALL
- **WHEN** `SET TimeZone = 'Asia/Tokyo'` and `SHOW ALL` are executed in a database held in memory whose default zone is `UTC`
- **THEN** the columns are `name`, `value`, `source` and the rows `('checkpoint_threshold', '16.0 MiB', 'default')`, `('config_file', NULL, 'default')`, `('data_dir', NULL, 'default')`, `('TimeZone', 'Asia/Tokyo', 'SET')`

#### Scenario: Sources and scopes
- **WHEN** `SET GLOBAL checkpoint_threshold = 1024` and `SELECT name, value, scope, source FROM information_schema.settings ORDER BY lower(name)` are executed in a database held in memory whose default zone is `UTC`
- **THEN** the rows are `('checkpoint_threshold', '1.0 KiB', 'global', 'SET GLOBAL')`, `('config_file', NULL, 'bootstrap', 'default')`, `('data_dir', NULL, 'bootstrap', 'default')`, `('TimeZone', 'UTC', 'session', 'default')`

#### Scenario: Described
- **WHEN** `SELECT count(*) FROM information_schema.settings WHERE description IS NULL OR description = ''` is executed
- **THEN** the count is 0

## ADDED Requirements

### Requirement: Config file
A database SHALL take bootstrap values and defaults of settings from a
config file when one is read (which file: see the `cli-shell` spec,
"Config file option"). The file is TOML (`ROADMAP.md`, decided
2026-12-02). Each key's full dotted path is a setting's name, matched
ASCII case-insensitively: `checkpoint_threshold = "64MiB"` at the top
level, or `a = ...` under `[s]` for a setting `s.a`. A value SHALL be
accepted where `SET` accepts it: a string as the setting's text, an
integer as a number of bytes for a size. The file SHALL be read once, at
start.

Values SHALL apply in this order:
- a bootstrap setting (`data_dir`): the command-line option, else the
  environment variable, else the file, else the default; a relative
  `data_dir` in the file SHALL be taken relative to the file's directory;
- any other setting: a session's own value (`SET`), else a database-wide
  value (`SET GLOBAL`, also one saved in a data directory), else the
  file's, else the default. `RESET GLOBAL` SHALL make the file's value
  apply again.

The parser SHALL read comments, bare and quoted keys, dotted keys,
tables (`[name]`), basic and literal strings, integers (decimal, `0x`,
`0o`, `0b`, with `_` between digits), floats and booleans, as TOML 1.0
defines them. Multi-line strings, arrays, inline tables, arrays of tables
and date-time values SHALL be refused with category `syntax` and a
message containing `not supported in a config file`.

Any problem SHALL stop startup before the data directory is opened, with
a message that starts with the file's path and the line, `<path>:<line>:`:
- invalid TOML (also a key or table defined twice), category `syntax`;
- a key that names no setting, category `binding` and a message
  containing `unknown setting` and the key, with the hint `did you mean
  "<name>"?` when a setting's name is at most two edits away (ignoring
  case);
- two keys that name one setting, category `binding`, a message
  containing the setting and both lines;
- `config_file` as a key, category `binding`;
- a value the setting does not accept, the category and message `SET`
  gives for it.

PostgreSQL reads `postgresql.conf` and refuses unknown names; MySQL
reads `my.cnf`; DuckDB has no server config file (from documentation).

#### Scenario: Defaults from the file
- **WHEN** a database is started with a config file `<tmp>/a.toml` holding `# defaults`, `checkpoint_threshold = "64MiB"` and `TimeZone = 'Asia/Tokyo'`, and `SELECT name, value, source, source_file FROM information_schema.settings WHERE name IN ('checkpoint_threshold', 'TimeZone') ORDER BY lower(name)` is executed
- **THEN** the rows are `('checkpoint_threshold', '64.0 MiB', 'config file', <abs>)` and `('TimeZone', 'Asia/Tokyo', 'config file', <abs>)`, `<abs>` the absolute path of `<tmp>/a.toml`

#### Scenario: SET GLOBAL overrides the file, RESET GLOBAL returns to it
- **WHEN** with that file, `SET GLOBAL checkpoint_threshold = '1MiB'`, `SHOW checkpoint_threshold`, `RESET GLOBAL checkpoint_threshold` and `SHOW checkpoint_threshold` are executed
- **THEN** the shows return `('checkpoint_threshold', '1.0 MiB')` and `('checkpoint_threshold', '64.0 MiB')`

#### Scenario: A saved value overrides the file after a restart
- **WHEN** a database with a data directory and that file executes `SET GLOBAL checkpoint_threshold = '1MiB'`, is closed and started again with the same file, and `SELECT value, source FROM information_schema.settings WHERE name = 'checkpoint_threshold'` is executed
- **THEN** the row is `('1.0 MiB', 'SET GLOBAL')`

#### Scenario: Tables and dotted keys name settings
- **WHEN** a database is started with a file holding `[checkpoint]` and `threshold = 2048`, and another with a file holding `checkpoint . threshold = "2KiB"`
- **THEN** both fail with category `binding` and a message containing `unknown setting` and `checkpoint.threshold`, with the hint `did you mean "checkpoint_threshold"?`

#### Scenario: Unknown key
- **WHEN** a database is started with a file `<tmp>/b.toml` whose third line is `checkpoint_treshold = "1MiB"`
- **THEN** startup fails with category `binding` and a message containing `<tmp>/b.toml:3:`, `unknown setting` and `checkpoint_treshold`, with the hint `did you mean "checkpoint_threshold"?`, and the data directory is not created

#### Scenario: Invalid values and syntax
- **WHEN** a database is started with a file holding, in turn, `TimeZone = "Mars/Olympus"`, `TimeZone = 3`, `checkpoint_threshold = "lots"`, `checkpoint_threshold = -1`, `checkpoint_threshold = true`, `checkpoint_threshold = [1]`, `TimeZone = """UTC"""`, `x = 1 2`, `TimeZone = "UTC"` followed by `timezone = "UTC"`, and `config_file = "x.toml"`
- **THEN** each fails with a message containing the file's path and the line: the first two with category `binding` (the first containing `time zone`), the next two with category `type` and `checkpoint_threshold`, the fifth with category `binding`, the next three with category `syntax` (the sixth and seventh containing `not supported in a config file`), and the last two with category `binding` (the ninth containing `TimeZone` and the lines 1 and 2)

### Requirement: Config file setting
The read-only bootstrap setting `config_file` SHALL hold the absolute
path of the config file that was read, or SQL `NULL` when none was. Its
source SHALL be `'command line'` (`--config`), `'environment'`
(`SCRATCHDB_CONFIG`) or `'default'` (the data directory's
`scratchdb.toml`). `SET config_file = ...`, `SET GLOBAL config_file =
...`, `RESET config_file` and `RESET GLOBAL config_file` SHALL fail with
category `binding` and a message containing `config_file`, `read-only`
and `--config`. PostgreSQL's `config_file` setting shows the same (from
documentation).

#### Scenario: Without a file
- **WHEN** `SHOW config_file` and `SET GLOBAL config_file = 'x.toml'` are executed in a database held in memory
- **THEN** the first returns `('config_file', NULL)`, and the second fails with category `binding` and a message containing `config_file`, `read-only` and `--config`
