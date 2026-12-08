## Context

Step 12.2 gave every setting a scope and a source: a session's value is
its own, else the database's (`SET GLOBAL`, saved in the data directory),
else the default (`settings.View`). Bootstrap values come from the
command line or the environment (`data_dir`). The ROADMAP row "Config
file for bootstrap settings" (decided 2026-12-02 and 2026-12-03) fixes
the file's format (TOML, read by our own parser), its names (the key's
full dotted path), where it is found, the precedence, the error for
unknown keys and the listing's `source`/`source_file`. This design
settles what that row leaves open.

Decisions taken 2026-12-08 with the recommended options: the owner
asked for steps 12.1 to 12.3 "using your recommendations" without
being asked.

## Goals / Non-Goals

**Goals:** the TOML parser, `--config`/`SCRATCHDB_CONFIG`,
`<data-dir>/scratchdb.toml`, the file as a source of bootstrap values and
of defaults, errors at startup, the `config_file` setting.

**Non-Goals:** see the proposal.

## Decisions

### D1. Which TOML the parser reads

`src/types/toml.zig` reads TOML 1.0 as far as the settings need it, and
refuses the rest with an error naming the line, so that a file that
parses means what TOML says it means:

| Read | Refused ("not supported in a config file") |
|---|---|
| comments, blank lines, spaces and tabs, LF and CRLF line ends | multi-line strings (`"""`, `'''`) |
| bare keys (`A-Za-z0-9_-`), quoted keys (`"..."`, `'...'`), dotted keys (`a.b = 1`, spaces around dots allowed) | arrays (`[1, 2]`) |
| tables (`[name]`, `[a.b]`) | inline tables (`{ a = 1 }`) |
| basic strings with every TOML escape (`\b \t \n \f \r \" \\ \uXXXX \UXXXXXXXX`), literal strings | arrays of tables (`[[name]]`) |
| integers: decimal with `_` between digits and a sign, `0x`, `0o`, `0b` | offset and local date-times, dates and times |
| floats: fraction and exponent, `inf` and `nan` with a sign | |
| `true`, `false` | |

As TOML requires, a key defined twice, a table defined twice, a key and
a table of one name, invalid UTF-8, control characters in strings,
leading zeros (`012`), an integer beyond 64 bits and anything after a
value but a comment are errors. The file may be at most 1 MiB. The
parser yields a flat list of entries (the full dotted key as its parts,
the value, the line), allocates in the caller's arena, never panics on
input, and reports the first error with its line and column. It is
fuzzed with seed inputs like the other parsers.

Later settings that need arrays (`startup_extensions` is a string,
step 23) or other forms extend the parser then. Rejected: the whole of
TOML now (dates and inline tables would be code without a setting that
reads them); a key = value format of our own (the TOML decision of
2026-12-02 stands).

### D2. Names and values

A key's dotted path, parts joined by `.`, is the setting's name, matched
ASCII case-insensitively as in `SET`: `TimeZone = "Europe/Berlin"`,
`checkpoint_threshold = "64MiB"`. A value is taken as `SET` takes it: a
string goes through the setting's parsing (`settings.parseText`); an
integer is a number of bytes for a size, and an error for other
settings; floats and booleans are errors for every setting today. So the
file accepts exactly what `SET GLOBAL` accepts, and gives the same
messages, prefixed with the place.

Two keys that name one setting (`TimeZone` and `timezone`) are an error
naming both lines, as TOML makes a key defined twice an error. The
setting `config_file` cannot be set in a file. `data_dir` is a string;
a relative path is taken relative to the directory of the config file,
so a file can sit next to its data and be read from anywhere (a value
that depends on the working directory of a service is a common mistake).
PostgreSQL resolves its `data_directory` the same way only when it is
absolute (from documentation); this choice is ours.

### D3. Finding the file

1. `--config <path>` or `--config=<path>` (a usage error, exit code 2,
   without a value); else `SCRATCHDB_CONFIG` (empty counts as unset).
   The file must exist: a missing or unreadable file is an `io` error.
