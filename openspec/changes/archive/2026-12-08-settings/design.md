## Context

`session/settings.zig` (step 5.3) holds `Settings` (the session's zone)
and the `Setting` enum (`time_zone`, the read-only `data_dir`). `SET`,
`SHOW` and `RESET` run outside transactions without binding.
`Database.defaults` is the zone new sessions start with, and
`Database.checkpoint_threshold` a field that tests lower. Step 12.1 built
the `information_schema` tables per statement.

Decisions taken 2026-12-08 with the recommended options: the owner
asked for steps 12.1 to 12.3 "using your recommendations" without
being asked. DuckDB 2.0.1 was tested locally; PostgreSQL behaviour is
taken from its documentation.

## Goals / Non-Goals

**Goals:** setting scopes, `SET GLOBAL`/`RESET GLOBAL`, saved values,
`SHOW ALL`, `information_schema.settings`, `checkpoint_threshold`.

**Non-Goals:** see the proposal.

## Decisions

### D1. Three scopes, and SET GLOBAL on session settings

| Scope | `SET` | `SET GLOBAL` | Examples |
|---|---|---|---|
| session | the session's own value | the database-wide value, used by every session without its own | `TimeZone` |
| global | fails: "use SET GLOBAL" | the one value of the database | `checkpoint_threshold` (later `memory_limit`, `threads`) |
| bootstrap | fails: read-only | fails: read-only | `data_dir` (12.3: `config_file`) |

`RESET <name>` drops the session's own value of a session setting. For
a global setting it fails with a hint naming `RESET GLOBAL`. `RESET
GLOBAL <name>` drops the database-wide value, so the default applies
again (in step 12.3: the config file's value). `SET <name> = DEFAULT`
is `RESET`, and `SET GLOBAL <name> = DEFAULT` is `RESET GLOBAL`.

`SET GLOBAL` on a session setting follows DuckDB, where `SET GLOBAL`
sets the value every session uses unless it sets its own (from
documentation; the CLI has one connection, so this is not testable
there). PostgreSQL gets the same effect with `ALTER SYSTEM SET`, but only
for sessions that start afterwards, after a reload (from documentation).
The reference spec refused `SET GLOBAL` on session settings ("not a
global setting"). We deviate from it because the config file (step
12.3) sets defaults "for any `SET GLOBAL` setting" (ROADMAP, config file
row), and a server's default zone is the first such setting people
want. Open sessions that have not set the value follow at once: a
session's value is "its own, else the database's". Rejected:
only sessions started afterwards (PostgreSQL), which would make a
session's value depend on when it started.

### D2. A table of settings

`settings.zig` describes each setting once: name (matched ASCII
case-insensitively, shown as written there), scope, description, how
its text is parsed, and how its value is shown. The value types:
- **zone** (`TimeZone`): a string literal naming a zone (as before);
- **size** (`checkpoint_threshold`): a string such as `'64MiB'`,
  `'1.5 GB'` or `'1024'`, or an integer literal (bytes). Units are `B`,
  `KB`, `MB`, `GB`, `TB` (powers of 1000) and `KiB`, `MiB`, `GiB`, `TiB`
  (powers of 1024), case-insensitive, with an optional space; fractions
  are rounded down to whole bytes. A size is shown as DuckDB shows it:
  bytes below 1 KiB as `'<n> bytes'`, otherwise truncated to one
  decimal in the largest binary unit that keeps the number at least 1
  (`'16.0 MiB'`, `'1GB'` as `'953.6 MiB'`). This is DuckDB 2.0.1's
  display, tested. DuckDB requires a unit, while we also accept a bare
  number as bytes, as PostgreSQL does for memory settings in its base
  unit (from documentation). A negative size, an unknown unit or a number that does not
  fit `u64` fails with `type`, naming the setting;
- **path** (`data_dir`): read-only text or NULL.

`Session.settings` holds the session's own values as optionals.
`Database.globals` holds the database-wide values (optionals, the
source `SET GLOBAL`), and `Database.defaults` the built-in defaults
(the zone is the operating system's, which tests set). A session's
value is its own, else the global, else the default. The
`checkpoint_threshold` default stays the field tests lower.

### D3. SHOW ALL and information_schema.settings

`information_schema.settings` has the columns `name`, `value` (as
`SHOW` shows it; NULL for `data_dir` in memory), `scope` (`session`,
`global`, `bootstrap`), `source`, `source_file` and `description`.
`source` is one of:
- `default`;
- `SET`: the session's own value;
- `SET GLOBAL`: a database-wide value, also one saved in the data
  directory and restored;
- `command line` or `environment`, for bootstrap values (`data_dir`
  from `--data-dir` or `SCRATCHDB_DATA_DIR`; a database opened through
  the library API counts as `command line`);
- `config file` (step 12.3).

`source_file` is the config file's path when the source is the config
file, and NULL until step 12.3. These are PostgreSQL's `pg_settings`
columns `source` and `sourcefile` (from documentation), as the ROADMAP
row on the config file decided. `SHOW ALL` is `SELECT name, value,
source FROM information_schema.settings ORDER BY lower(name)`, run like
step 12.1's listing statements. DuckDB's `duckdb_settings()` has `name`,
`value`, `description`, `input_type` and `scope`; PostgreSQL's `SHOW
ALL` has `name`, `setting` and `description`.

`settings` is per session (its rows depend on the session's own
values), so `Held` gets the session. It is listed in
`information_schema.tables` like the other tables.

### D4. Saved settings go through the log and the catalog file

With a data directory, `SET GLOBAL` and `RESET GLOBAL` (outside any
transaction, like `SET`) first write a log record with one change of
the new tag `setting` (8): the name as stored and the value text, with
a flag for "removed". Only after the record is durable does the value
change in `Database.globals`. If writing fails, the statement fails with
`io` and nothing changes. The value text is the parse input's canonical
form, which parses back to the same value: a zone's name, or a size's
number of bytes.

`Directory.saved` (`storage/saved.zig`: name, text pairs, owned by the directory) holds
the saved values. Replay applies `setting` changes in log order, and
checkpoints write the pairs into the catalog file's new key `settings`
(an object of name to text, left out when there are none; a file
without the key has none, so the file's format version stays 1). `Database.openDirectory` turns the pairs into `globals`. A saved
value that no longer parses (a zone that this system lacks) is skipped:
the setting keeps its default, and the pair stays saved. A name that is
not a known setting is kept too (written by a later version). Attached
catalogs never write settings: settings belong to the database, whose
main data directory holds them.

Rejected: settings as part of the catalog snapshot, committed with
transactions. That would make `SET GLOBAL` transactional and run through
the merge of concurrent commits, which settings do not need (`SET` stays
outside transactions, as decided in step 8.3).

That `SET GLOBAL` saves without a statement of its own was decided on
2026-12-02 (the ROADMAP row "Persisted settings", captured here):
PostgreSQL's `SET` is per session and `ALTER SYSTEM SET` writes
`postgresql.auto.conf`; MySQL 8's `SET GLOBAL` lasts until restart and
`SET PERSIST` also writes `mysqld-auto.cnf`; Snowflake's `ALTER ACCOUNT
SET` always persists; DuckDB persists no settings; ClickHouse keeps
server settings in config files (all from documentation). Rejected: a
separate statement for persisting (`SET PERSIST`, `ALTER SYSTEM`), which
makes users choose between two lifetimes; not persisting settings.
Bootstrap settings are not saved; users, roles, grants and secrets will
be catalog objects, not settings.

### D5. checkpoint_threshold

After a commit, the log's size is compared with the effective
`checkpoint_threshold`, which until now was the field
`Database.checkpoint_threshold`. That field becomes the default. 0
means a checkpoint after every commit. DuckDB names and defaults the
setting the same way (16 MiB, tested). The `persistence` scenario that
used a test hook now uses `SET GLOBAL checkpoint_threshold = '1KiB'`.

## Risks / Trade-offs

- A log written by this version cannot be read by an older one (an
  unknown tag is damage). Formats are not frozen before a release, so
  this is accepted.
- Settings saved with values that no longer parse are skipped without
  telling anyone at opening, but the listing shows the default as their
  source.
