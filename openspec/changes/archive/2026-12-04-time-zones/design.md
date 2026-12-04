## Context

This is step 5.3 of `ROADMAP.md`, the third of the four sub-steps of step
5. Step 5.2 (dates-and-times) left the type system in this shape:
- `SqlType` has `date` (`i32` days), `time`, `timestamp` (`i64`
  microseconds) and `interval`; `Family.datetime` holds `DATE` and
  `TIMESTAMP`, which combine to `TIMESTAMP` (`sql_type.commonType`).
- `types/datetime.zig` has calendar math, `addInterval`,
  `subtractTimestamps`, `fieldOfTimestamp`, `truncate`, the text parsers
  (which return `error.TimeZone` for a zone after the time) and writers.
- `types/value.zig`: `writeText`, `toText`, `castable`, `convert`, all
  without any notion of a zone; called from the binder (constant folding,
  messages), `exec/eval.zig` (casts, messages), `exec/scan.zig` and
  `exec/prune.zig` (statistics), `exec/aggregate.zig`, `exec/subquery.zig`,
  `exec/pipeline.zig` (messages) and `cli/output.zig`.
- `parquet/metadata.zig` maps `isAdjustedToUTC=true` to `unsupported` and
  reads the legacy `TIMESTAMP_MILLIS`/`TIMESTAMP_MICROS` as `TIMESTAMP`
  (dates-and-times design D10, flagged for this step).
- The session layer is stateless: `Session` is `{ db }`; `SET`, `SHOW`
  and `RESET` are in the parser's `later_statements` ("not supported
  yet"). `Database.init(backing, io)` has no options.
- `exec/window.zig` computes `RANGE` bounds over `TIMESTAMP` keys with
  `datetime.addInterval`.

The dialect was decided with the owner on 2026-12-02, 2026-12-03 and
2026-12-04 (`ROADMAP.md` "Decided" table, the rows marked 5.3, quoted as
"decided" in the specs). Behavior was compared with DuckDB 2.0.1 and
PostgreSQL 18, both run locally; other databases from their
documentation.

## Goals / Non-Goals

**Goals:**
- `TIMESTAMP WITH TIME ZONE` as a first-class type: storage, text, casts,
  value text in the session's zone, compare/sort/hash, aggregates, window
  keys, pruning, every output format.
- Zones from the operating system's zoneinfo, read and cached by
  scratchdb's own TZif reader, including the POSIX rules of the footer for
  instants after the last transition.
- The session's time zone as the first setting, on a settings shape that
  step 11 can grow.
- `AT TIME ZONE`, the zone-aware arithmetic and functions, the clock
  functions.
- No cost for queries that do not use the new type.

**Non-Goals:** see the proposal. The most important ones: `TIME WITH TIME
ZONE`, abbreviations and POSIX strings as user zone names, embedded zone
data, other settings (step 11), `now()` as a transaction's start (step 6).

## Decisions

### D1. Storage: an instant in UTC microseconds

`SqlType.timestamptz`: `Physical.i64`, microseconds since 1970-01-01
00:00:00 UTC, the same layout as `TIMESTAMP` (Arrow `timestamp[us,
tz=<zone>]` for step 14, which names the session's zone in the field's
metadata). Compare, sort, hash, `DISTINCT`, joins, `min`/`max` and
window keys need no new code: instant order is integer order. `Value`
keeps it in `int`, as for `TIMESTAMP`. The range check is
`datetime.timestampInRange` on the UTC value.

`family()` puts it in `datetime`; `commonType` gives `timestamptz` for any
pair of `date`, `timestamp`, `timestamptz` that contains it. Because the
conversion depends on the session's zone, the binder makes it explicit as
a `cast` node (as it does for `DATE` → `TIMESTAMP`), evaluated with the
statement's zone (D6).

File schemas: `bound.zig`'s lossless-widening check (used by
`binder.Schema.combine`) refuses `timestamptz` with `date` or `timestamp`,
so "Combining file schemas" stays as specified (a binding error naming
both files).

