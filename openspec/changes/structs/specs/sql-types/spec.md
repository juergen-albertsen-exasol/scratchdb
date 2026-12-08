## ADDED Requirements

### Requirement: Struct values
A struct type `STRUCT(f1 T1, f2 T2, ...)` SHALL hold, per row, NULL or a
value with one value (possibly NULL) for each of its fields, in their
declared order; field types may be any type, lists and structs included.
A struct type SHALL have at least one field, and field names SHALL be
unique, compared ASCII case-insensitively (their spelling is kept).
Structs come from Parquet files (see the `parquet-reader` spec, "Parquet
struct columns"), struct literals (see "Struct literals"), casts, struct
columns of tables, and list elements. Struct values SHALL be selected
(also through `*`), carried through filters, joins, sorts, `LIMIT`,
CTEs, derived tables, subqueries, `LATERAL`, the window functions,
`array_agg`, lists and tables (written by `INSERT`, kept in a data
directory and its checkpoints); `IS [NOT] NULL` (true only for a NULL
struct, not for one whose fields are all NULL, as in DuckDB; PostgreSQL
tests every field), `typeof`, `count(s)`, `CASE`, `coalesce`, casts and
comparisons SHALL accept them. Arithmetic on structs, `||` with a struct
operand and string functions of structs SHALL fail with category `type`
and a message containing the struct type's name. `COPY ... TO` a
Parquet file SHALL fail with category `type` for a struct column, as for
a list column; CSV writes its text (see "Struct text"), JSON an object
of its fields.

The name of a struct type SHALL be `STRUCT(` followed by the fields as
`name TYPE` separated by `, ` and `)`; a field name that is not a plain
lower-case name (letters, digits, `_`, not starting with a digit) is
written in double quotes with `"` doubled: `STRUCT(a INTEGER, "x y"
VARCHAR)`.

#### Scenario: Structs through queries
- **WHEN** `SELECT n, p FROM 'testdata/structs.parquet' WHERE n > 1 ORDER BY n DESC` and `WITH t AS MATERIALIZED (SELECT n, q FROM 'testdata/structs.parquet') SELECT a.n, b.q FROM t AS a JOIN t AS b ON a.n = b.n + 1 ORDER BY a.n` are executed
- **THEN** the first returns `(4, '{''x'': -4, ''y'': ''it''''s''}')`, `(3, '{''x'': NULL, ''y'': NULL}')`, `(2, NULL)` in that order, and the second `(2, '{''a'': 10, ''inner'': {''d'': ''2024-01-15''}}')`, `(3, '{''a'': 20, ''inner'': NULL}')`, `(4, '{''a'': 30, ''inner'': {''d'': NULL}}')`

#### Scenario: NULL structs and NULL fields
- **WHEN** `SELECT count(p) AS c, count(*) FILTER (WHERE p IS NULL) AS z, count(*) FILTER (WHERE p.x IS NULL) AS fx FROM 'testdata/structs.parquet'` and `SELECT {'a': NULL} IS NULL AS a, CAST(NULL AS STRUCT(a INTEGER)) IS NULL AS b` are executed
- **THEN** the first returns `(3, 1, 2)` and the second `(false, true)`

#### Scenario: Structs in windows, lists and aggregates
- **WHEN** `SELECT n, lag(p) OVER (ORDER BY n) AS l FROM 'testdata/structs.parquet' WHERE n < 3 ORDER BY n`, `SELECT array_agg(p ORDER BY n) AS a FROM 'testdata/structs.parquet' WHERE n < 3` and `SELECT [{'a': 1}, NULL, {'a': 2}][3].a AS b` are executed
- **THEN** they return `(1, NULL)`, `(2, '{''x'': 1, ''y'': ''a''}')`; `('[{''x'': 1, ''y'': ''a''}, NULL]')`; and `(2)`

#### Scenario: Refused struct operations
- **WHEN** each of `SELECT p + 1 FROM 'testdata/structs.parquet'`, `SELECT p || 'x' FROM 'testdata/structs.parquet'` and `SELECT upper(p) FROM 'testdata/structs.parquet'` is executed
- **THEN** each fails with category `type` and a message containing `STRUCT(x INTEGER, y VARCHAR)`

#### Scenario: Struct type names
- **WHEN** `SELECT typeof(p) AS a, typeof(q) AS b, typeof({'x y': 1, 'A': [1]}) AS c FROM 'testdata/structs.parquet' LIMIT 1` is executed
- **THEN** the row is `('STRUCT(x INTEGER, y VARCHAR)', 'STRUCT(a BIGINT, inner STRUCT(d DATE))', 'STRUCT("x y" BIGINT, "A" BIGINT[])')`

#### Scenario: Structs in tables
- **WHEN** `CREATE TABLE t (id INTEGER, s STRUCT(a INTEGER, b VARCHAR[]))`, `INSERT INTO t VALUES (1, {'a': 1, 'b': ['x']}), (2, NULL), (3, {'b': NULL, 'a': 3})` and `SELECT id, s, s.b[1] AS b FROM t ORDER BY id` are executed
- **THEN** the rows are `(1, '{''a'': 1, ''b'': [''x'']}', 'x')`, `(2, NULL, NULL)`, `(3, '{''a'': 3, ''b'': NULL}', NULL)` in that order

#### Scenario: Structs survive a restart
- **WHEN** a table with a column `s STRUCT(a INTEGER, b STRUCT(c VARCHAR))` gets the rows `{'a': 1, 'b': {'c': 'x'}}`, `NULL` and `{'a': NULL, 'b': NULL}` in a data directory, and the database is opened again, once before and once after `CHECKPOINT`
- **THEN** `SELECT s FROM t` returns the three values unchanged both times

### Requirement: Struct literals
The system SHALL build struct values from:

- `{key: value, ...}`: each key a quoted string or a name (as written,
  quotes removed), each value an expression; the fields in the order
  written (as in DuckDB);
- `struct_pack(name := value, ...)`: the same, with names only;
- `ROW(v1, v2, ...)` (and `row(...)`): fields named `f1`, `f2`, ... as
  PostgreSQL names the fields of an anonymous record (DuckDB 2.0.1 makes
  an unnamed `TUPLE` instead, tested).

Each field's type SHALL be its value's type; a quoted literal is
`VARCHAR` and `NULL` is of type `NULL`. `{}`, `struct_pack()`, `ROW()`
and duplicate field names (compared case-insensitively) SHALL fail with
category `binding`. `row` SHALL stay usable as a name; it starts a
literal only right before `(`, and `{` starts a literal anywhere an
expression starts.

#### Scenario: Literal forms
- **WHEN** `SELECT {'a': 1, 'b': 'x'} AS s, {a: 1.5, "B": NULL} AS t, struct_pack(k := [1], m := {'n': true}) AS u, ROW(1, 'x') AS r, typeof(ROW(1, 'x')) AS tr, typeof({'a': NULL}) AS tn` is executed
- **THEN** the row is `('{''a'': 1, ''b'': ''x''}', '{''a'': 1.5, ''B'': NULL}', '{''k'': [1], ''m'': {''n'': true}}', '{''f1'': 1, ''f2'': ''x''}', 'STRUCT(f1 BIGINT, f2 VARCHAR)', 'STRUCT(a NULL)')`

#### Scenario: Fields from columns
- **WHEN** `SELECT {'n': n, 'xs': [p.x, n]} AS s FROM 'testdata/structs.parquet' WHERE n < 3 ORDER BY n` is executed
- **THEN** the rows are `('{''n'': 1, ''xs'': [1, 1]}')` and `('{''n'': 2, ''xs'': [NULL, 2]}')` in that order

#### Scenario: Malformed literals
- **WHEN** `SELECT {}`, `SELECT {'a': 1, 'A': 2}`, `SELECT struct_pack(a := 1, a := 2)` and `SELECT ROW()` are executed
- **THEN** each fails with category `binding` (or `syntax` for `{}` and `ROW()`)

#### Scenario: row as a name
- **WHEN** `SELECT row FROM (VALUES (7)) AS t(row)` is executed
- **THEN** the result is the single row `(7)`

### Requirement: Struct field access
The system SHALL return, for `s.name`, `s['name']` (a string literal) and
`struct_extract(s, 'name')`, the field `name` of the struct `s` (matched ASCII
case-insensitively, an exact spelling first), NULL when `s` is NULL; the
result type is the field's type. A name in a column reference SHALL be
resolved as a column first: `a.b.c` is the column `c` of table `b` of
schema `a` when there is one, else the field `c` of column `b` of table
`a`, else the field `c` of the field `b` of the column `a`, and so on
(the longest prefix that names a column wins, as in DuckDB). `(expr).name`
SHALL access a field of any expression. A field that does not exist SHALL
fail with category `binding` and a message containing the name and the
struct's field names; `.name` or `['name']` after a value that is not a
struct SHALL fail with category `type` (or `binding`, when the name could
also be a column that does not exist). A subscript with a non-constant
string SHALL fail with category `binding`.

#### Scenario: Field access forms
- **WHEN** `SELECT n, p.x AS a, p['y'] AS b, struct_extract(q, 'inner').d AS c, t.q.inner.d AS d, (q).A AS e FROM 'testdata/structs.parquet' AS t ORDER BY n` is executed
- **THEN** the rows are `(1, 1, 'a', '2024-01-15', '2024-01-15', 10)`, `(2, NULL, NULL, NULL, NULL, 20)`, `(3, NULL, NULL, NULL, NULL, 30)` and `(4, -4, 'it''s', '2024-02-29', '2024-02-29', 40)` in that order

#### Scenario: Columns win over fields
- **WHEN** `SELECT s.a FROM (SELECT {'a': 1} AS s, 2 AS a) AS s` is executed
- **THEN** the result is the single row `(2)`

#### Scenario: Missing fields and non-structs
- **WHEN** `SELECT p.z FROM 'testdata/structs.parquet'`, `SELECT ({'a': 1}).b`, `SELECT n['x'] FROM 'testdata/structs.parquet'` and `SELECT p[y] FROM 'testdata/structs.parquet' AS t, (VALUES ('x')) AS v(y)` are executed
- **THEN** the first fails with category `binding` and a message containing `z`, `x` and `y`; the second with category `binding` and a message containing `b`; the third with category `type`; the fourth with category `binding`

### Requirement: Struct text
The text of a struct value SHALL be `{`, its fields as `'name': value`
separated by `, `, then `}`: the name as a quoted SQL string with `'`
doubled, the value as an element in "List text" (`NULL`, numbers,
booleans, lists and structs as their text, every other value as a quoted
SQL string). So output reads back as a struct literal. This is DuckDB
2.0.1's form except that DuckDB leaves strings unquoted (tested);
PostgreSQL writes `(1,x)` (from documentation).

#### Scenario: Structs as text
- **WHEN** `SELECT CAST({'a': 1, 'b': 'it''s', 'c': [DATE '2024-01-15'], 'd': {'e': NULL}, 'x y': true} AS VARCHAR) AS t` is executed
- **THEN** the result is the text `{'a': 1, 'b': 'it''s', 'c': ['2024-01-15'], 'd': {'e': NULL}, 'x y': true}`

### Requirement: Struct type names and casts
`STRUCT(name TYPE, ...)` SHALL name a struct type wherever a type name is
accepted (`CAST`, `::`, column types of `CREATE TABLE`), with field names
as names or quoted names and any type, `[]` after it naming a list of
structs. `CAST` SHALL convert: a struct to another struct type whose
field names are the same set (compared case-insensitively), field by
field by name, into the target's order (as in DuckDB), failing as the
field conversion fails; `VARCHAR` text to a struct type; a struct to
`VARCHAR` (see "Struct text"); NULL to any struct type. Other conversions
to or from struct types SHALL fail with category `type`.

Struct text SHALL be read as "Struct text" writes it: `{`, fields `key:
value` separated by `,`, `}`, blanks ignored; a key is a quoted string or
unquoted text up to `:`; a value as an element of list text (`NULL`, a
quoted string, a list, a struct `{...}`, or unquoted text up to the next
`,` or `}`). Fields SHALL be matched by name; fields the text lacks are
NULL (as in DuckDB); a key that is no field, a repeated key, or text not
of this form SHALL fail with category `type`.

#### Scenario: Casts between struct types
- **WHEN** `SELECT CAST({'a': 1, 'b': 2} AS STRUCT(b DOUBLE, a VARCHAR)) AS s, typeof({'a': 1}::STRUCT(a INTEGER)) AS t, CAST(NULL AS STRUCT(a DATE)) IS NULL AS u` is executed
- **THEN** the row is `('{''b'': 2.0, ''a'': ''1''}', 'STRUCT(a INTEGER)', true)`

#### Scenario: Text to structs
- **WHEN** `SELECT CAST('{''a'': 1, ''b'': ''it''''s''}' AS STRUCT(a INTEGER, b VARCHAR)) AS s, CAST('{a: 2}' AS STRUCT(a INTEGER, b VARCHAR)) AS t, CAST('{x: {y: [1, 2]}}' AS STRUCT(x STRUCT(y INTEGER[]))) AS u` is executed
- **THEN** the row is `('{''a'': 1, ''b'': ''it''''s''}', '{''a'': 2, ''b'': NULL}', '{''x'': {''y'': [1, 2]}}')`

#### Scenario: Conversions that fail
- **WHEN** `SELECT CAST({'a': 1} AS STRUCT(b INTEGER))`, `SELECT CAST({'a': 'x'} AS STRUCT(a INTEGER))`, `SELECT CAST('{c: 1}' AS STRUCT(a INTEGER))`, `SELECT CAST('{a: 1' AS STRUCT(a INTEGER))` and `SELECT CAST({'a': 1} AS INTEGER)` are executed
- **THEN** each fails with category `type`

#### Scenario: Round trip through text
- **WHEN** `SELECT CAST(CAST(q AS VARCHAR) AS STRUCT(a BIGINT, inner STRUCT(d DATE))) = q AS same FROM 'testdata/structs.parquet' WHERE n = 1` is executed
- **THEN** the result is the single row `(true)`

### Requirement: Struct comparison and ordering
Two struct types SHALL combine (common type, comparisons, `CASE`,
`coalesce`, `VALUES` columns, `UNION`, list elements) when they have the
same field names in the same order (compared case-insensitively; the
left operand's spelling wins) and each pair of field types combines; the
result is the struct of the fields' common types. A quoted literal next to
a struct SHALL be read as struct text. Structs SHALL compare (`=`, `<>`,
`<`, `<=`, `>`, `>=`, `IN`, `BETWEEN`) field by field in declared order:
the first unequal pair decides; NULL fields SHALL be equal to each other
and greater than every value, as list elements are. A comparison with a
NULL struct SHALL be NULL. The same order SHALL hold for `ORDER BY`, and
the same equality for `GROUP BY`, `DISTINCT`, set operations, join keys,
`PARTITION BY` and `min`/`max`. Struct types that do not combine SHALL
fail with category `type` and a message containing both types. DuckDB
orders structs the same way (tested); it also compares structs with
different field names, which is refused here.

#### Scenario: Comparing structs
- **WHEN** `SELECT {'a': 1} = {'a': 1} AS a, {'a': 1, 'b': NULL} < {'a': 1, 'b': 2} AS b, {'a': 2} > {'a': 1} AS c, {'a': 1} = {'A': 1.0} AS d, {'a': 1} IN ({'a': 2}, {'a': 1}) AS e, CAST(NULL AS STRUCT(a INTEGER)) = {'a': 1} AS f, {'a': 1} = '{a: 1}' AS g, typeof(coalesce({'a': 1}, {'a': 2.5})) AS h` is executed
- **THEN** the row is `(true, false, true, true, true, NULL, true, 'STRUCT(a DECIMAL(20,1))')`

#### Scenario: Ordering and grouping structs
- **WHEN** `SELECT s, count(*) AS c FROM (VALUES ({'a': 2}), ({'a': NULL}), ({'a': 1}), (NULL), ({'a': 1})) AS t(s) GROUP BY s ORDER BY s` is executed
- **THEN** the rows are `('{''a'': 1}', 2)`, `('{''a'': 2}', 1)`, `('{''a'': NULL}', 1)`, `(NULL, 1)` in that order

#### Scenario: Structs that do not combine
- **WHEN** `SELECT {'a': 1} = {'b': 1}` and `SELECT coalesce({'a': 1}, {'a': 'x', 'b': 2})` are executed
- **THEN** both fail with category `type`
