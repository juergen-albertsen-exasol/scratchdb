## MODIFIED Requirements

### Requirement: Output formats
The binary SHALL support `--format table|csv|json`, with `table` as default.
Values are written as their value text (see the `query-execution` spec,
"Value text").
- `table`: a bordered text table; a border line of `+`, `-`; a header row of
  column names; a border line; one row per result row; a closing border line.
  Cells are padded with one space on each side; columns of numeric types
  (see the `sql-types` spec, "Numeric types") are right-aligned, including
  their header, all others (dates, times and intervals among them)
  left-aligned; widths count Unicode code points.
  NULL is shown as `NULL`. A result without rows shows the header between
  its border lines.
- `csv`: a header line of column names, then one line per row, lines ending
  in `\n`; NULL as an empty field; an empty string as `""`; fields containing
  `,`, `"`, a line break, or leading or trailing whitespace are quoted per RFC
  4180 (`"` doubled).
- `json`: a JSON array with one object per row, keyed by column name in
  column order; NULL as `null`; integers, decimals (with their exact digits)
  and doubles as JSON numbers; booleans as `true`/`false`; strings with JSON
  escapes; `DATE`, `TIME`, `TIMESTAMP` and `INTERVAL` values as JSON
  strings of their value text, as DuckDB writes them (tested); an empty result as `[]`; the whole array on one line.

#### Scenario: Table output
- **WHEN** `scratchdb -c "SELECT 10 AS a, 'x' AS name, NULL AS b"` is run
- **THEN** stdout is:
  ```
  +----+------+------+
  |  a | name | b    |
  +----+------+------+
  | 10 | x    | NULL |
  +----+------+------+
  ```

#### Scenario: Table output without rows
- **WHEN** `scratchdb -c "SELECT 1 AS x WHERE false"` is run
- **THEN** stdout is:
  ```
  +---+
  | x |
  +---+
  +---+
  ```

#### Scenario: CSV output with NULL, empty string and quoting
- **WHEN** `scratchdb -c "SELECT 'x,y' AS s, CAST(NULL AS INTEGER) AS n, '' AS e, 'say \"hi\"' AS q" --format csv` is run
- **THEN** stdout is `s,n,e,q\n"x,y",,"","say ""hi"""\n`

#### Scenario: JSON output
- **WHEN** `scratchdb -c "SELECT x AS id, y AS amount, z AS ok FROM (VALUES (1, 1.50, true), (2, NULL, false)) AS t(x, y, z)" --format json` is run
- **THEN** stdout is `[{"id":1,"amount":1.50,"ok":true},{"id":2,"amount":null,"ok":false}]` followed by a line break

#### Scenario: Dates in table and JSON output
- **WHEN** `scratchdb -c "SELECT DATE '2024-01-05' AS d, 1 AS n"` is run, and then `scratchdb -c "SELECT DATE '2024-01-05' AS d, INTERVAL '1 day' AS i, TIMESTAMP '2024-01-05 10:00' AS ts, TIME '10:00:01.5' AS t" --format json`
- **THEN** the first writes:
  ```
  +------------+---+
  | d          | n |
  +------------+---+
  | 2024-01-05 | 1 |
  +------------+---+
  ```
  and the second `[{"d":"2024-01-05","i":"1 day","ts":"2024-01-05 10:00:00","t":"10:00:01.5"}]` followed by a line break

#### Scenario: JSON output of empty result
- **WHEN** `scratchdb -c "SELECT 1 AS x WHERE false" --format json` is run
- **THEN** stdout is `[]` followed by a line break
