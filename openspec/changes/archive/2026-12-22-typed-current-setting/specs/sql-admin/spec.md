## ADDED Requirements

### Requirement: Typed setting values
`current_setting(<name>)` SHALL return the value of the setting `<name>`
the session uses, typed by the setting (decided 2026-12-22):

| Setting | Type | Value |
|---|---|---|
| `checkpoint_threshold`, `memory_limit` | `BIGINT` | the number of bytes |
| `threads` | `BIGINT` | the number of threads |
| `flight_port` | `BIGINT` | the bound port, NULL without a server |
| `file_read_directories`, `file_write_directories` | `VARCHAR[]` | the paths in order, `[]` when there are none |
| `max_temp_directory_size` | `VARCHAR` | the text `SHOW` gives (`'90% of available disk space'`, `'2.0 GiB'`) |
| `TimeZone`, `data_dir`, `config_file`, `temp_directory`, `listen`, `tls_cert`, `tls_key` | `VARCHAR` | the text `SHOW` gives |

A setting without a value SHALL give SQL `NULL` of its type. `SHOW
<name>`, `SHOW ALL` and `information_schema.settings` SHALL keep giving
every value as text. The type SHALL be known when the statement is bound,
so `typeof(current_setting(<name>))` is the type in the table even when
the value is `NULL`, and the value is a constant of the statement as
before.

DuckDB 2.0.1 (tested) returns each setting in its input type (`threads`
`BIGINT`, `allowed_directories` `VARCHAR[]`, booleans `BOOLEAN`) but
sizes as text (`memory_limit` → `'38.3 GiB'`); PostgreSQL returns text
for every setting (from documentation). scratchdb returns sizes as
numbers of bytes, so they compare and compute without parsing; `SHOW`
keeps the readable form.

#### Scenario: Sizes as bytes
- **WHEN** `SET GLOBAL checkpoint_threshold = '64MiB'`, then `SELECT current_setting('checkpoint_threshold') AS c, typeof(current_setting('checkpoint_threshold')) AS t` and `SHOW checkpoint_threshold` are executed
- **THEN** the results are `(67108864, 'BIGINT')` and `('checkpoint_threshold', '64.0 MiB')`

#### Scenario: Memory limit as bytes
- **WHEN** `SET GLOBAL memory_limit = '1gb'` and `SELECT current_setting('memory_limit') AS m, current_setting('memory_limit') = (SELECT memory_limit FROM scratchdb_memory()) AS same` are executed
- **THEN** the row is `(1000000000, true)`

#### Scenario: Threads as a number
- **WHEN** `SET threads = 3` and `SELECT current_setting('threads') * 2 AS d, typeof(current_setting('threads')) AS t` are executed
- **THEN** the row is `(6, 'BIGINT')`

#### Scenario: A list without a cast
- **WHEN** `SET GLOBAL file_read_directories = ['/data', '/exports']`, then `SELECT typeof(current_setting('file_read_directories')) AS t, list_contains(current_setting('file_read_directories'), '/data') AS has, len(current_setting('file_read_directories')) AS n` are executed
- **THEN** the row is `('VARCHAR[]', true, 2)`

#### Scenario: An empty list is no NULL
- **WHEN** `SELECT current_setting('file_write_directories') IS NULL AS n, len(current_setting('file_write_directories')) AS l` is executed in a new database
- **THEN** the row is `(false, 0)`

#### Scenario: Text settings
- **WHEN** `SET TimeZone = 'Asia/Tokyo'` and `SELECT typeof(current_setting('TimeZone')) AS z, typeof(current_setting('max_temp_directory_size')) AS m, current_setting('max_temp_directory_size') AS v, typeof(current_setting('temp_directory')) AS d` are executed in a new database
- **THEN** the row is `('VARCHAR', 'VARCHAR', '90% of available disk space', 'VARCHAR')`

#### Scenario: NULL of the setting's type
- **WHEN** `SELECT current_setting('flight_port') IS NULL AS p, typeof(current_setting('flight_port')) AS t, typeof(current_setting('data_dir')) AS d` is executed in a database held in memory that runs no server
- **THEN** the row is `(true, 'BIGINT', 'VARCHAR')`

#### Scenario: Old casts keep working
- **WHEN** `SELECT CAST(current_setting('threads') AS INTEGER) >= 1 AS a, current_setting('file_read_directories')::VARCHAR[] = [] AS b` is executed in a new database
- **THEN** the row is `(true, true)`

#### Scenario: A size compared with text
- **WHEN** `SELECT current_setting('checkpoint_threshold') = '16.0 MiB'` is executed
- **THEN** it fails with category `type`, as any `BIGINT` compared with text that is no number does