Rejected: storing the zone or offset per value (Arrow keeps the zone per
column; PostgreSQL and DuckDB keep none per value; it would double the
width); a separate `Physical` (no operator treats it differently).

### D2. Zones: `types/timezone.zig`

```
pub const Zone = union(enum) {
    fixed: i32,              // seconds east of UTC (UTC is fixed 0)
    rules: *const Rules,     // from a TZif file
};
pub const Rules = struct {
    name: []const u8,        // the database's spelling, e.g. "Europe/Berlin"
    transitions: []const i64,// UTC seconds, ascending
    kinds: []const u8,       // index into offsets, per transition
    offsets: []const Offset, // { utoff: i32 seconds, dst: bool }
    initial: u8,             // offset before the first transition
    footer: ?Posix,          // rule for instants after the last transition
};
```

Operations, all on microseconds:
- `offsetAt(zone, utc) i32`: before the first transition `initial`;
  between transitions a binary search; after the last one the footer
  (`Posix.offsetAt`: the year's two changes computed from `Mm.w.d`, `Jn`
  or `n` rules with their times, O(1)); without a footer the last offset.
- `toLocal(zone, utc) i64 = utc + offsetAt(utc) × 10⁶`.
- `toUtc(zone, local) i64`: the candidate offsets are the offsets in
  effect one day before and one day after `local` read as UTC (zones
  change by less than a day). A candidate `o` is valid if
  `offsetAt(local − o) == o`. Two valid ones: the overlap, take the
  smaller offset (the later instant); one: it; none: the gap, take the
  offset before the gap, so `local − o_before` lands after the change and
  shows as `local` plus the gap. Checked against PostgreSQL 18 and DuckDB
  2.0.1 in `Europe/Berlin` (spring gap and autumn overlap of 2024).
- `name(zone, buf)`: the rules' name, `UTC` for `fixed 0`, else
  `+hh:mm`.

The TZif reader (`timezone.parse(arena, bytes)`) reads version 2+ files:
the header, skips the 32-bit block, reads the 64-bit block (transition
times, type indexes, `ttinfo` records; leap-second records are skipped:
zoneinfo's `right/` files are not the default and POSIX time ignores
them), then the footer line. A version 1 file uses its 32-bit block and
has no footer. Every count is checked against the remaining bytes before
anything is allocated, indexes are checked against the counts,
transitions must ascend, offsets must lie within ±26 hours: a file that
fails any check is "not a valid time zone file" (`execution`). The POSIX
footer parser accepts what `zic` writes: names (letters or `<...>`),
offsets `[+-]hh[:mm[:ss]]` with POSIX sign (west positive), and rules
`Mm.w.d`, `Jn`, `n` with optional `/time` (which may be negative or
above 24 hours, as `zic` writes for some zones). It is internal: users
cannot name POSIX strings as zones (decided).

Both parsers read bytes from files that a user controls (`TZDIR`), so
they get fuzz tests with seed inputs (the fixtures of D11).

Per-row cost: a conversion is a binary search over a zone's transitions
(about 150 for `Europe/Berlin`). Kernels keep the last interval found
(`[start, end)`, offset) in a small `timezone.Cursor` per batch, so runs
of nearby instants cost a comparison each.

Rejected: the C library's `localtime_r`/`mktime` (one process-wide zone
through `TZ`, not per session; no control over gaps and overlaps; not
available in static builds); ICU (huge; it is what DuckDB embeds);
embedding the data (decided 2026-12-02).

### D3. Finding and caching zones: `timezone.Zones`

The `Database` owns a `timezone.Zones`: the zoneinfo directory (an option
of `Database.init`, D4), and a map from lower-case name to loaded
`*Rules`, allocated with the database's (accounting) allocator and freed by
`deinit`. Loaded rules never change or go away while the database lives,
so a `Zone` can be held by value anywhere (sessions, results) without
lifetimes to track.