2. Else, with a data directory, `<data-dir>/scratchdb.toml` if it exists;
   a missing one is no error. Here `data_dir` is an error ("set it with
   --data-dir"), since the file's place already says where the data is.
3. Else no file.

Only one file is read. With a named file, `<data-dir>/scratchdb.toml` is
not read too. A relative path is taken relative to the working
directory, and `config_file` shows the absolute path. An existing
directory whose only entry is `scratchdb.toml` is set up as a new data
directory, so a user can write the file first and then start (it is
kept; the directory check of `persistence` ignores it).

### D4. Precedence and sources

`settings.View` grows one level: a session's value is its own, else
`SET GLOBAL`'s, else the file's (`Database.file`), else the default. So
`SET GLOBAL` overrides the file, and `RESET GLOBAL` drops the saved
value and lets the file's apply again, as decided. Bootstrap values:
`--data-dir`, else `SCRATCHDB_DATA_DIR`, else the file's `data_dir`,
else in memory. The source `config file` comes with `source_file`, the
file's absolute path, in `information_schema.settings`.

The new read-only bootstrap setting `config_file` holds the absolute
path of the file read, else NULL. Its source is `command line`,
`environment`, or `default` for `<data-dir>/scratchdb.toml`.
PostgreSQL's `config_file` shows the same (from documentation).

The file is read once, at start; a change needs a restart. PostgreSQL
rereads its file on `SIGHUP` or `pg_reload_conf()` (from documentation).
Rejected for now: reloading, which would have to say what happens to
values sessions already use.

### D5. Errors stop startup

Every problem with the file stops startup before the data directory is
opened (nothing is created or locked), with exit code 1 and the error
written as for a failed statement. The message starts with
`<path>:<line>: ` (`<path>` as given):

| Problem | Category | Message |
|---|---|---|
| the file cannot be read, or is larger than 1 MiB | `io` | names the path |
| TOML syntax, or a refused TOML form | `syntax` | what was expected, with line and column |
| a key that names no setting | `binding` | `unknown setting "<key>"`; hint `did you mean "<name>"?` for the setting with the smallest edit distance, at most 2 (ignoring case), else `SHOW ALL lists the settings` |
| a setting given twice | `binding` | both lines |
| `data_dir` in `<data-dir>/scratchdb.toml`, `config_file` anywhere | `binding` | the key and where to set it |
| a value the setting does not accept | as `SET` (`binding` or `type`) | as `SET` |

PostgreSQL refuses unknown names in `postgresql.conf`, MySQL refuses
unknown options, ClickHouse ignores unknown elements (from
documentation; ROADMAP row).

### D6. Code

- `types/toml.zig`: `parse(a, text, *Failure) error{Syntax, OutOfMemory}![]Entry`,
  `Entry { key: []const []const u8, value: Value, line: u32 }`,
  `Value = union { string, integer: i64, float: f64, boolean }`.
- `session/config.zig`: `load(...)` reads the file through the
  database's `std.Io` and turns entries into `settings.FileValues`
  (time zone, checkpoint threshold, data directory) with the checks of
  D2 and D5; the near-miss hint (Levenshtein over the setting names).
- `Database.loadConfig(path, how, d)`: `how` says whether the file was
  named (and by which source) or is the data directory's (optional,
  `data_dir` refused); it sets `Database.file`, `config_path` and
  `config_source`. The CLI calls it before `openDirectory` and takes the
  file's `data_dir` when neither the option nor the variable gave one.

## Risks / Trade-offs

- A config file that sets `TimeZone` to a zone this system lacks stops
  startup, while a saved `SET GLOBAL` value is skipped (step 12.2): the
  file is the operator's, read at every start, and an error there should
  be seen; a saved value may come from another machine.
- Refusing TOML forms may surprise users who copy examples from other
  tools; the message names the form and the line.

## The ROADMAP row this change captures

The row "Config file for bootstrap settings" of `ROADMAP.md`'s
"Decided" table, as it stood when this change was archived; its parts
for steps 16 and 23 stay in `ROADMAP.md`:

