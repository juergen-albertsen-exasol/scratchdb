## MODIFIED Requirements

### Requirement: List values
A list type `T[]` SHALL hold, per row, NULL or a list of zero or more
elements of type `T`, each of which may be NULL; `T` may itself be a list
type. Lists come from Parquet files (see the `parquet-reader` spec,
"Parquet list columns"), list literals and functions (see "List
literals"), casts, list columns of tables and `array_agg`. List values
SHALL be selected (also through `*`), carried through filters, joins,
sorts, `LIMIT`, CTEs, derived tables, subqueries (scalar subqueries
included), `LATERAL`, and the window functions; `IS [NOT] NULL`,
`typeof`, `count(l)`, `CASE`, `coalesce`, casts (see "List type names
and casts"), comparisons and keys (see "List comparison and ordering")
SHALL accept them. Arithmetic on lists and `||` with a list operand SHALL
fail with category `type` and a message containing the list type's name;
`||` of lists comes with step 11.3.

Fixture for this requirement and "List text" (in `testdata/`, Snappy):
`lists.parquet`, columns `n INT64 REQUIRED`; `i` list of `INT32`, `s`
list of `STRING`, `nn` list of lists of `INT64`, `d` list of `DATE`, `bb`
list of `BYTE_ARRAY` (no annotation), each list and element `OPTIONAL`;
and `r` list of `INT32`, list and elements `REQUIRED`; rows (`n`, `i`,
`s`, `nn`, `d`, `bb`, `r`):
`(1, [1, 2, 3], ['a', 'b c'], [[1], [2, 3]], [2024-01-15, 2024-02-29], [0xab, empty], [1])`,
`(2, [], [], [], [], [], [])`,
`(3, NULL, NULL, NULL, NULL, NULL, [2, 3])`,
`(4, [NULL, -5], [NULL, "it's", ''], [NULL, [], [NULL]], [NULL], [NULL], [4])`.

#### Scenario: Lists through filters and sorts
- **WHEN** `SELECT n, i FROM 'testdata/lists.parquet' WHERE n > 1 ORDER BY n DESC` is executed
- **THEN** the rows are `(4, '[NULL, -5]')`, `(3, NULL)`, `(2, '[]')` in that order

#### Scenario: Lists through joins and CTEs
- **WHEN** `WITH t AS MATERIALIZED (SELECT n, s FROM 'testdata/lists.parquet') SELECT a.n, b.s FROM t AS a JOIN t AS b ON a.n = b.n + 1 ORDER BY a.n` is executed
- **THEN** the rows are `(2, '[''a'', ''b c'']')`, `(3, '[]')`, `(4, NULL)` in that order, i.e. the texts `['a', 'b c']`, `[]` and NULL

#### Scenario: Lists through windows and subqueries
- **WHEN** `SELECT n, lag(nn) OVER (ORDER BY n) AS p FROM 'testdata/lists.parquet' ORDER BY n` and `SELECT (SELECT r FROM 'testdata/lists.parquet' WHERE n = 3) AS r` are executed
- **THEN** the first returns `(1, NULL)`, `(2, '[[1], [2, 3]]')`, `(3, '[]')`, `(4, NULL)` in that order, and the second `('[2, 3]')`

#### Scenario: NULL lists, counting and conditionals
- **WHEN** `SELECT count(i) AS c, count(*) AS a, sum(CASE WHEN i IS NULL THEN 1 ELSE 0 END) AS z FROM 'testdata/lists.parquet'` and `SELECT n, coalesce(i, r) AS l FROM 'testdata/lists.parquet' ORDER BY n` are executed
- **THEN** the first returns `(3, 4, 1)`, and the second `(1, '[1, 2, 3]')`, `(2, '[]')`, `(3, '[2, 3]')`, `(4, '[NULL, -5]')` in that order

#### Scenario: Refused list operations
- **WHEN** each of `SELECT i || 'x' FROM 'testdata/lists.parquet'`, `SELECT i + 1 FROM 'testdata/lists.parquet'` and `SELECT CAST(i AS INTEGER) FROM 'testdata/lists.parquet'` is executed
- **THEN** each fails with category `type` and a message containing `INTEGER[]`

#### Scenario: List types combine only with list types
- **WHEN** `SELECT coalesce(i, n) FROM 'testdata/lists.parquet'` and `SELECT coalesce(i, nn) FROM 'testdata/lists.parquet'` are executed
- **THEN** both fail with category `type`; the first message contains `INTEGER[]` and `BIGINT`, the second `INTEGER[]` and `BIGINT[][]`

## ADDED Requirements

### Requirement: List literals
The system SHALL build list values from `[e1, e2, ...]`, `ARRAY[e1, e2,
...]`, `list_value(e1, e2, ...)` and `make_array(e1, e2, ...)`, all with
the same meaning: a list of the values of the expressions, in order,
evaluated per row. The element type SHALL be the common type of the
elements as for the columns of `VALUES` (a quoted literal adapts to the
other elements; elements that are all quoted literals give `VARCHAR`);
elements without a common type SHALL fail with category `type` and a
message containing both types. `[]`, `ARRAY[]`, `list_value()` and lists
of only NULLs SHALL have the type `NULL[]`, which combines with every
list type (`NULL[]` with `T[]` is `T[]`). Two list types SHALL combine to
the list of their element types' common type (`INTEGER[]` and
`BIGINT[]` give `BIGINT[]`), recursively; a list type and a type that is
no list SHALL NOT combine. `array` SHALL stay usable as a name; it starts
a literal only right before `[`.

#### Scenario: Literal forms
- **WHEN** `SELECT [1, 2, 3] AS a, ARRAY[1, 2] AS b, list_value('x', NULL) AS c, make_array(1.5, 2) AS d, [[1], [], NULL] AS e, typeof([1, 2]) AS t, typeof(['a', 'b']) AS u, typeof([[1.5]]) AS v` is executed
- **THEN** the row is `('[1, 2, 3]', '[1, 2]', '[''x'', NULL]', '[1.5, 2.0]', '[[1], [], NULL]', 'BIGINT[]', 'VARCHAR[]', 'DECIMAL(2,1)[][]')`

#### Scenario: Empty lists and NULL elements
- **WHEN** `SELECT typeof([]) AS a, typeof([NULL]) AS b, [] AS c, typeof(coalesce(NULL, [], [1])) AS d, typeof([[], [1]]) AS e` is executed
- **THEN** the row is `('NULL[]', 'NULL[]', '[]', 'BIGINT[]', 'BIGINT[][]')`

#### Scenario: Elements from columns
- **WHEN** `SELECT n, [n, n * 10] AS l, [s, ['z']] AS m FROM 'testdata/lists.parquet' WHERE n < 3 ORDER BY n` is executed
- **THEN** the rows are `(1, '[1, 10]', '[[''a'', ''b c''], [''z'']]')` and `(2, '[2, 20]', '[[], [''z'']]')` in that order

#### Scenario: Elements of different types
- **WHEN** `SELECT [1, 2.5] AS a, typeof([1, 2.5]) AS t` and `SELECT [1, '2'] AS b` are executed
- **THEN** the first returns `('[1.0, 2.5]', 'DECIMAL(20,1)[]')` and the second `('[1, 2]')`

#### Scenario: Elements without a common type
- **WHEN** `SELECT [1, DATE '2024-01-01']` and `SELECT [1, 'a']` are executed
- **THEN** both fail with category `type`; the first message contains `BIGINT` and `DATE`, the second `a`

#### Scenario: array stays a name
- **WHEN** `SELECT array FROM (VALUES (7)) AS t(array)` is executed
- **THEN** the result is the single row `(7)`

### Requirement: List type names and casts
A type name followed by one or more `[]` SHALL name a list type (`INTEGER[]`,
`VARCHAR[][]`) wherever a type name is accepted (`CAST`, `::`, column
types of `CREATE TABLE`). `CAST` SHALL convert: a list to another list
type when its element type converts, element by element (recursively),
failing as the element conversion fails (category `type`); `VARCHAR` text to a list type;
a list to `VARCHAR` (see "List text"); NULL to any list type. Other
conversions to or from list types SHALL fail with category `type`.

List text SHALL be read as written by "List text": `[`, elements separated
by `,`, `]`, blanks around elements ignored; an element is `NULL` in any
case (unquoted), a quoted SQL string with `''` for a quote, a nested list
`[...]`, or unquoted text up to the next `,` or `]`, trimmed. Each
element's text SHALL be converted from `VARCHAR` to the element type.
Text that is not of this form, or an element that does not convert,
SHALL fail with category `type` and a message containing the list type or
the element, as failed casts of other types do; a quoted literal
(`CAST('[1, 2' AS INTEGER[])`, or a quoted literal where a list is
expected, as in a comparison with a list or a list column of `INSERT`) is
checked when the statement is bound, text from data when it is
converted.

#### Scenario: Casts between list types
- **WHEN** `SELECT CAST([1, 2] AS DOUBLE[]) AS a, typeof([1, 2]::INTEGER[]) AS b, CAST([['1'], NULL] AS INTEGER[][]) AS c, CAST(NULL AS VARCHAR[]) IS NULL AS d, CAST(i AS BIGINT[]) AS e FROM 'testdata/lists.parquet' WHERE n = 4` is executed
- **THEN** the row is `('[1.0, 2.0]', 'INTEGER[]', '[[1], NULL]', true, '[NULL, -5]')`

#### Scenario: Element conversion fails
- **WHEN** `SELECT CAST(['1', 'x'] AS INTEGER[])` and `SELECT CAST([300] AS TINYINT[])` are executed
- **THEN** both fail with category `type`; the first message contains `x`

#### Scenario: Text to lists
- **WHEN** `SELECT CAST('[1, NULL, -3]' AS INTEGER[]) AS a, CAST('[''it''''s'', null, b c , '''']' AS VARCHAR[]) AS b, CAST('[[1], [], NULL]' AS BIGINT[][]) AS c, CAST(' [ ] ' AS DATE[]) AS d, CAST('[2024-01-15]' AS DATE[]) AS e` is executed
- **THEN** the row is `('[1, NULL, -3]', '[''it''''s'', NULL, ''b c'', '''']', '[[1], [], NULL]', '[]', '[''2024-01-15'']')`

#### Scenario: Malformed list text
- **WHEN** `SELECT CAST('[1, 2' AS INTEGER[])`, `SELECT CAST('1, 2' AS INTEGER[])`, `SELECT CAST('[1, x]' AS INTEGER[])` and `SELECT n FROM 'testdata/lists.parquet' WHERE r = '[2, 3'` are executed
- **THEN** each fails with category `type` and a message containing `INTEGER[]` or the element `x`

#### Scenario: Malformed list text from data
- **WHEN** `SELECT CAST(x AS INTEGER[]) FROM (VALUES ('[1]'), ('[1, 2')) AS t(x)` is executed
- **THEN** an error with category `type` is returned and its message contains `INTEGER[]`

#### Scenario: Round trip through text
- **WHEN** `SELECT CAST(CAST(s AS VARCHAR) AS VARCHAR[]) = s AS same FROM 'testdata/lists.parquet' WHERE n = 4` is executed
- **THEN** the result is the single row `(true)`

#### Scenario: Conversions that do not exist
- **WHEN** `SELECT CAST([1] AS INTEGER)`, `SELECT CAST(1 AS INTEGER[])` and `SELECT CAST([DATE '2024-01-01'] AS INTEGER[])` are executed
- **THEN** each fails with category `type` and a message containing `[]`

### Requirement: List element access
`l[i]` SHALL be the `i`-th element of the list `l` (1-based); a negative
`i` SHALL count from the end (`-1` is the last element); `0`, a position
beyond either end, a NULL position and a NULL list SHALL give NULL. The
result type SHALL be the element type; `i` SHALL be an integer (else
category `type`). `l[a:b]` SHALL be the list of the elements from
position `a` to position `b`, both included, with the same numbering;
`l[a:]` and `l[:b]` SHALL leave out a bound (the start or end of the
list); bounds beyond the list SHALL be clipped; `a` after `b` SHALL give
`[]`; a NULL bound or a NULL list SHALL give NULL. A subscript SHALL apply
to any operand (`l[1][2]`, `(expr)[1]`, `f(x)[2]`) and bind tighter than
`::`. A subscript of a value that is not a list SHALL fail with category
`type` and a message containing its type. This follows DuckDB (tested);
PostgreSQL reads negative positions as array bounds (from documentation).

#### Scenario: Elements by position
- **WHEN** `SELECT [10, 20, 30][1] AS a, [10, 20, 30][-1] AS b, [10, 20, 30][0] AS c, [10, 20, 30][4] AS d, [10, 20, 30][-4] AS e, [10, 20, 30][NULL] AS f, CAST(NULL AS INTEGER[])[1] AS g, [[1, 2], [3]][1][2] AS h, typeof([[1, 2]][1]) AS t` is executed
- **THEN** the row is `(10, 30, NULL, NULL, NULL, NULL, NULL, 2, 'BIGINT[]')`

#### Scenario: Elements of columns
- **WHEN** `SELECT n, i[2] AS a, s[2] AS b, nn[-1] AS c FROM 'testdata/lists.parquet' ORDER BY n` is executed
- **THEN** the rows are `(1, 2, 'b c', '[2, 3]')`, `(2, NULL, NULL, NULL)`, `(3, NULL, NULL, NULL)`, `(4, -5, 'it''s', '[NULL]')` in that order

#### Scenario: Slices
- **WHEN** `SELECT [1, 2, 3, 4][2:3] AS a, [1, 2, 3, 4][2:] AS b, [1, 2, 3, 4][:2] AS c, [1, 2, 3, 4][-2:] AS d, [1, 2, 3, 4][0:10] AS e, [1, 2, 3, 4][3:2] AS f, [1, 2, 3, 4][NULL:2] AS g, ([1, 2, 3])[2:2] AS h` is executed
- **THEN** the row is `('[2, 3]', '[2, 3, 4]', '[1, 2]', '[3, 4]', '[1, 2, 3, 4]', '[]', NULL, '[2]')`

#### Scenario: Subscripts of other values
- **WHEN** `SELECT 'abc'[1]` and `SELECT [1, 2]['a']` are executed
- **THEN** both fail with category `type`; the first message contains `VARCHAR`

### Requirement: List comparison and ordering
Lists of types with a common type SHALL compare (`=`, `<>`, `<`, `<=`,
`>`, `>=`, `IN`, `BETWEEN`, `nullif`, `greatest`, `least`) element by
element: the first unequal pair of elements decides; a list that is a
prefix of the other comes first; NULL elements SHALL be equal to each
other and greater than every value. A comparison with a NULL list SHALL be
NULL. The same order SHALL hold for `ORDER BY` (with `DESC`, `NULLS
FIRST`/`LAST` applying to NULL lists), and the same equality for `GROUP
BY`, `DISTINCT`, `DISTINCT ON`, `UNION`, `INTERSECT`, `EXCEPT`, join
keys, `PARTITION BY` and a window's `ORDER BY`, `count(DISTINCT l)` and
correlated subqueries that reference a list. `min(l)` and `max(l)` SHALL
give the least and greatest list of a group in this order (NULL lists
ignored). PostgreSQL arrays and DuckDB lists order the same way.

#### Scenario: Comparing lists
- **WHEN** `SELECT [1, 2] = [1, 2] AS a, [1, 2] < [1, 3] AS b, [1, 2] < [1, 2, 0] AS c, [1, NULL] = [1, NULL] AS d, [1, 2] < [1, NULL] AS e, [] < [NULL] AS f, [1, 2] = [1.0, 2.0] AS g, [1, 2] IN ([3], [1, 2]) AS h, [2] BETWEEN [1] AND [3] AS i, CAST(NULL AS INTEGER[]) = [1] AS j, greatest([1, 2], [1, 3]) AS k` is executed
- **THEN** the row is `(true, true, true, true, true, true, true, true, true, NULL, '[1, 3]')`

#### Scenario: Ordering lists
- **WHEN** `SELECT l FROM (VALUES ([1, NULL]), ([1, 2]), ([1]), ([]), (NULL), ([0, 5])) AS t(l) ORDER BY l` and the same with `ORDER BY l DESC NULLS LAST` are executed
- **THEN** the first returns `[]`, `[0, 5]`, `[1]`, `[1, 2]`, `[1, NULL]`, NULL in that order, and the second `[1, NULL]`, `[1, 2]`, `[1]`, `[0, 5]`, `[]`, NULL

#### Scenario: Grouping and distinct lists
- **WHEN** `SELECT l, count(*) AS c FROM (VALUES ([1, NULL]), ([1, NULL]), ([1]), (NULL), (NULL)) AS t(l) GROUP BY l ORDER BY l` and `SELECT count(DISTINCT l) AS d FROM (VALUES ([1]), ([1]), ([2]), (NULL)) AS t(l)` are executed
- **THEN** the first returns `('[1]', 1)`, `('[1, NULL]', 2)`, `(NULL, 2)` in that order, and the second `(2)`

#### Scenario: Lists as keys of joins, set operations and windows
- **WHEN** `SELECT a.n, b.n FROM 'testdata/lists.parquet' AS a JOIN 'testdata/lists.parquet' AS b ON a.d = b.d ORDER BY a.n`, `SELECT r FROM 'testdata/lists.parquet' INTERSECT SELECT [2, 3] ORDER BY 1`, `SELECT DISTINCT s FROM 'testdata/lists.parquet' ORDER BY s` and `SELECT n, row_number() OVER (PARTITION BY i = [] ORDER BY s DESC) AS r FROM 'testdata/lists.parquet' ORDER BY n` are executed
- **THEN** the first returns `(1, 1)`, `(2, 2)`, `(4, 4)` in that order, the second `('[2, 3]')`, the third `[]`, `['a', 'b c']`, `[NULL, 'it''s', '']`, NULL in that order, and the fourth `(1, 2)`, `(2, 1)`, `(3, 1)`, `(4, 1)`

#### Scenario: Minimum and maximum of lists
- **WHEN** `SELECT min(i) AS a, max(i) AS b, min(nn) AS c, max(s) AS d FROM 'testdata/lists.parquet'` is executed
- **THEN** the row is `('[]', '[NULL, -5]', '[]', '[NULL, ''it''''s'', '''']')`

#### Scenario: Lists in correlated subqueries
- **WHEN** `SELECT n, (SELECT count(*) FROM 'testdata/lists.parquet' AS b WHERE b.r >= a.r) AS c FROM 'testdata/lists.parquet' AS a ORDER BY n` is executed
- **THEN** the rows are `(1, 3)`, `(2, 4)`, `(3, 2)`, `(4, 1)` in that order
