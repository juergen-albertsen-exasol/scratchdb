## ADDED Requirements

### Requirement: Timestamps with time zone in output
Every output format SHALL write a `TIMESTAMP WITH TIME ZONE` value as its
value text in the time zone the session had when the statement ran (see
the `sql-types` spec, "Timestamps with time zone"): `json` as a JSON
string, as DuckDB 2.0.1 writes it (tested), `csv` as a field, `table`
left-aligned. The binary's sessions start in the operating system's zone
(see the `sql-admin` spec, "Session time zone").

#### Scenario: JSON and CSV output
- **WHEN** `scratchdb --format json -c "SET TimeZone = 'Asia/Tokyo'; SELECT TIMESTAMPTZ '2024-07-01 12:00:00+00' AS t, CAST(NULL AS TIMESTAMPTZ) AS n"` and `scratchdb --format csv -c "SET TimeZone = 'Asia/Kolkata'; SELECT TIMESTAMPTZ '2024-07-01 12:00:00+00' AS t"` are run
- **THEN** the first prints `[{"t":"2024-07-01 21:00:00+09","n":null}]` and the second the lines `t` and `2024-07-01 17:30:00+05:30`

#### Scenario: Table output
- **WHEN** `scratchdb -c "SET TimeZone = 'UTC'; SELECT TIMESTAMPTZ '2024-07-01 12:00:00+00' AS t"` is run
- **THEN** it prints a table whose only cell is `2024-07-01 12:00:00+00`, left-aligned under the header `t`

#### Scenario: The operating system's zone
- **WHEN** `scratchdb --format csv -c "SELECT TIMESTAMPTZ '2024-07-01 12:00:00+00' AS t"` is run with the environment variable `TZ` set to `America/New_York`
- **THEN** it prints the lines `t` and `2024-07-01 08:00:00-04`
