## Context

This is step 5.2 of `ROADMAP.md`, the second of the four sub-steps of step
5. Step 5.1 (numeric-types) left the type system in this shape:
- `SqlType` (`src/types/sql_type.zig`) is a union of `null`, `boolean`, the
  numeric types, `decimal`, `varchar` and `added`; `Family` is `null`,
  `boolean`, `numeric`, `text`. `Physical` layouts are `none`, `boolean`,
  `i8` to `i128`, `f32`, `f64`, `string`; `exec/vector.zig`'s `Data` has one
  slice per layout, and sort, hash, compare and aggregates switch on it.
- `Value` (`types/value.zig`) keeps every integer type in `int: i64`;
  casts and constants go through `value.convert`.
- The binder casts arithmetic operands to the type the operator computes in
  (`bound.Expr.arith`: both `BIGINT`, `DOUBLE` or `DECIMAL`), and comparison
  operands to their common type, so `exec/eval.zig` switches on one layout.
- Type names resolve through the registry (`types/registry.zig`).
- `RANGE` frames compute bounds in `bound.Frame.range_type` (`DOUBLE` or
  `DECIMAL(38,s)`), with one forward pointer per bound (`exec/window.zig`,
  `computeBounds`).
- `parquet/metadata.zig` maps `DATE`, `TIME`, `TIMESTAMP` and `INT96` to
  `unsupported`; `parquet/file.zig` decodes through a `Kind` per physical
  type × output layout.
- Hive partition values infer `BIGINT` or `VARCHAR` (`plan/partition.zig`).

The dialect was decided with the owner on 2026-12-03 (`ROADMAP.md`
"Decided" table, fourteen rows, quoted as "decided" in the specs). Behavior
was compared with DuckDB 2.0.1 (run locally); PostgreSQL behavior is from
its documentation unless a spec says "tested".

## Goals / Non-Goals

**Goals:**
- `DATE`, `TIME`, `TIMESTAMP` and `INTERVAL` as first-class types: storage,
  literals, casts, value text, compare, sort, hash, aggregates, windows,
  pruning, JSON output.
- The arithmetic and the small function set the decisions name.
- Parquet date, time and naive timestamp columns of every unit, and
  `INT96`, readable with exact (microsecond) values; Hive partition values
  typed as dates and timestamps.
- No cost for queries that do not use the new types.

**Non-Goals:** see the proposal. The most important ones: time zones and
the clock functions (step 5.3), `infinity`, nanosecond timestamps, the rest
of the date/time function library (step 9), writing the types (steps 7 and
14).

## Decisions

### D1. Storage: Arrow layouts, microseconds, one interval struct

| Type | `Physical` | Value | Arrow |
|---|---|---|---|
| `DATE` | `i32` | days since 1970-01-01 | `date32` |
| `TIME` | `i64` | microseconds since midnight, 0 to 86,400,000,000 | `time64[us]` |
| `TIMESTAMP` | `i64` | microseconds since 1970-01-01 00:00:00 | `timestamp[us]`, no zone |
| `INTERVAL` | `interval` (new) | `extern struct { months: i32, days: i32, micros: i64 }`, 16 bytes | `month_day_nano` holds nanoseconds |

`DATE`, `TIME` and `TIMESTAMP` reuse the `i32`/`i64` layouts, so copying,
filtering, comparing, sorting, hashing, `min`/`max`, joins and `DISTINCT`
need no new code: chronological order is integer order. Only `INTERVAL`
adds a layout (`Physical.interval`, `vector.Data.interval: []Interval`).

`Value` keeps `DATE`, `TIME` and `TIMESTAMP` in `int: i64` (days or
microseconds; the `SqlType` travelling beside every value says which), and
gets one new variant, `interval: Interval`. Every place that writes a
`Value` as text or JSON already receives the type.

Interval in microseconds, not Arrow's nanoseconds: PostgreSQL's
microseconds give the time part a range of ±292,000 years, nanoseconds only
±292 years (`INTERVAL '3000000 hours'` would not fit). The Flight SQL layer
(step 14) multiplies by 1000 when it sends an interval, failing for parts
beyond ±292 years; recorded here so step 14's design picks it up.

