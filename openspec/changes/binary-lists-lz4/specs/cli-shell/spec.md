## ADDED Requirements

### Requirement: Binary strings and lists in output
Every output format SHALL write `BYTEA` and list values as follows (see
the `sql-types` spec, "Binary string text" and "List text"): `table` and
`csv` write their value text, left-aligned in `table` and quoted in `csv`
by the usual rules (a list text with `, ` is quoted); `json` writes a
`BYTEA` as a JSON string of its value text, and a list as a JSON array
whose elements are written as values of the element type are (`null`,
numbers, strings, nested arrays), as DuckDB 2.0.1 writes lists (tested).

#### Scenario: Binary strings and lists in table output
- **WHEN** `scratchdb -c "SELECT X'AB01' AS b, i FROM 'testdata/lists.parquet' WHERE n = 1"` is run
- **THEN** stdout is:
  ```
  +--------+-----------+
  | b      | i         |
  +--------+-----------+
  | \xab01 | [1, 2, 3] |
  +--------+-----------+
  ```

#### Scenario: Binary strings and lists in CSV output
- **WHEN** `scratchdb --format csv -c "SELECT X'AB01' AS b, i, r FROM 'testdata/lists.parquet' WHERE n = 1 OR n = 3 ORDER BY n"` is run
- **THEN** stdout is `b,i,r\n\xab01,"[1, 2, 3]",[1]\n\xab01,,"[2, 3]"\n`

#### Scenario: Binary strings and lists in JSON output
- **WHEN** `scratchdb --format json -c "SELECT i, s, nn, d, bb FROM 'testdata/lists.parquet' WHERE n = 1 OR n = 3 ORDER BY n"` is run
- **THEN** stdout is `[{"i":[1,2,3],"s":["a","b c"],"nn":[[1],[2,3]],"d":["2024-01-15","2024-02-29"],"bb":["\\xab","\\x"]},{"i":null,"s":null,"nn":null,"d":null,"bb":null}]` followed by a line break
