## 1. Fixtures

- [x] 1.1 `scripts/fixtures.py`: `temporal.parquet`, `temporal_range.parquet` (raw `int` arrays for the out-of-range values), `widen_time/1..2.parquet`, `date_int/1..2.parquet`, the columns `dt DATE`, `ts TIMESTAMP(MILLIS)`, `tm TIME(MICROS)` in `pruning.parquet` (second row group still overwritten), and the Hive directories `hive/types/ts/` (`t=2024-01-15 10%3A30%3A00`, `t=2024-01-16`) and `hive/types/baddate/`; `zig build fixtures`; check the annotations with DuckDB (`parquet_schema`) and that `events.parquet`'s `ts` is not adjusted to UTC; describe them in `testdata/README.md`

## 2. SQL logic tests (first, failing)

- [x] 2.1 `tests/slt/sql-types/type_names.slt`: "Date and time types" scenario; the `DATE`/`TIMESTAMP` record loses `onlyif types` (the list record keeps it)
- [x] 2.2 `tests/slt/sql-types/date_time_types.slt`: every scenario of "Date and time types"
- [x] 2.3 `tests/slt/sql-types/date_time_text.slt`: every scenario of "Date and time text"
- [x] 2.4 `tests/slt/sql-types/interval_type.slt` and `interval_literals.slt`: every scenario of "Interval type" and "Interval literals"
- [x] 2.5 `tests/slt/sql-types/date_time_arithmetic.slt`: every scenario of "Date and time arithmetic"
- [x] 2.6 `tests/slt/query-execution/`: the new scenarios in `literals_and_types.slt` ("Date and time literal types"), `arithmetic.slt` ("Arithmetic on a date with a number"), `literals_adapt.slt` ("Literals adapt to dates and times", "Dates and text do not mix"), `casts.slt` ("Casts of dates and times"), `value_text.slt` ("Dates, times and intervals as text"), `aggregate_functions.slt` ("Aggregates over dates and intervals"), `window_frames.slt` ("RANGE over dates, times and intervals", "RANGE offsets over dates must be intervals"), and a new `date_time_functions.slt` with every scenario of "Date and time functions"
- [x] 2.7 `tests/slt/parquet-reader/`: type mapping file ("Unsupported column not used/used/through star" moved to `temporal.parquet`, "Timestamp columns", "Date and time columns of every unit", "Values outside the range"); other writers file ("INT96 timestamps from Impala"); schema combining file ("Dates and timestamps combine"); pruning file ("Date and time columns skip a row group"); partition types file ("Dates become DATE", "Dates with times become TIMESTAMP", "Dates that do not exist stay text", replacing "Dates stay text until step 5.2"); `grep -rn events.parquet tests/` for other records that expected `ts` to fail
- [x] 2.8 `data-export/copy_to_file.slt`: the `DATE` record drops `onlyif types` and keeps `onlyif copy`
- [x] 2.9 CLI: the "Dates in table and JSON output" scenario in the CLI checks run by `zig build unit` (next to the existing JSON output check)
- [x] 2.10 Run every new scenario in DuckDB 2.0.1 where it has the feature and note in the `.slt` comment where scratchdb deliberately differs (design D12)

## 3. Types (`src/types/`)

- [x] 3.1 `SqlType`: `date`, `time`, `timestamp`, `interval`; `Family`: `datetime`, `time`, `interval`; `Physical.interval`; `format`, `physical`, `eql`; `commonType` (design D2); unit tests (names, layouts, common types of every new pair)
- [x] 3.2 `datetime.zig` (design D3): civil ↔ days, leap years, month lengths, `addMonths` with clamping, `addInterval`, `subtractTimestamps`, ISO week, day of week/year, `field`, `truncate`, range constants; unit tests including the exhaustive round trip over 0001-01-01..9999-12-31 and the day-of-week counter
- [x] 3.3 `datetime.zig` text (design D4): `parseDate`/`parseTime`/`parseTimestamp` (normal and `.partition` modes, rounding, time zone detection) and the writers; unit tests for every accepted and refused form of "Date and time text"; fuzz tests with seed inputs
- [x] 3.4 `interval.zig` (design D4): `Interval`, `normalized`, `compare`, checked `add`/`negate`/`mulInt`, `mulFloat`/`divFloat` with PostgreSQL's carrying, unit-text parser, writer; unit tests (every unit and abbreviation, fractions, overflow, value text cases of the spec); fuzz test with seed inputs
- [x] 3.5 `Value.interval`; `value.convert` and `castable` for the new casts and refusals; `writeText`; unit tests
- [x] 3.6 `registry.zig`: the new names and aliases, `TIME(p)`/`TIMESTAMP(p)` refusal, the `TIME ZONE` names of step 5.3; unit tests

## 4. Parsing and binding (`src/sql/`, `src/plan/`)

