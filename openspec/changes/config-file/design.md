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
