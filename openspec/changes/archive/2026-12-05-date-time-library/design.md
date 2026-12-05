## Context

This is step 6.7.4 of `ROADMAP.md`. Date and time functions bind in
`Binder.call` (`date_part`/`date_trunc` resolve their field into
`call.option` through `dateFieldCall`) and run in `eval.dateTimeCall`, row
by row, with the statement's zone in a `timezone.Cursor`. Calendar math
lives in `types/datetime.zig` (`civilFromDays`, `daysInMonth`,
`fieldOfTimestamp`, `dayOfWeek`).

Comparisons with PostgreSQL 18.7 and DuckDB 2.0.1 were run locally; the
decisions follow the recommendations of the 2026-12-05 session.

## Goals / Non-Goals

**Goals:** the common date functions that are not formatting: unit
differences, ages, month ends, day and month names, epoch conversions and
building intervals.

**Non-Goals:** formatting and parsing by pattern (`to_char`, `strftime`,
`strptime`; open question in `ROADMAP.md`), named arguments
(`make_interval(days => 10)`), DuckDB's `date_sub`, `TIME` arguments of
`date_diff`, `justify_*`, `isfinite`.

## Decisions

### D1. date_diff counts boundaries

`date_diff(unit, a, b)` is `position(b) - position(a)`, where the
position of a timestamp on the unit's scale is the calendar's count of
the unit (`year`, `decade`, `century`, `millennium`: `fieldOfTimestamp`;
`quarter`: `year × 4 + quarter`; `month`: `year × 12 + month`) or the
number of whole units since the epoch, rounded down (`day` to
`microsecond`). Centuries and millennia count as `date_part` and
`date_trunc` do (PostgreSQL's: the 21st century starts in 2001), so the
boundaries are where `date_trunc` changes; DuckDB counts `year / 100`
(2000 to 2001 is 0 centuries there, 1 here; tested). `week` is the day difference divided by 7, toward zero,
which is what DuckDB does (tested: Saturday to the next Monday is 0
weeks). The unit resolves like `date_trunc`'s into `call.option`;
`TIMESTAMP WITH TIME ZONE` values are first made local in the statement's
zone, as `date_part` does. Counting boundaries is DuckDB's, Snowflake's
and SQL Server's definition; the alternative (whole elapsed units, as
`age` gives them) is what `age` and `date_part` on it are for.

### D2. age is PostgreSQL's

`types.datetime.age(end, start)` subtracts field by field and lets
negative fields borrow, a day borrowing the length of a month: the month
of `end` when `end` is earlier, else of `start` (PostgreSQL's
`timestamp_age`; it computes with `end < start` by negating the
differences first and the result after). The result is an `INTERVAL` of
`years × 12 + months` months, days, and microseconds. `age(x)` binds to
`age` with the current date's midnight as a constant (the statement's
start, as `current_date`).

### D3. Small functions bind onto existing ones

- `date_add(x, i)` binds as `x + i` (`Binder.arith`), so it is `+` in
  every respect.
- `epoch(x)` binds as `date_part('epoch', x)`; DuckDB returns `DOUBLE`,
  but one type for the same value is simpler.
- `last_day`, `dayname`, `monthname` cast their argument to `DATE`
  (a `TIMESTAMP WITH TIME ZONE` through the statement's zone, as `CAST`
  does) and work on days.
- `to_timestamp(s)` casts `s` to `DECIMAL(38,6)`, whose scaled value is
  the microseconds (a `DOUBLE` rounds when cast), then checks the range.
- `make_interval` casts the first six arguments to `BIGINT` and `secs`
  to `DECIMAL(38,6)`, and adds the parts with checked arithmetic.
