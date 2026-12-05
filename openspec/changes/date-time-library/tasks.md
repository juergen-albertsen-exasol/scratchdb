## 1. Tests from the spec scenarios

- [ ] 1.1 `tests/slt/query-execution/date_differences_and_ages.slt` (query-execution "Date differences and ages"). Scenarios: "Boundaries between two values", "Invalid date_diff calls", "Ages", "Age from today and date_add". Also `TIMESTAMP WITH TIME ZONE` arguments in a zone, `decade`/`century`/`microsecond` units, and `age` over a Parquet column.
- [ ] 1.2 `tests/slt/query-execution/day_and_month_names.slt` (query-execution "Days and month names"). Scenarios: "Month ends and names", "Names of a time zone's local date", "Not a date".
- [ ] 1.3 `tests/slt/query-execution/epoch_and_intervals.slt` (query-execution "Epoch conversions and interval construction"). Scenarios: "Epochs both ways", "Out of range", "Building intervals". Also negative and `DOUBLE` seconds.
- [ ] 1.4 Run `zig build slt` and confirm that the new records fail for the expected reasons before implementing.

## 2. Binder

- [ ] 2.1 `bound.Function` members, `functions.scalar_names`, the `known` table (design D3).
- [ ] 2.2 Signatures: `date_diff` (unit into `option`, D1), `age` (one or two arguments, D2), `date_add`, `epoch`, `last_day`, `dayname`, `monthname`, `to_timestamp`, `make_interval` (D3).

## 3. Execution

- [ ] 3.1 `types/datetime.zig`: `age` and `unitPosition` with unit tests (borrowing across month ends, negative ages, every unit).
- [ ] 3.2 `exec/eval.zig`: the new functions in `dateTimeCall`.

## 4. Docs and gate

- [ ] 4.1 AGENTS.md engine notes, README.
- [ ] 4.2 `zig build check`.