`Zones.lookup(io, name) Error!Zone`:
1. `UTC`/`Z` (any case): `fixed 0`; `[+-]hh[[:]mm]` with hours ≤ 15 and
   minutes ≤ 59: `fixed` (ISO sign, decided).
2. Validate the name: components of letters, digits, `_`, `+`, `-`,
   separated by single `/`, no `.`/`..` component, not starting with `/`.
   Anything else is unknown without touching the file system, so no name
   can leave the directory.
3. The map (lower-case key): a hit returns it.
4. Open `<dir>/<name>` as given; if missing, find the name
   case-insensitively: on first need, the directory tree is walked once
   (through `std.Io`), and every regular file whose first four bytes are
   `TZif` is listed by its relative path; the list is kept. A name is
   found case-insensitively only if exactly one entry matches. The file is
   read (at most 256 KiB, the largest real file is under 4 KiB), parsed and
   cached under the lower-case name, with the database's spelling as
   `Rules.name` (the path found, so `europe/berlin` shows as
   `Europe/Berlin`).
5. Not found: unknown. If the directory itself does not exist, the
   message says so (spec "Without a time zone database").

Files that are not TZif (`zone.tab`, `tzdata.zi`, `leapseconds`) never
match because of the magic check. Symbolic links (`/usr/share/zoneinfo`
itself on macOS, links between zone names on Linux) are followed; the
name shown is the one asked for, not the link's target, as PostgreSQL
does.

The map and the name list are guarded by a mutex: today
one thread runs statements, but the Flight SQL server (step 14) runs
sessions concurrently, and a lookup is rare (once per zone name per
database, then a map read).

### D4. Session state, the database's default and settings

```
Database.init(backing, io, options: Options)
pub const Options = struct {
    zoneinfo_dir: []const u8 = "/usr/share/zoneinfo",
    time_zone: []const u8 = "UTC",   // the default for new sessions
};
```