Rejected:
- a separate `Physical` per temporal type (no operator would treat them
  differently);
- `Value` variants `date`/`time`/`timestamp` (every switch over `Value`
  would grow three arms for nothing);
- `INTERVAL` as an `i128` of normalized microseconds (loses the month/day
  distinction the owner decided on).

### D2. Families and common types

`SqlType.Family` gets `datetime` (`DATE`, `TIMESTAMP`), `time` and
`interval`. `commonType` returns `TIMESTAMP` for `DATE` with `TIMESTAMP`
(the cast `DATE → TIMESTAMP` multiplies by 86,400,000,000, exact) and the
type itself for equal types; any other pair of different families is `null`,
which the binder already reports as the "both type names and `CAST`" error.
Binder checks of the form `family() != .numeric` keep refusing the new
types where only numbers belong (`//`, `sum`, `ROWS` offsets).

### D3. Calendar math: `src/types/datetime.zig`

One new file holds everything about dates and times that is independent of
vectors:
- `daysFromCivil(y, m, d) i32` and `civilFromDays(i32) {y, m, d}` (Howard
  Hinnant's branch-light algorithms, proleptic Gregorian, valid far beyond
  our range), `isLeap`, `daysInMonth`;
- range constants: `min_date` = `0001-01-01` (−719,162 days), `max_date` =
  `9999-12-31` (2,932,896), `min_timestamp`/`max_timestamp` in
  microseconds, `day_us` = 86,400,000,000;
- `addMonths(days, months)` with end-of-month clamping, `addInterval(ts,
  Interval)` (months, then days, then microseconds, each step checked),
  `subtractTimestamps(a, b) Interval`;
- ISO week (`isoWeek(days) {year, week}`), day of week, day of year;
- `truncate(ts, Unit)` for `date_trunc`, `field(ts, Field)` for `EXTRACT`.

All arithmetic on values that come from users is checked
(`std.math.add`, `@mulWithOverflow`); a result outside the range returns
`error.OutOfRange`, which `eval` turns into the `execution` error "... out
of range" with the expression text.

### D4. Text: parsing and writing, `src/types/datetime.zig` and `interval.zig`

Parsing is a hand-written scanner over the bytes (no allocation), shared by
casts, typed literals, literal adaptation and Hive inference:
- `parseDate`, `parseTime`, `parseTimestamp(text, mode)`: the ISO forms of
  the spec. The fraction keeps the first 7 digits; the 7th decides rounding
  (half up), the rest only needs to be digits. A trailing `Z`, `+hh[:mm]`
  or `-hh[:mm]` (also `+hhmm`) returns `error.TimeZone`, reported with the
  `time zone` message and the hint `TIMESTAMP WITH TIME ZONE (step 5.3)`.
  `mode = .partition` accepts only the strict Hive form (D10).
- `writeDate`, `writeTime`, `writeTimestamp`: fixed-width digits, the
  fraction with trailing zeros removed.