- [x] 4.1 Parser (design D5): typed literals, the three `INTERVAL` forms, `EXTRACT(field FROM x)`, `WITH`/`WITHOUT TIME ZONE` in type names; the keywords stay names; parser unit tests and new seeds for the parser fuzz test
- [x] 4.2 Binder literals: typed literals and interval literals as constants, `INTERVAL expr unit`, literal adaptation (including `INTERVAL` next to `+`/`-`); unit tests over bound plans
- [x] 4.3 Binder operators (design D6): `bound.Expr.temporal` and `TemporalOp`, operand normalization and widening, `neg` of intervals, the error messages of "Date and time arithmetic"
- [x] 4.4 Binder functions and aggregates: `date_part`, `date_trunc`, `make_*` with fields/units resolved at bind time; `min`/`max` over the new types, `sum`/`avg` of `INTERVAL`, refusals for the other temporal types
- [x] 4.5 Binder windows (design D9): `RANGE` offsets over temporal keys, the `INTERVAL` requirement and its error

## 5. Execution (`src/exec/`)

- [x] 5.1 Vectors: `interval` data, `get`/`set`, the copy paths in `eval.zig`, `join.zig`, `window.zig`, `sort.zig` and the result sink; unit tests
- [x] 5.2 Compare, sort and hash of intervals by their normalized value (design D8): `compare` kernel, `in_list`, sort keys, `GroupTable` hash and equality; unit tests with `1 month` / `30 days`
- [x] 5.3 `temporal` kernels (design D7), with the constant-interval fast path for `ts ± interval`; range and overflow errors with the expression text
- [x] 5.4 Function kernels: `date_part`, `date_trunc`, `make_date`, `make_time`, `make_timestamp`
- [x] 5.5 Aggregates (design D8): `min`/`max` of intervals, `sum`/`avg` of intervals with `combine`; unit tests
- [x] 5.6 Window (design D9): `computeBounds` over `DATE`/`TIMESTAMP`, `TIME` and `INTERVAL` keys, unbounded on range overflow; negative interval offsets
- [x] 5.7 `zig build slt -- sql-types` and `zig build slt -- query-execution` pass 2.1–2.6

## 6. Parquet (`src/parquet/`, `src/exec/scan.zig`, `src/exec/prune.zig`, `src/plan/partition.zig`)

- [x] 6.1 `mapType` (design D10): `DATE`, `TIME`, `TIMESTAMP` (logical and legacy), `INT96`, the UTC-adjusted refusal naming `WITH TIME ZONE`; `expectMapped` unit cases for each, including legacy converted types built in the test
- [x] 6.2 `file.zig`: `INT96` `PLAIN` and dictionary decoding; the new kinds with range checks and nanosecond rounding (`execution` errors naming the column); `int32_date_ts` for combined schemas; unit tests per kind, including out-of-range and negative nanosecond values
- [x] 6.3 Schema combination: `DATE` + `TIMESTAMP`
- [x] 6.4 Statistics and `prune.zig`: the new kinds, dropped out-of-range bounds, no `INT96` statistics, `DATE → TIMESTAMP` as an order-preserving widening; unit tests
- [x] 6.5 Hive inference (design D10): `DATE` and `TIMESTAMP` in strict form; unit tests in `partition.zig`
- [x] 6.6 `zig build slt -- parquet-reader` passes 2.7; "Damaged files never end the process" still passes with the newly readable `INT96` and timestamp columns of `bad_data/`

## 7. CLI and SLT runner

- [x] 7.1 `cli/output.zig`: JSON strings for the new families; 2.9 passes
- [x] 7.2 `src/slt.zig`: the new types map to the column class `other`; `known_labels`: the `types` label now stands for lists and series (steps 5.4, 9)

## 8. Ported tests

- [x] 8.1 `tests/slt/sql-types/ported_date_time.slt`: cases from PostgreSQL's `date.sql`, `time.sql`, `timestamp.sql` and DuckDB's `test/sql/types/{date,time,timestamp}` within this change's surface, adapted to the decided differences, each with a comment naming its source
- [x] 8.2 `tests/slt/sql-types/ported_interval.slt`: the same from PostgreSQL's `interval.sql` and DuckDB's `test/sql/types/interval`

## 9. Docs

- [x] 9.1 `README.md`: the new types, literals and functions, the breaking change of date partitions
- [x] 9.2 `AGENTS.md`: engine notes (typed literals, `temporal` nodes, interval normalization, `INT96`), the `types` label description; `ARCHITECTURE.md`: the `interval` vector layout and `datetime.zig`/`interval.zig` in the types module
- [x] 9.3 `ROADMAP.md`: step 5.2 in progress with the change link (at proposal), then done; remove the captured 5.2 rows of the "Decided" table; note on step 5.3 that legacy `TIMESTAMP_*` columns and UTC-adjusted times may be retyped, and that Flight SQL (step 14) converts interval microseconds to nanoseconds
- [x] 9.4 `testdata/README.md`: the new fixtures

## 10. Verification

- [x] 10.1 `zig build check` passes
- [x] 10.2 `openspec validate dates-and-times --strict` passes