> Config file for bootstrap settings (decided 2026-12-02): bootstrap values (`--data-dir`, `--listen` and ports, the switch that allows extension loading for `serve`, later TLS paths) come from command-line flags, environment variables (`SCRATCHDB_*`) or a config file, so a server's setup can live in one file instead of a long command line. They stay read-only through SQL and readable there, as before. The file is TOML (decided 2026-12-02): typed values, comments and `[sections]`, familiar from current tooling; key = value lines as in `postgresql.conf` and JSON (in Zig std, but no comments) were the alternatives. Besides bootstrap values the file may set defaults for any `SET GLOBAL` setting (decided 2026-12-02); a value saved with `SET GLOBAL` overrides the file's, and `RESET GLOBAL` makes the file's value apply again, as `postgresql.auto.conf` overrides `postgresql.conf` in PostgreSQL and `mysqld-auto.cnf` overrides `my.cnf` in MySQL 8 (from documentation); rejected: a setting in the file is locked against `SET GLOBAL`; bootstrap values only. A key's full dotted path is the setting's name, as in `SET` and `SHOW` (decided 2026-12-02): `memory_limit = "8GiB"` at the top level, `[s3]` with `region = ...` for an extension's `s3.region`, as PostgreSQL names extension settings in `postgresql.conf`; rejected: sections with their own short names (`[memory] limit`), renaming all settings hierarchically (`memory.limit`, as DataFusion and Spark). The file is named by `--config <path>` or `SCRATCHDB_CONFIG`; without them, `<data-dir>/scratchdb.toml` is read if it exists, and a `data_dir` key in it is an error (decided 2026-12-02), as PostgreSQL reads `postgresql.conf` from its data directory unless `config_file` names another (from documentation); the in-memory CLI reads no file unless asked. Rejected: explicit only; fixed search paths (`/etc/scratchdb/`, `~/.scratchdb/`, as MySQL); a per-user file for runs without a data directory. Precedence (decided 2026-12-02): bootstrap values come from a flag, else an environment variable, else the file, else the default; other settings from a value saved with `SET GLOBAL`, else the file, else the default. Flags and `SCRATCHDB_*` variables exist only for bootstrap values; rejected for now (can be added later without breaking anything): a generic `--set name=value` flag as PostgreSQL's `postgres -c` and `clickhouse local --name=value`, and an environment variable for every setting as Grafana's `GF_*` (from documentation). A key that names no known setting stops startup with an error naming the key, file and line, with a hint for a near miss (decided 2026-12-02); a dotted key whose prefix names an extension in `startup_extensions` is checked once that extension has loaded, and if it failed to load, its keys are ignored and listed with the extension's error. PostgreSQL rejects unknown names in `postgresql.conf` but keeps `ext.name` as placeholders until the extension loads; MySQL refuses unknown options unless prefixed `loose-`; ClickHouse ignores unknown elements in `config.xml` (from documentation). Rejected: a warning only; an error also for keys of an extension that failed to load. The file is parsed by our own TOML parser (decided 2026-12-03, replacing the choice of 2026-12-02 for the Zig library `sam701/zig-toml`): configuration input is small, TOML is a short specification, and our own parser follows our no-panic rule, reports positions in our diagnostics, never lags behind a Zig release, and is fuzzed with the other parsers. It implements what the settings need, and step 12's design states which parts of TOML 1.0/1.1 it accepts. Rejected: `sam701/zig-toml` (MIT, active, but `minimum_zig_version` 0.15.1 and a crash on out-of-range integers fixed only in November 2026); a C library (tomlc99/tomlc17); smaller or stale Zig libraries (`mattyhall/tomlz`, `aeronavery/zig-toml`, last pushed 2024). The settings listing of step 12 shows each value's source (default, config file, environment, command line, saved by `SET GLOBAL`, or the session's `SET`) and, for the config file, its path (decided 2026-12-02), as PostgreSQL's `pg_settings` (`source`, `sourcefile`); rejected: only a `changed` flag (ClickHouse `system.settings`); no source (DuckDB `duckdb_settings()`) (from documentation). PostgreSQL reads `postgresql.conf` (`key = value`, in the data directory or named by `-c config_file`) with flags overriding it, and `pg_settings` shows each value's source and file; MySQL reads `my.cnf` (INI) from several fixed paths plus `--defaults-file`; ClickHouse reads `config.xml`/YAML with a `config.d/` drop-in directory; DuckDB and SQLite have no server config file (all from documentation). Rejected: flags and environment variables only