`src/types/interval.zig` holds `Interval`, `normalized(i) i128` (months ×
30 days + days × 24 h + micros), `compare`, checked `add`, `negate`,
`mulFloat`, `divFloat`, `mulInt`, the unit-text parser and the writer
(DuckDB's style, decided).

Fractions in interval text and in `* / avg` carry down as PostgreSQL's
`interval_mul`/`interval_div` do: months × f, the fraction × 30 into days,
days × f plus that, the fraction × 24 h into microseconds, rounded half away
from zero. Multiplying by an integer stays exact (integer path, checked);
by a `DECIMAL` or `DOUBLE`, the factor is a `f64`, as in PostgreSQL. A
non-finite result is an overflow.

Rounding direction: the spec says halves round "up to the later instant".
For text that is what rounding the written fraction half away from zero
does (fractions are never negative); for Parquet nanoseconds before 1970
(negative counts) it is `floor((ns + 500) / 1000)`, which keeps
`1969-12-31 23:59:59.9999995` and `1970-01-01 00:00:00.0000005` symmetric
around their neighbours instead of rounding toward 1970. Interval parts,
which are durations, round half away from zero.

### D5. Parsing the SQL forms

`sql/parser.zig`, in `prefix`:
- an identifier `DATE`, `TIME` or `TIMESTAMP` followed directly by a string
  token becomes `ast.Expr.typed_literal { type_name, text }`. Otherwise the
  word stays a name, so columns named `date` keep working (spec scenario).
- `INTERVAL` followed by a string: `ast.Expr.interval { operand = the
  string, unit = optional unit keyword }`; followed by a number token, `-`
  number, or `(`: the operand is that number or parenthesized expression
  and a unit keyword is required (else `syntax`, naming the word found).
  Otherwise a name.
- `EXTRACT ( word FROM expr )` becomes a call of `date_part` with the word
  as a string constant (its span is the word, for messages).
- `typeName` joins `WITH TIME ZONE` / `WITHOUT TIME ZONE` after `TIME` and
  `TIMESTAMP` into one name, as it joins `DOUBLE PRECISION`.

No word becomes reserved. Column names come from the text as written
(`DATE '2024-01-01'`, `EXTRACT(YEAR FROM d)`), by the existing rule.

### D6. Binder: types, literals, operators

- **Registry** (`types/registry.zig`): `DATE`, `TIME`, `TIME WITHOUT TIME
  ZONE`, `TIMESTAMP`, `TIMESTAMP WITHOUT TIME ZONE`, `DATETIME`, `INTERVAL`
  with `Params.none`; a parameter on `TIME`/`TIMESTAMP` is the `type` error
  of the spec (a new `Params.no_precision` so the message can say why). A
  short table of names of later steps (`TIMESTAMP WITH TIME ZONE`,
  `TIMESTAMPTZ`, `TIME WITH TIME ZONE`, `TIMETZ`) gives the `binding` error
  naming `TIME ZONE` and step 5.3, instead of "unknown type".
- **Typed literals** bind as a cast of the string constant, folded at bind
  time; a failure is a `type` error containing the text (existing path for
  adapted literals).
- **Interval literals**: unit text is parsed at bind time into a constant.
  `INTERVAL '<n>' unit` parses `n` as a decimal number at bind time. `INTERVAL
  expr unit` binds `expr` as a numeric expression and becomes `expr ×
  INTERVAL '1 unit'` through the interval multiplication (D7); a constant
  folds.
- **Literal adaptation**: an untyped string next to a temporal operand of
  `+`/`-` is read as `INTERVAL`; everywhere else as the other operand's
  type (existing mechanism, which already calls `value.convert`).
- **Operators**: `Binder.arithmetic` gets a table for temporal operand
  pairs (the spec's table), normalizing operand order (`integer + DATE` →
  `DATE + integer`, `INTERVAL + TIMESTAMP` → `TIMESTAMP + INTERVAL`), widening `DATE` to `TIMESTAMP` where the table says so, and
  casting integer operands to `BIGINT`. The result is a new node
  `bound.Expr.temporal { op: TemporalOp, left, right }` with `TemporalOp` =
  `date_add_days`, `date_sub_days`, `date_diff`, `ts_add`, `ts_sub`,
  `ts_diff`, `date_add_time`, `time_add`, `time_sub`, `time_diff`,
  `interval_add`, `interval_sub`, `interval_mul`, `interval_div`;
  `neg` accepts an `INTERVAL` operand. Keeping these out of `arith` leaves
  the numeric kernels and their "operands have the same type" invariant
  untouched.
- **Functions**: `bound.Function` gets `date_part`, `date_trunc`,
  `make_date`, `make_time`, `make_timestamp`. The field or unit is resolved
  at bind time into `datetime.Field`/`datetime.Unit` and stored in the call
  (`call.option: u8`, unused by other functions), so evaluation does not
  look at strings; result types as the spec's table. `make_*` cast their
  integer arguments to `BIGINT` and `second` to `DOUBLE`.
- **Aggregates**: `min`/`max` accept every family but `null` (unchanged
  code: they compare by layout, and `interval` gets a comparison in D8);
  `sum`/`avg` accept `INTERVAL` with result `INTERVAL` and refuse the other
  temporal types.

### D7. Evaluation kernels (`exec/eval.zig`)

`temporal` nodes evaluate both operands, then one typed loop per op over
the selected rows, writing NULL where an operand is NULL:
- `date ± days`: `i32 + i64` checked into `[min_date, max_date]`;
- `date_diff`: `i64(a) - i64(b)`;
- `ts_add`/`ts_sub` with a constant interval that has no months (the common
  `ts + INTERVAL '1 day'`): one precomputed microsecond offset, a checked
  add and range check per row; otherwise `datetime.addInterval` per row
  (two calendar conversions);
- `ts_diff`, `time_*`, `date_add_time`, `interval_*`: per row, through
  `datetime.zig`/`interval.zig`.

All of these are O(1) per row; the calendar conversions are a few dozen
integer operations. `EXTRACT`/`date_part`, `date_trunc` and `make_*` are
per-row loops over `datetime.field`/`truncate`/`daysFromCivil`; `EXTRACT`
of a constant field over a `DATE` column computes `civilFromDays` once per
row.

### D8. Intervals in sort, hash, compare and aggregates

Equal intervals must compare, hash and group as equal although their parts
differ (`1 month` and `30 days`). Every place that switches on the layout
uses `interval.normalized(i)` (an `i128`):
- `compare` kernel and `in_list`: compare normalized values;
- `exec/sort.zig`: sort key is the normalized value (the `i128` comparison
  already exists for decimals);
- `exec/hash.zig` (`GroupTable`, used by `DISTINCT`, aggregation, joins,
  `IN` sets): hash and equality on the normalized value; the first row of a
  group stores its parts, so a group returns the first interval it saw
  (the spec leaves this unspecified);
- `min`/`max` states keep an `Interval` and compare normalized;
- `sum(INTERVAL)`: a state of three checked sums (`i64` months, `i64` days,
  `i128` micros) checked against the part ranges at `finalize`, so a sum
  whose intermediate total is out of range but whose final one is not
  still succeeds; `avg` divides the sum by the count with `divFloat` at
  `finalize`. Window aggregates over sliding frames need `combine`: adding
  the three sums.

### D9. `RANGE` frames over temporal keys

The binder accepts a `RANGE` offset over a `DATE`, `TIMESTAMP`, `TIME` or
`INTERVAL` key when it is an `INTERVAL` (a quoted literal adapts), and sets
`Frame.range_type` to a new marker per key family. `computeBounds` keeps
its forward-pointer scan, which needs only a monotone bound per row:
- `DATE`/`TIMESTAMP` keys: the bound is `datetime.addInterval(key as
  microseconds, ±offset)` (monotone in the key: adding months clamps, never
  reorders); `error.OutOfRange` makes it unbounded in that direction, as the
  numeric code does for sums beyond `i128`;
- `TIME` keys: `key ± offset.micros + offset.days × day_us + months × 30 ×
  day_us` as a plain `i128`, without wrapping (spec: no wrap);
- `INTERVAL` keys: `normalized(key) ± normalized(offset)` as `i128`.
Keys are compared in the same representation. Negative offsets are found
when the offsets are evaluated (`normalized(offset) < 0`).

### D10. Parquet

`parquet/metadata.zig`, `mapType`:
- `INT32` + `DATE` → `DATE` (`Column.Supported.date`);
- `TIME(unit, isAdjustedToUTC=false)` → `TIME` (`time_ms` on `INT32`,
  `time_us`/`time_ns` on `INT64`); legacy `TIME_MILLIS`/`TIME_MICROS`
  without a logical type the same;
- `TIMESTAMP(unit, false)` → `TIMESTAMP` (`ts_ms`, `ts_us`, `ts_ns`);
  legacy `TIMESTAMP_MILLIS`/`TIMESTAMP_MICROS` without a logical type the
  same (decided here: the Parquet format calls them UTC-adjusted, but as
  naive timestamps they are readable in 5.2 and step 5.3 can retype them;
  this is the one choice in this change that may change a column's type
  later, and is listed for the owner's review);
- `INT96` → `TIMESTAMP` (`int96`);
- `isAdjustedToUTC=true` → `unsupported` with a reason that names `TIMESTAMP
  WITH TIME ZONE` / `TIME WITH TIME ZONE`, used by the existing binding
  error.

`parquet/file.zig` gets output kinds: `int32_date` (copy, range check),
`int32_time_ms` (× 1000), `int64_time_us` (check 0 ≤ v ≤ day_us),
`int64_time_ns` and `int64_ts_ns` (round, D4), `int64_ts_ms` (checked ×
1000), `int64_ts_us` (range check), `int96_ts`. `INT96` is a 12-byte fixed
physical type the reader did not decode yet: `PLAIN` and dictionary
(`PLAIN_DICTIONARY`/`RLE_DICTIONARY`, which Impala uses) decoders for
12-byte values, little-endian nanoseconds of the day (`i64`) then the
Julian day (`i32`): `(julian − 2,440,588) × day_us + round(nanos)`.
A value out of range fails the batch with `execution` (the scan's existing
diagnostic path names the column). These checks are one comparison per
value, in the same loop as the copy.

Statistics (`exec/prune.zig`): `min_value`/`max_value` of the new kinds
convert like values; a bound out of range is dropped (no pruning on that
side); `INT96` statistics are never read. A `DATE` column compared with a
`TIMESTAMP` constant is the cast `DATE → TIMESTAMP`, added to the list of
order-preserving widenings.

Schema combining: `DATE` + `TIMESTAMP` → `TIMESTAMP` (lossless), so the
scan converts that file's dates (`int32_date_ts` kind, × day_us).

Hive (`plan/partition.zig`): after the `BIGINT` check, `DATE` if every
value parses with `parseDate(.partition)`, `TIMESTAMP` if every value
parses with `parseTimestamp(.partition)` and one has a time; values become
constants of the type. Strict form only (four-two-two digits, two-digit
time parts), so `2024-1-5` or `20240115` stay text, as leading zeros keep
an integer text (step 2.4).

### D11. CLI and SLT

`cli/output.zig`: JSON writes values of the `datetime`, `time` and
`interval` families as JSON strings (`writeJsonString` of the value text).
Table alignment already keys on `family() == .numeric`.

The SLT runner (`src/slt.zig`, `copyResult`) maps the new types to the
column class `other` (letter `?`), as `BOOLEAN`; ported DuckDB tests that
use `T` for dates are rewritten to `?`.

`onlyif types` (AGENTS.md: "the records left use `DATE`, `TIMESTAMP`,
`make_array` and `generate_series`"): `type_names.slt` record 1 and
`copy_to_file.slt`'s `DATE` record lose the label (the latter keeps
`copy`); the label stays for `make_array` and `generate_series`, and its
description in AGENTS.md and `known_labels` changes to "lists and series
(steps 5.4, 9)".

### D12. Choices made here, for the owner's review

The fourteen decisions settled the dialect's shape; these smaller choices
were made while writing the specs, each following PostgreSQL where it and
DuckDB differ, unless noted:

| Choice | PostgreSQL | DuckDB 2.0.1 | scratchdb |
|---|---|---|---|
| `EXTRACT` result types | `numeric` | `BIGINT` (`second` truncated), `epoch` `DOUBLE` | `BIGINT`; `second` `DECIMAL(8,6)`, `millisecond` `DECIMAL(8,3)`, `epoch` `DECIMAL(24,6)` |
| `date_part` result type | `double precision` | as `EXTRACT` | as `EXTRACT` |
| `date_trunc('century'/'millennium')` | `2001-01-01` | `2000-01-01` (tested) | `2001-01-01` (matches `EXTRACT(century)`) |
| `INTERVAL '1.5' HOUR`, `INTERVAL 1.5 DAY` | 1:30, (no such form) | 1 hour, 1 day (tested: truncates) | 1:30, 1 day 12:00 |
| `sum`/`avg` of `INTERVAL` | yes | no (tested) | yes |
| `avg(TIMESTAMP)` | no | yes (tested) | no |
| `TIME - TIME` | `INTERVAL` | no operator (tested) | `INTERVAL` |
| `TIMESTAMP(p)` | accepted, rounds | accepted, rounds (tested) | refused (non-goal) |
| `DATETIME` alias | no | yes | yes |
| Legacy `TIMESTAMP_MILLIS/MICROS` | — | not tested | `TIMESTAMP` |
| Hive values mixing dates and timestamps | — | `VARCHAR` (tested) | `TIMESTAMP` |
| Interval unit `ago` | yes | yes (tested) | no |

## Implementation notes

- **Order of work** (`tasks.md`): types and text first (unit-tested in
  isolation), then binder and eval, then the operators that switch on
  layouts (sort, hash, aggregates, window), then Parquet, then Hive and CLI.
  Each group ends green.
- **Constant folding**: typed and interval literals are constants at bind
  time, so `WHERE d >= DATE '2024-01-01'` prunes row groups like an
  integer comparison.
- **Fuzzing**: `parseDate`/`parseTime`/`parseTimestamp` and the interval
  parser get fuzz tests with seed inputs (AGENTS.md: no long local runs);
  the `INT96` decoder joins the existing mutated-file fuzz test through the
  `alltypes_*` seeds.
- **Exhaustive unit test**: `civilFromDays(daysFromCivil(d)) == d` for
  every day from `0001-01-01` to `9999-12-31` (3.65 million, well under a
  second) and the day of week against a running counter.
- **Ported tests**: PostgreSQL's `date.sql`, `time.sql`, `timestamp.sql`,
  `interval.sql` and DuckDB's `test/sql/types/{date,time,timestamp,
  interval}` cases that fall inside this change's surface, with expected
  values adapted to the decided differences (value text of intervals,
  year range, no `infinity`) and a comment naming the source file.

## Found while implementing

- **Spec correction**: "Intervals compare by length" claimed `INTERVAL
  '1 year' > INTERVAL '364 days'`. With a month of 30 days a year is 360
  days (PostgreSQL's `interval_cmp` and DuckDB 2.0.1, tested), so the
  scenario now compares with `359 days` and adds `= INTERVAL '360 days'`.
- **Spec correction**: "Invalid intervals" had `INTERVAL '1' FORTNIGHT`
  fail with `syntax`. A word after a quoted literal can only be refused
  by giving up implicit aliases (`SELECT INTERVAL '1 day' d`), which
  DuckDB 2.0.1 keeps (tested: `FORTNIGHT` becomes the alias). The syntax
  error now applies after `INTERVAL <number>` and `INTERVAL (<expr>)`,
  where a unit is required, and the scenario uses `INTERVAL 1 FORTNIGHT`.
- Typed literals are parsed as `ast.Expr.cast` of the string to the
  keyword's type (no separate `typed_literal` node): the binder's cast of
  an untyped literal already folds it and reports the text in errors.
- `TimeZone` is a third error of `value.convert` (next to `InvalidText`
  and `OutOfRange`); the binder and the cast kernel report it as `type`
  with the hint naming step 5.3.

## Risks / Trade-offs

- **`INTERVAL` normalization in hash and sort** costs an `i128` multiply
  per value; acceptable, intervals are rare as keys.
- **Breaking: date partition columns change type** from `VARCHAR` to
  `DATE`. A query comparing them with strings keeps working (literals
  adapt); one that applies string functions to them needs a cast. The
  commit is `feat!:` with a `BREAKING CHANGE:` footer.
- **Legacy timestamp columns may be retyped in step 5.3** (D10); noted in
  the step 5.3 row of `ROADMAP.md` when this change is archived.
- **Arrow nanosecond intervals** (D1): sending intervals over Flight SQL
  needs a conversion that can fail; step 14 handles it.
- **Calendar bugs** are the main correctness risk; the exhaustive
  round-trip test and the ported suites are the net.

## Migration Plan

No data migration. The `BREAKING CHANGE` (Hive date partitions) is noted
in the commit and in `README.md`.

## Open Questions

None blocking. D12 lists the choices the owner may want to revisit before
implementation starts.