`Database.init` resolves `time_zone` through `Zones` (an unknown name
falls back to `UTC`, as the spec requires of the binary's sources) into
`default_time_zone: Zone`. `Session` grows `settings: Settings = { .time_zone }`,
initialized from the database's default. Step 11 turns `Settings` into a
table of named settings; today it has one field, and the statements of
D7 address it by name through one function (`settings.find(name)`), so
the name matching, the errors ("unknown setting", "not a global
setting") and `SHOW`'s `name`/`value` row are already the shape step 11
generalizes.

The binary (`cli.run`) computes the default from the operating system in
`session/local_zone.zig` (`localZoneName(io, environ, buf) ?[]const u8`),
in the order of the spec: `TZ` (a leading `:` dropped; an absolute path
with `/zoneinfo/` in it reduced to the part after the last one), the
target of `/etc/localtime` (`readLink`, the part after the last
`zoneinfo/`; macOS links to `/var/db/timezone/zoneinfo/Europe/Berlin`),
the first line of `/etc/timezone` (Debian), else `UTC`. Each candidate is
checked with `Zones.lookup`; one that fails moves on to the next. The
zoneinfo directory is `TZDIR` if set (as glibc and macOS's libc honor it),
else `/usr/share/zoneinfo`. It lives in `session` because the server of
step 14 needs it too.

The SQL logic test runner and the unit tests open databases with the
defaults (`UTC`, the system's zoneinfo); unit tests of zones pass
`testdata/zoneinfo` (D11) instead.

Rejected: `TZ` read inside the library (the library should not depend on
the process environment; embedders choose); a global default shared by
all databases.

### D5. The statement's start and zone

`Session.execute` reads the real-time clock once (through `std.Io`,
truncated to microseconds) and takes the session's zone, and passes both
down:
- `plan.binder.Env` gets `time_zone: Zone`, `zones: *Zones`, `now: i64`;
- `exec.pipeline.Env` gets `time_zone: Zone`, `zones: *Zones`;
- `exec.eval.Context` gets them from `Exec.context`;
- `Result` gets `time_zone: Zone`, the zone its values are shown in.

`current_timestamp`, `now()`, `localtimestamp` and `current_date` are
folded by the binder into constants from `env.now` (the clock functions
have no arguments, so one constant per statement is exactly the
specified behavior; subqueries are bound in the same binder and see the
same `now`). When step 6 adds transactions, the session keeps the
transaction's start instead and passes that (a decision for step 6,
recorded in `ROADMAP.md`).

### D6. Conversions take the zone

`value.convert`, `value.writeText` and `value.toText` get a `zone: Zone`
parameter, used only when a `TIMESTAMP WITH TIME ZONE` is read, written
or converted to or from a local type. Making the parameter explicit at
every call site (instead of a variant of each function) lets the compiler
find every place a value is shown, so none can silently show UTC. Call
sites pass the statement's zone (binder, eval, scan/prune statistics,
messages), the result's zone (CLI, SLT runner) or `.{ .fixed = 0 }` where
no zone-dependent value can occur (tests of other types).

Casts per row in `exec/eval.zig` are typed loops for the new pairs
(`timestamptz` ↔ `timestamp`/`date`/`time`), each with a
`timezone.Cursor` (D2), instead of the row-by-row `value.convert` path.

`datetime.parseTimestamp` gets a variant that returns the zone part
(`ParsedTimestamp { local: i64, zone: ?ZoneText }`, where `ZoneText` is
`utc`, an offset in seconds, or a name); `TIMESTAMP` text still fails on
a zone (now with the hint of the spec), `TIMESTAMPTZ` text resolves a
named zone through `Zones` (an unknown one is a `type` error naming the
text, as invalid text is) and converts with `toUtc`. Offsets in text may
have seconds (`-04:56:02`, as value text writes them), zone names may not.

`writeTimestampTz(w, utc, zone)`: `writeTimestamp(toLocal)` then the
offset (`+hh`, `:mm` if not zero, `:ss` if not zero). Years 0 and 10000,
reachable only through the local time of an instant at the range's ends,
are written as `0000` and `10000` (the 5.2 writer already pads to four
digits).

### D7. Parsing

`sql/parser.zig`:
- Typed literals: `TIMESTAMPTZ '...'` and `TIMESTAMP WITH TIME ZONE
  '...'` (the type name joined as `typeName` already joins it) become
  `typed_literal` with the type name `TIMESTAMP WITH TIME ZONE`.
- `AT TIME ZONE expr` and `AT LOCAL`: a postfix form parsed after unary
  operators and `::`, before `^`/`*`, as PostgreSQL's precedence table
  has it; `ast.Expr.at_time_zone { operand, zone: ?*Expr }` (null:
  `LOCAL`). `AT` is taken only when the next words are `TIME ZONE` or
  `LOCAL`, so `x at` stays an alias.
- `SET`, `SHOW`, `RESET` leave `later_statements`:
  `ast.Statement.set { name, value: .{ literal | default | local }, global: bool }`,
  `.show { name }`, `.reset { name }`. Forms: `SET [GLOBAL] name {= | TO}
  {expr | DEFAULT}`, `SET TIME ZONE {expr | LOCAL | DEFAULT}` (name
  `TimeZone`), `RESET name`, `SHOW name`. `SHOW ALL`, `SHOW TABLES`, and
  `SET GLOBAL` of a name other than `TimeZone` keep the "not supported
  yet" syntax error (they arrive in step 11). A name is an identifier or
  a quoted identifier, dotted parts joined (`datafusion.x.y` stays
  parseable for the pending records).
- The clock words need nothing: `current_date`, `current_timestamp` and
  `localtimestamp` are names; the binder resolves a name that is no
  column (D8). `now()` is an ordinary call.

### D8. Binding

`plan/binder.zig`:
- Type names: `TIMESTAMP WITH TIME ZONE`, `TIMESTAMPTZ` in the type
  registry (`types/registry.zig`); `TIME WITH TIME ZONE`, `TIMETZ` fail
  with the hint; precision parameters on the new names fail as on
  `TIMESTAMP`.
- A name that resolves to no column and is `current_date`,
  `current_timestamp` or `localtimestamp` (case-insensitive) becomes the
  constant (D5); so columns take precedence (spec "Columns take
  precedence").
- `at_time_zone` and `timezone(zone, x)` bind to one call kind
  `.at_time_zone`: `x` cast as the spec says (a quoted literal to
  `TIMESTAMPTZ`, a `DATE` to `TIMESTAMP`), result type flipped. A
  constant zone is resolved at bind time into the call (`call.zone:
  ?Zone`; an unknown constant zone is still an `execution` error, raised
  when the call is bound, which is before any row: the category is the
  same either way); a non-constant zone is resolved per row (D9). `AT
  LOCAL` binds with `env.time_zone`.
- Arithmetic: `bound.TemporalOp` gets `tstz_add_interval`,
  `tstz_sub_interval` (the interval negated) and `tstz_sub_tstz`;
  `timestamp - timestamptz` and the like cast the local side first. They
  are evaluated with the statement's zone, which the plan does not carry:
  the binder records nothing zone-specific in the plan except resolved
  constant zones, so a plan is only valid for the statement it was bound
  in (as today).
- `date_part` fields `timezone`, `timezone_hour`, `timezone_minute`
  (`datetime.Field`), valid only for `TIMESTAMPTZ`; other fields of a
  `TIMESTAMPTZ` read its local time. `date_trunc` accepts `TIMESTAMPTZ`
  and keeps the type. `make_timestamptz` with six or seven arguments.
- `current_setting(name)`: a constant name, folded to the setting's
  value at bind time.
- Literal adaptation: a quoted literal next to a `TIMESTAMPTZ` becomes
  one (in the session's zone when it has none).
- `RANGE` frames: a `TIMESTAMPTZ` key takes `INTERVAL` offsets like a
  `TIMESTAMP` key; `bound.Frame` notes that bounds are computed in the
  zone.

`SET`/`SHOW`/`RESET` are not bound: like `LOAD`, the session runs them
(`session/settings.zig`). `SET`'s value must be a string literal; it is
resolved with `Zones.lookup` (an unknown zone: `binding`, the setting
unchanged).

### D9. Execution

`exec/eval.zig` and the temporal kernels:
- `tstz ± interval`: `toLocal`, then `datetime.addMonths`/days on the
  local value, `toUtc`, then the microseconds added to the UTC value; each
  step range-checked (`execution` "out of range"). With a zone whose
  offset is constant (`fixed`), this equals `TIMESTAMP` arithmetic on the
  UTC value, and the kernel takes that path.
- `tstz - tstz`: `datetime.subtractTimestamps` on the UTC values (as
  PostgreSQL; spec "Differences are elapsed time").
- `EXTRACT`: `toLocal` and `fieldOfTimestamp`, except `epoch` (UTC
  value) and the zone fields (`offsetAt`).
- `date_trunc`: `toLocal`, `datetime.truncate`, `toUtc`.
- `at_time_zone`: with a resolved zone, `toUtc` or `toLocal` per row
  through a `Cursor`; with a per-row zone, the batch's distinct zone
  strings are looked up once each through `Context.zones` (a small map in
  the batch arena), NULL zones giving NULL.
- `make_timestamptz`: `make_timestamp`'s checks, then `toUtc` in the
  given or the session's zone.

`exec/window.zig`: `computeBounds` over `TIMESTAMPTZ` keys calls the
zone-aware addition. It is monotonic in the key (a later instant plus the
same interval is never earlier), so the forward pointers of step 4.5.2
stay correct.

Nothing changes for queries without `TIMESTAMPTZ` values: the zone is
only passed along.

### D10. Parquet

`parquet/metadata.zig`, `mapType`:
- `TIMESTAMP(unit, isAdjustedToUTC=true)` → `TIMESTAMPTZ` with the same
  output kinds as the naive units (`ts_ms`, `ts_us`, `ts_ns`): only the
  SQL type differs, the values are already UTC microseconds;
- legacy `TIMESTAMP_MILLIS`/`TIMESTAMP_MICROS` without a logical type →
  `TIMESTAMPTZ` (decided; **breaking**);
- `TIME(unit, true)` → `TIME`, as `TIME(unit, false)` (decided);
- `INT96` stays `TIMESTAMP`.
Statistics convert as for `TIMESTAMP`. Pruning needs no new code: the
binder has already cast a `TIMESTAMP` or `DATE` constant compared with a
`TIMESTAMPTZ` column to a `TIMESTAMPTZ` constant (folded in the
session's zone), and `exec/prune.zig` compares integers; its `convert`
calls get the statement's zone (D6).

### D11. Fixtures

- `zoned.parquet` (spec "Parquet type mapping"): written by pyarrow, then
  its footer rewritten by `scripts/fixtures.py`: `legacy_ms`/`legacy_us`
  are written as UTC timestamps (pyarrow adds the legacy converted type
  only then, tested) and lose their `logicalType` (SchemaElement field
  10); `t_utc` is written as `TIME` and gets `isAdjustedToUTC = true`
  (pyarrow writes times as not adjusted, tested). A small Thrift compact
  decoder and encoder for the footer (the fixtures script already has a
  varint reader) re-serializes the `FileMetaData` and writes the new
  footer length; data pages before the footer do not move. `h` is
  pyarrow's `float16`, which it writes as `FLOAT16` (tested).
- `zoned_pruning.parquet`: two row groups of one row, the second damaged
  by the existing `damage_row_group`.
- `zones_mixed/a.parquet`, `zones_mixed/b.parquet`.
- `testdata/zoneinfo/`: copies of `UTC`, `Europe/Berlin`,
  `America/New_York` and `Asia/Kolkata` from the system's zoneinfo (the
  tz database is in the public domain), plus `Test/Slim`, compiled by
  `zic -b slim` from a small source in `testdata/zoneinfo-src/` (a
  Berlin-like zone whose transitions end early, so instants after them
  need the footer rules), and `Test/NoFooter` (version 1). Unit tests
  embed them (`unit_fixtures` in `build.zig`); the TZif and footer fuzz
  tests start from them. `testdata/README.md` describes them and how to
  regenerate `Test/Slim` (`zic` is only needed for that).

### D12. Errors

| Situation | Category | Message contains |
|---|---|---|
| Unknown zone in an expression | `execution` | the name, `time zone` |
| Unknown zone in `SET` | `binding` | the name, `time zone` |
| Unknown zone in `TIMESTAMPTZ` text | `type` | the text |
| No zoneinfo directory | as above | also the directory |
| Invalid TZif file | `execution` | the name, `not a valid time zone file` |
| Zone in `TIMESTAMP`/`TIME` text | `type` | `time zone`; hint `TIMESTAMPTZ` |
| `TIME WITH TIME ZONE` | `binding` | `TIME ZONE`; hint `TIMESTAMP WITH TIME ZONE` |
| Unknown setting | `binding` | the name |
| `SET GLOBAL TimeZone` | `binding` | `TimeZone`, `not a global setting` |

## Risks / Trade-offs

- [Results depend on the host's tz database] → The specs use zones and
  years whose rules have not changed for decades (Berlin, New York,
  Kolkata, Tokyo in 2024 and 2060, New York in 1850). CI runs on Ubuntu
  (tzdata installed) and macOS. A machine without `/usr/share/zoneinfo`
  fails the zone-name records; the spec says so, and such a machine is
  not a supported development host.
- [`CET`, `EST5EDT` depend on the database version] → tzdata 2024b made
  `CET` a link to `Europe/Brussels`; its summer offset stays +02, which is
  all the scenario checks.
- [Per-row zone lookups] → cached per batch; the first lookup of a name
  reads one small file.
- [Case-insensitive lookup walks the directory] → once per database, only
  when an exact spelling is missing (about 600 files, a few
  milliseconds).
- [Breaking: legacy timestamp columns change type] → decided; called out
  in the commit (`feat!`) and the spec.
- [`Database.init` signature changes] → every caller is in this
  repository (CLI, SLT runner, tests); `Options` has defaults.
- [`now()` folded at bind time] → correct for a statement; step 6 must
  pass the transaction's start instead (recorded in `ROADMAP.md`).

## Migration Plan

None beyond the breaking type change of legacy Parquet timestamps, which
needs no data migration: queries comparing such a column with a
`TIMESTAMP` constant keep working (the constant is cast in the session's
zone; in a UTC session the results are unchanged).

## Open Questions

None. The `DATE AT TIME ZONE` reading (DuckDB's: midnight in that zone;
PostgreSQL reads the date as an instant in the session's zone) was chosen
while specifying, as the more natural reading of the expression; the
owner reviews it with this proposal.

## Implementation notes

What implementing changed or settled, against the decisions above:

- **D2, `toUtc`:** the candidates are the offsets a day before, at and a
  day after the local time read as UTC (three, not two), so a zone with a
  large offset still sees the transition near the real instant. Of the
  valid candidates the smaller wins; with none (a gap) the smaller
  candidate, which is the offset before the gap. `timezone.Cursor` keeps
  the interval of the last lookup (also in the footer's years).
- **D3, finding names:** no directory walk. A name is resolved component
  by component: an exact entry first, else the only case-insensitive one.
  Opening the path as given is not enough on case-insensitive file systems
  (macOS), where `europe/berlin` opens and would be shown in the wrong
  spelling. A file that is not TZif is unknown, a TZif file that fails a
  check is "not a valid time zone file".
- **D3, memory:** `Zones.init` allocates nothing and borrows the directory
  name; the cache's arena uses the database's backing allocator, not the
  accounting allocator, because `Database.init` returns the database by
  value (the accounting allocator's address is not final there) and looks
  up the default zone. Zone rules are a few KiB.
- **D4:** `cli.Io` carries `session.Database.Options`; `main` fills them
  from `TZ` and `TZDIR` through `session.local_zone.databaseOptions`. The
  spec's case "`TZ=Nowhere/City` while `/etc/localtime` names no zone" is
  a unit test of `localZoneName` with injected paths only: a build step
  cannot control the host's `/etc/localtime`.
- **D6:** `value.convert` takes a `timezone.Context` (the zone and the
  `Zones` for names in text), `writeText`/`toText` a `Zone`. A cast from
  `TIMESTAMPTZ` to `TIMESTAMP` or `DATE` whose local time leaves the years
  1 to 9999 fails with `type` ("out of range"), as every cast does. `DATE`
  text followed by a zone name is the time-zone error too.
- **D7:** `SHOW ALL`, `SHOW TABLES` (and the other `SHOW` words of step
  11) fail with "SHOW ... is not supported yet", `SET GLOBAL` of another
  name with "SET GLOBAL statements are not supported yet" (`syntax`).
  `TIMESTAMP(3) WITH TIME ZONE` parses (precision before the words) and is
  refused like `TIMESTAMPTZ(3)`.
- **D9, no fixed-offset fast path:** adding months or days to an instant in
  a fixed-offset zone is not `TIMESTAMP` arithmetic on the UTC value when
  the offset moves the local date across midnight (`2024-01-30 23:00Z` in
  `+02` plus a month is `2024-02-28 23:00Z`, not `02-29`). Every zone goes
  through `timezone.addInterval` with a cursor, which costs a comparison
  per row for a fixed zone.
- **D9, contexts:** aggregation, joins and windows build their own
  `eval.Context`s; each now carries the statement's `timezone.Context`, so
  casts in `WHERE` under aggregation, join conditions and window inputs use
  the session's zone.
- **SQL logic tests:** the runner keeps one session per file (it opened one
  per record), so a `SET` holds for the rest of the file.
