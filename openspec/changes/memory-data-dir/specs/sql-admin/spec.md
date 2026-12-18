## MODIFIED Requirements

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
  `data_dir` in the file SHALL be taken relative to the file's directory,
  except `:memory:`, which SHALL be kept as it is and means a database
  held in memory (see the `cli-shell` spec, "Data directory option");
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

#### Scenario: data_dir ":memory:" is not a path
- **WHEN** a database is started with a config file `<tmp>/m.toml` holding `data_dir = ":memory:"` and `checkpoint_threshold = "8MiB"`, and `SELECT current_setting('data_dir') IS NULL AS mem, current_setting('checkpoint_threshold') AS t` is executed
- **THEN** the row is `(true, '8.0 MiB')`, and `<tmp>` holds only `m.toml`