#### Scenario: SHOW and information_schema stay text
- **WHEN** `SET GLOBAL memory_limit = '2GiB'`, `SHOW memory_limit` and `SELECT value, typeof(value) AS t FROM information_schema.settings WHERE name = 'threads'` are executed
- **THEN** the results are `('memory_limit', '2.0 GiB')` and a row whose `t` is `'VARCHAR'`

## MODIFIED Requirements

### Requirement: Session time zone
Every session SHALL have a time zone, the setting `TimeZone`, which decides
how `TIMESTAMP WITH TIME ZONE` values are read, shown, cast and taken apart
(see the `sql-types` spec, "Timestamps with time zone"). It is a session
setting (see "Setting scopes"): `SET GLOBAL TimeZone` sets the
database-wide zone that sessions use until they set their own. The setting's name SHALL match case-insensitively
(`TimeZone`, `timezone`, `TIMEZONE`) and is shown as `TimeZone`.

Statements (decided 2026-12-04; PostgreSQL and DuckDB 2.0.1 spell the
setting `TimeZone`, tested; MySQL has `SET time_zone` and Snowflake `ALTER
SESSION SET TIMEZONE`, from documentation):
- `SET TimeZone = '<zone>'` and `SET TimeZone TO '<zone>'`, and the SQL
  standard's `SET TIME ZONE '<zone>'`, SHALL set the session's zone to a
  zone named as in the `sql-types` spec, "Time zone names"; the value is a
  string literal;
- `SET TimeZone = DEFAULT`, `SET TimeZone TO DEFAULT`, `SET TIME ZONE
  DEFAULT`, `SET TIME ZONE LOCAL` and `RESET TimeZone` SHALL drop the
  session's own zone, so that the database-wide zone applies again;
- `SHOW TimeZone` SHALL return one row with the `VARCHAR` columns `name`
  and `value`: `('TimeZone', <zone>)`, the zone as "Time zone names" shows
  it. PostgreSQL and DuckDB 2.0.1 (tested) return one column named
  `TimeZone`; scratchdb returns the `name`/`value` row every setting will
  have (the reference spec's form, so step 12's `SHOW ALL` lists the same
  columns);
- `current_setting('<name>')` SHALL return the setting's value in the
  setting's type (see "Typed setting values"); `current_setting('TimeZone')`
  SHALL return the zone as `VARCHAR`, as PostgreSQL and DuckDB (tested).
  The name SHALL be a constant, otherwise the call fails with category
  `binding` and a message containing `current_setting` and `constant`.
`SET` and `RESET` SHALL return a result without columns and rows. A new
value applies from the next statement on; within one statement the zone
does not change.

