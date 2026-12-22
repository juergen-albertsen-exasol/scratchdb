## ADDED Requirements

### Requirement: List settings
A list setting SHALL hold a list of directories: `file_read_directories`
and `file_write_directories` (see the `privileges` spec, "File access
directories"). `SET GLOBAL <name> = <value>` SHALL take a list literal of
string literals (`['/data', '/exports']`, also `ARRAY['/data']`), the
empty list `[]`, or a single string literal, which SHALL mean a list of
that one path. Each path SHALL be made absolute when it is set: a
relative path against the working directory of the process (against the
config file's directory for a value from the file), `.` and `..`
resolved without touching the file system; the path need not exist.
Paths SHALL keep their order; a repeated path SHALL be kept.

The value SHALL fail, leaving the setting unchanged:
- a value that is neither a string literal nor a list literal of string
  literals (`1`, `[1]`, `[NULL]`, `[['/a']]`, `['/a' || 'b']`): category
  `binding`, a message containing the setting's name and `list`, with a
  hint showing a list literal;
- an empty path (`''`, `['/a', '']`): category `type`, a message
  containing the setting's name and `empty`.

`SHOW`, `information_schema.settings` and `current_setting` SHALL give the
value as list text, as `SELECT` prints a `VARCHAR[]` (`['/data',
'/exports']`, `[]` for the empty list), so that
`current_setting(<name>)::VARCHAR[]` is the list. `RESET GLOBAL <name>`
SHALL return to the config file's value or the empty list. A value set
with `SET GLOBAL` in a database with a data directory SHALL be saved and
read back when the database opens again. `SET` without `GLOBAL` SHALL
fail as for every global setting (see "Setting scopes").

DuckDB 2.0.1 (tested) takes `allowed_directories` as a list literal,
refuses a plain string ("can't be cast to the destination type
VARCHAR[]") and shows `[/a/, '/b, c/']`; PostgreSQL (from documentation)
writes list settings without brackets, `SET search_path = a, b`, and as
one quoted string in `postgresql.conf`.

#### Scenario: Setting a list
- **WHEN** `SET GLOBAL file_read_directories = ['/data', '/exports']`, `SHOW file_read_directories`, `SELECT current_setting('file_read_directories')::VARCHAR[] AS l` and `SELECT value, source FROM information_schema.settings WHERE name = 'file_read_directories'` are executed
- **THEN** the results are `('file_read_directories', '[''/data'', ''/exports'']')`, the list `['/data', '/exports']` and `('[''/data'', ''/exports'']', 'SET GLOBAL')`

#### Scenario: Empty, one string, and back to the default
- **WHEN** `SHOW file_write_directories`, `SET GLOBAL file_write_directories = '/out'`, `SHOW file_write_directories`, `SET GLOBAL file_write_directories = []`, `SHOW file_write_directories`, `SET GLOBAL file_write_directories = ARRAY['/a']`, `RESET GLOBAL file_write_directories` and `SHOW file_write_directories` are executed
- **THEN** the shows return the values `[]`, `['/out']`, `[]` and `[]`

#### Scenario: Paths are made absolute
- **WHEN** `SET GLOBAL file_read_directories = ['testdata', '/a/./b/../c', 'x, y']` and `SHOW file_read_directories` are executed with the repository root `<root>` as working directory
- **THEN** the value is `['<root>/testdata', '/a/c', '<root>/x, y']`

#### Scenario: Values a list setting refuses
- **WHEN** `SET GLOBAL file_read_directories = 1`, `SET GLOBAL file_read_directories = [1]`, `SET GLOBAL file_read_directories = [NULL]`, `SET GLOBAL file_read_directories = ['/a' || 'b']`, `SET GLOBAL file_read_directories = ['/a', '']`, `SET file_read_directories = ['/a']` and `SHOW file_read_directories` are executed
- **THEN** the first four fail with category `binding` and a message containing `file_read_directories` and `list`, the fifth with category `type` and a message containing `empty`, the sixth with category `binding` and a message containing `SET GLOBAL`, and the value is `[]`

#### Scenario: Lists are saved
- **WHEN** a database with a data directory executes `SET GLOBAL file_read_directories = ['/data', '/it''s']`, is closed and opened again, and `SELECT current_setting('file_read_directories')::VARCHAR[] AS l, source FROM information_schema.settings WHERE name = 'file_read_directories'` is executed
- **THEN** the row is the list `['/data', '/it''s']` and `'SET GLOBAL'`

## MODIFIED Requirements

### Requirement: Config file
A database SHALL take bootstrap values and defaults of settings from a
config file when one is read (which file: see the `cli-shell` spec,
"Config file option"). The file is TOML (`ROADMAP.md`, decided
2026-12-02). Each key's full dotted path is a setting's name, matched
ASCII case-insensitively: `checkpoint_threshold = "64MiB"` at the top
level, or `a = ...` under `[s]` for a setting `s.a`. A value SHALL be
accepted where `SET` accepts it: a string as the setting's text, an
integer as a number of bytes for a size, and for a list setting (see
"List settings") an array of strings, or a string as a list of one; a
relative path in a list setting SHALL be taken relative to the file's
directory. The file SHALL be read once, at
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
`0o`, `0b`, with `_` between digits), floats, booleans and arrays of
these, as TOML 1.0 defines them; an array MAY span lines, with comments
and newlines between its values and a comma after the last one.
Multi-line strings, inline tables, arrays of tables, arrays inside arrays
and date-time values SHALL be refused with category `syntax` and a
message containing `not supported in a config file`; an array that is
not closed SHALL fail with category `syntax`.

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
  gives for it; an array for a setting that takes no list, category
  `binding` and a message containing the setting.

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
- **THEN** each fails with a message containing the file's path and the line: the first two with category `binding` (the first containing `time zone`), the next two with category `type` and `checkpoint_threshold`, the fifth and sixth with category `binding` (the sixth containing `checkpoint_threshold`), the next two with category `syntax` (the seventh containing `not supported in a config file`), and the last two with category `binding` (the ninth containing `TimeZone` and the lines 1 and 2)

#### Scenario: data_dir ":memory:" is not a path
- **WHEN** a database is started with a config file `<tmp>/m.toml` holding `data_dir = ":memory:"` and `checkpoint_threshold = "8MiB"`, and `SELECT current_setting('data_dir') IS NULL AS mem, current_setting('checkpoint_threshold') AS t` is executed
- **THEN** the row is `(true, '8.0 MiB')`, and `<tmp>` holds only `m.toml`

#### Scenario: Arrays
- **WHEN** a database is started with a config file `<tmp>/c.toml` whose lines are `file_read_directories = [`, `  "/data",   # comment`, `  'in',`, `]` and `file_write_directories = "/exports"`, and `SELECT name, value, source FROM information_schema.settings WHERE name LIKE 'file%' ORDER BY name` is executed
- **THEN** the rows are `('file_read_directories', ['/data', '<tmp>/in'] as list text, 'config file')` and `('file_write_directories', ['/exports'] as list text, 'config file')`

#### Scenario: Arrays the parser refuses
- **WHEN** a database is started with a file holding, in turn, `file_read_directories = [["/a"]]`, `file_read_directories = ["/a"` (not closed), `file_read_directories = [1]` and `file_read_directories = ["/a", ""]`
- **THEN** the first two fail with category `syntax` (the first containing `not supported in a config file`), the third with category `binding` and a message containing `file_read_directories`, and the fourth with category `type` and a message containing `file_read_directories` and `empty`

### Requirement: Listing settings
`information_schema` SHALL also have the table `settings`, one row per
setting with the `VARCHAR` columns `name` (as the setting writes it),
`value` (as `SHOW` returns it), `scope` (`'session'`, `'global'` or
`'bootstrap'`), `source`, `source_file` and `description`. `source`
SHALL be `'default'`; `'SET'` for a session's own value; `'SET GLOBAL'`
for a database-wide value, also one saved in a data directory; `'config
file'` for a value the config file gave (see "Config file"); or, for a
bootstrap setting given when the process starts, `'command line'`,
`'environment'` or `'config file'` (`flight_port` and `listen` take the
source of the listener list; without a list, `'default'`; `tls_cert` and
`tls_key` take their own sources). `source_file` SHALL be the absolute path of the config
file when the source is `'config file'`, else NULL. The rows SHALL
reflect the session that reads them.

`SHOW ALL` SHALL return the columns `name`, `value` and `source`, one row
per setting, ordered by name ignoring case.

#### Scenario: SHOW ALL
- **WHEN** `SET GLOBAL memory_limit = '1GiB'`, `SET GLOBAL temp_directory = '/var/tmp/spill'`, `SET TimeZone = 'Asia/Tokyo'`, `SET threads = 4` and `SHOW ALL` are executed in a database held in memory whose default zone is `UTC`
- **THEN** the columns are `name`, `value`, `source` and the rows `('checkpoint_threshold', '16.0 MiB', 'default')`, `('config_file', NULL, 'default')`, `('data_dir', NULL, 'default')`, `('file_read_directories', '[]', 'default')`, `('file_write_directories', '[]', 'default')`, `('flight_port', NULL, 'default')`, `('listen', NULL, 'default')`, `('max_temp_directory_size', '90% of available disk space', 'default')`, `('memory_limit', '1.0 GiB', 'SET GLOBAL')`, `('temp_directory', '/var/tmp/spill', 'SET GLOBAL')`, `('threads', '4', 'SET')`, `('TimeZone', 'Asia/Tokyo', 'SET')`, `('tls_cert', NULL, 'default')`, `('tls_key', NULL, 'default')`

#### Scenario: Sources and scopes
- **WHEN** `SET GLOBAL checkpoint_threshold = 1024` and `SELECT name, value, scope, source FROM information_schema.settings WHERE name NOT IN ('memory_limit', 'temp_directory', 'threads') ORDER BY lower(name)` are executed in a database held in memory whose default zone is `UTC`
- **THEN** the rows are `('checkpoint_threshold', '1.0 KiB', 'global', 'SET GLOBAL')`, `('config_file', NULL, 'bootstrap', 'default')`, `('data_dir', NULL, 'bootstrap', 'default')`, `('file_read_directories', '[]', 'global', 'default')`, `('file_write_directories', '[]', 'global', 'default')`, `('flight_port', NULL, 'bootstrap', 'default')`, `('listen', NULL, 'bootstrap', 'default')`, `('max_temp_directory_size', '90% of available disk space', 'global', 'default')`, `('TimeZone', 'UTC', 'session', 'default')`, `('tls_cert', NULL, 'bootstrap', 'default')`, `('tls_key', NULL, 'bootstrap', 'default')`

#### Scenario: The memory limit's row
- **WHEN** `SELECT scope, source FROM information_schema.settings WHERE name = 'memory_limit'` is executed in a new database held in memory
- **THEN** the row is `('global', 'default')`

#### Scenario: The temporary directory's row
- **WHEN** `SELECT scope, source FROM information_schema.settings WHERE name = 'temp_directory'` is executed in a new database held in memory
- **THEN** the row is `('global', 'default')`

#### Scenario: The threads row
- **WHEN** `SELECT scope, source FROM information_schema.settings WHERE name = 'threads'` is executed in a new database held in memory
- **THEN** the row is `('session', 'default')`

#### Scenario: Described
- **WHEN** `SELECT count(*) FROM information_schema.settings WHERE description IS NULL OR description = ''` is executed
- **THEN** the count is 0