The database-wide zone is the one `SET GLOBAL TimeZone` set, else the
database's default zone, which is given when the database is opened. The binary SHALL
open it with the operating system's zone (decided 2026-12-04, as DuckDB
2.0.1, tested; PostgreSQL's `initdb` writes the system's zone into its
configuration, and ClickHouse uses the server's system zone, from
documentation): the environment variable `TZ` if it names a zone (a
leading `:` ignored; an absolute path inside the zoneinfo directory names
the zone of that path), otherwise the zone that `/etc/localtime` links to
(the part of the link's target after its last `zoneinfo/`), otherwise the
name in `/etc/timezone`, otherwise `UTC`. A value that names no zone
SHALL fall back to the next source without an error. The SQL logic test
runner opens its databases with `UTC`. A server (step 16) shows its host's
zone unless a client sets one.

A value that names no zone SHALL fail with category `binding` and a
message containing the value and `time zone`, and leave the setting
unchanged. A value that is not a string literal (`SET TimeZone = 2`)
SHALL fail with category `binding` and a message containing `TimeZone`.
`SET`, `RESET`, `SHOW` or `current_setting` of a name that is no
setting (see "Setting scopes") SHALL fail with category `binding` and a
message containing the name.

#### Scenario: Set and show the time zone
- **WHEN** `SET TimeZone = 'America/New_York'`, then `SHOW TimeZone`, `SELECT current_setting('timezone') AS z, typeof(current_setting('TimeZone')) AS t` and `SELECT TIMESTAMPTZ '2024-07-01 12:00+00'` are executed in one session
- **THEN** `SET` returns no columns and no rows, `SHOW` returns the columns `name` and `value` and the single row `('TimeZone', 'America/New_York')`, the first query `('America/New_York', 'VARCHAR')` and the second `('2024-07-01 08:00:00-04')`

#### Scenario: Other spellings
- **WHEN** `SET TIME ZONE 'Asia/Tokyo'` and `SELECT current_setting('TimeZone')`, then `SET timezone TO '+05:30'` and `SELECT current_setting('TimeZone')`, then `SET TIMEZONE = 'z'` and `SELECT current_setting('TimeZone')` are executed
- **THEN** the three queries return `('Asia/Tokyo')`, `('+05:30')` and `('UTC')`

#### Scenario: Back to the default
- **WHEN** a session of a database opened with the default zone `UTC` executes `SET TimeZone = 'Asia/Tokyo'`, `RESET TimeZone`, `SHOW TimeZone`, `SET TIME ZONE 'Asia/Tokyo'`, `SET TIME ZONE LOCAL`, `SHOW TimeZone`, `SET TimeZone = 'Asia/Tokyo'`, `SET TimeZone TO DEFAULT` and `SHOW TimeZone`
- **THEN** each `SHOW` returns `('TimeZone', 'UTC')`

#### Scenario: Settings are per session
- **WHEN** one session of a database executes `SET TimeZone = 'Asia/Tokyo'` and a second session of the same database executes `SHOW TimeZone`
- **THEN** the second session's value is the database's default

#### Scenario: Default from the operating system
- **WHEN** the binary runs `scratchdb -c "SELECT current_setting('TimeZone')" --format csv` with the environment variable `TZ` set to `Asia/Tokyo`, to `:Asia/Tokyo`, to `/usr/share/zoneinfo/Asia/Tokyo`, and to `Nowhere/City` while `/etc/localtime` does not name a zone
- **THEN** the first three print the value `Asia/Tokyo`, and the last `UTC`

#### Scenario: Setting errors
- **WHEN** `SET TimeZone = 'Mars/Olympus'`, `SET TimeZone = 2`, `SET nope = 1`, `SHOW nope`, `RESET nope`, `SELECT current_setting('nope')` and `SELECT current_setting(x) FROM (VALUES ('TimeZone')) AS t(x)` are executed in a session whose time zone is `UTC`, followed by `SHOW TimeZone`
- **THEN** the first fails with category `binding` and a message containing `Mars/Olympus` and `time zone`; the second with category `binding` and a message containing `TimeZone`; the next four with category `binding` and messages containing `nope`; the last with category `binding` and a message containing `current_setting` and `constant`; and `SHOW TimeZone` returns `('TimeZone', 'UTC')`

#### Scenario: A database-wide zone
- **WHEN** in a database whose default zone is `UTC`, session A executes `SET TimeZone = 'Asia/Tokyo'`, session B executes `SET GLOBAL TimeZone = 'Europe/Berlin'`, then sessions A, B and a new session C execute `SHOW TimeZone`, then A executes `RESET TimeZone` and `SHOW TimeZone`, and B executes `RESET GLOBAL TimeZone` and `SHOW TimeZone`
- **THEN** A shows `Asia/Tokyo`, B and C show `Europe/Berlin`; after `RESET`, A shows `Europe/Berlin`; after `RESET GLOBAL`, B shows `UTC`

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
- **THEN** the row is `(true, 8388608)`, and `<tmp>` holds only `m.toml`

#### Scenario: Arrays
- **WHEN** a database is started with a config file `<tmp>/c.toml` whose lines are `file_read_directories = [`, `  "/data",   # comment`, `  'in',`, `]` and `file_write_directories = "/exports"`, and `SELECT name, value, source FROM information_schema.settings WHERE name LIKE 'file%' ORDER BY name` is executed
- **THEN** the rows are `('file_read_directories', ['/data', '<tmp>/in'] as list text, 'config file')` and `('file_write_directories', ['/exports'] as list text, 'config file')`

#### Scenario: Arrays the parser refuses
- **WHEN** a database is started with a file holding, in turn, `file_read_directories = [["/a"]]`, `file_read_directories = ["/a"` (not closed), `file_read_directories = [1]` and `file_read_directories = ["/a", ""]`
- **THEN** the first two fail with category `syntax` (the first containing `not supported in a config file`), the third with category `binding` and a message containing `file_read_directories`, and the fourth with category `type` and a message containing `file_read_directories` and `empty`

### Requirement: Bootstrap settings
The values `scratchdb serve` starts with SHALL be readable through SQL as
read-only bootstrap settings (scope `bootstrap`, see "Setting scopes"):
- `flight_port`: the port the Flight SQL listener is bound to;
  when `--listen` gave port `0`, the port the operating system chose;
- `listen`: the listener list in normal form, one entry per protocol
  that is on, `flight=127.0.0.1:<port>` with the port as given or the
  default (`0` stays `0`; `flight_port` holds the bound port);
- `tls_cert` and `tls_key`: the absolute paths of the certificate and
  private key files the server speaks TLS with (see the `server` spec,
  "TLS"), never their contents.

All four SHALL be SQL `NULL` when the process runs no server (shell, `-c`,
stdin); `tls_cert` and `tls_key` also when the server speaks plaintext. The Postgres wire protocol's `pg_port` of the reference does not
exist. For each of them:
- `SHOW <name>` SHALL return one row with the columns `name` and `value`;
- `current_setting(<name>)` SHALL return the value as `BIGINT` for
  `flight_port` and as `VARCHAR` for the others (see "Typed setting
  values"), and `SHOW` as text;
- `SHOW ALL` and `information_schema.settings` SHALL contain a row for it;
- `SET <name> = ...`, `SET GLOBAL <name> = ...`, `RESET <name>` and
  `RESET GLOBAL <name>` SHALL fail with category `binding` and a message
  containing the name, `read-only` and its option (`--listen` for
  `flight_port` and `listen`, `--tls-cert` for `tls_cert`, `--tls-key`
  for `tls_key`), and SHALL leave the value unchanged.

`listen`, `tls_cert` and `tls_key` are also config file keys of
`scratchdb serve` (see the `server` spec, "Listener selection" and
"TLS").

#### Scenario: No listener
- **WHEN** `SHOW flight_port`, `SHOW listen`, `SHOW tls_cert`, `SHOW tls_key` and `SELECT current_setting('flight_port') IS NULL AS a` are executed in a session of a database that runs no server
- **THEN** the results are the single rows `('flight_port', NULL)`, `('listen', NULL)`, `('tls_cert', NULL)`, `('tls_key', NULL)` and `true`

#### Scenario: Ports of the running server
- **WHEN** `scratchdb serve --memory --listen flight=0` listens on port `f`, and a Flight SQL client executes `SHOW flight_port` and `SHOW listen`
- **THEN** the results are the single rows `('flight_port', '<f>')` and `('listen', 'flight=127.0.0.1:0')`

#### Scenario: The default port
- **WHEN** `scratchdb serve --memory` listens on port 50051, and a Flight SQL client executes `SELECT current_setting('flight_port') AS p, current_setting('listen') AS l`
- **THEN** the result is the single row `(50051, 'flight=127.0.0.1:50051')`

#### Scenario: Listed in SHOW ALL
- **WHEN** `SELECT name FROM information_schema.settings WHERE name IN ('flight_port', 'listen', 'tls_cert', 'tls_key') ORDER BY name` is executed
- **THEN** the result is the rows `flight_port`, `listen`, `tls_cert` and `tls_key`

#### Scenario: Read-only
- **WHEN** `SET flight_port = 6000`, `SET GLOBAL flight_port = 6000`, `RESET listen`, `SET GLOBAL listen = 'flight=0'`, `SET tls_cert = 'c.pem'` and `RESET GLOBAL tls_key` are executed
- **THEN** all fail with category `binding` and a message containing the setting's name and `read-only`, the first four also `--listen`, the fifth `--tls-cert` and the sixth `--tls-key`, and `SHOW flight_port` and `SHOW tls_cert` still return `NULL`

#### Scenario: Paths of a TLS server
- **WHEN** `scratchdb serve --memory --listen flight=0 --tls-cert testdata/tls/server-ec.pem --tls-key testdata/tls/server-ec.key` is started in the repository root `<root>`, and a TLS client executes `SELECT current_setting('tls_cert') AS c, current_setting('tls_key') AS k` and `SELECT source FROM information_schema.settings WHERE name = 'tls_cert'`
- **THEN** the results are the single rows `('<root>/testdata/tls/server-ec.pem', '<root>/testdata/tls/server-ec.key')` and `('command line')`

#### Scenario: A plaintext server
- **WHEN** `scratchdb serve --memory --listen flight=0` runs and a client executes `SHOW tls_cert`
- **THEN** the result is the single row `('tls_cert', NULL)`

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

`SHOW` and `information_schema.settings` SHALL give the value as list
text, as `SELECT` prints a `VARCHAR[]` (`['/data', '/exports']`, `[]` for
the empty list); `current_setting(<name>)` SHALL return it as a
`VARCHAR[]` (see "Typed setting values"), the empty list when it is
empty, and `current_setting(<name>)::VARCHAR[]` is the same list. `RESET GLOBAL <name>`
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
- **WHEN** `SET GLOBAL file_read_directories = ['/data', '/exports']`, `SHOW file_read_directories`, `SELECT current_setting('file_read_directories') AS l` and `SELECT value, source FROM information_schema.settings WHERE name = 'file_read_directories'` are executed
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
