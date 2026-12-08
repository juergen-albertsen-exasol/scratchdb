## ADDED Requirements

### Requirement: Map values
A map type `MAP(K, V)` SHALL hold, per row, NULL or a sequence of
entries, each a key of type `K` and a value (possibly NULL) of type `V`,
in the order they were inserted; keys SHALL be non-NULL and unique (no
two keys equal under `=`). Key and value types may be any type, lists,
structs and maps included. Maps come from Parquet files (see the
`parquet-reader` spec, "Parquet map columns"), construction (see "Map
construction"), casts, map columns of tables, list elements and struct
fields. Map values SHALL be selected (also through `*`), carried through
filters, joins, sorts, `LIMIT`, CTEs, derived tables, subqueries,
`LATERAL`, the window functions, `array_agg`, lists, structs and tables
(written by `INSERT`, kept in a data directory and its checkpoints);
`IS [NOT] NULL` (true only for a NULL map, not an empty one), `typeof`,
`count(m)`, `CASE`, `coalesce`, casts and comparisons SHALL accept them.
Arithmetic on maps, `||` with a map operand, string functions, `len`,
field access (`m.a`) and `unnest` of a map SHALL fail with category
`type` and a message containing the map type's name. `COPY ... TO` a
Parquet file SHALL fail with category `type` for a map column; CSV writes
its text (see "Map text"), JSON an object whose names are the keys'
value text, as DuckDB 2.0.1 writes it (tested).

The name of a map type SHALL be `MAP(K, V)` with the key and value types'
names. The type of `MAP {}` and `map()` SHALL be `MAP(NULL, NULL)`, as
in DuckDB 2.0.1 (tested).

#### Scenario: Maps through queries
- **WHEN** `SELECT n, m FROM 'testdata/maps.parquet' WHERE m IS NOT NULL ORDER BY n DESC` and `WITH t AS MATERIALIZED (SELECT n, i FROM 'testdata/maps.parquet') SELECT a.n, b.i FROM t AS a JOIN t AS b ON a.n = b.n + 1 ORDER BY a.n` are executed
- **THEN** the first returns `(4, '{''c''=3}')`, `(3, '{}')`, `(1, '{''a''=1, ''b''=NULL}')` in that order, and the second `(2, '{1=''x''}')`, `(3, '{}')`, `(4, '{2=''y'', -1=''it''''s''}')`

#### Scenario: NULL maps and empty maps
- **WHEN** `SELECT count(m) AS c, count(*) FILTER (WHERE cardinality(m) = 0) AS e, count(*) FILTER (WHERE m IS NULL) AS z FROM 'testdata/maps.parquet'` is executed
- **THEN** the result is `(3, 1, 1)`

#### Scenario: Maps in windows, lists and aggregates
- **WHEN** `SELECT n, lag(i) OVER (ORDER BY n) AS l FROM 'testdata/maps.parquet' WHERE n < 3 ORDER BY n`, `SELECT array_agg(i ORDER BY n) AS a FROM 'testdata/maps.parquet' WHERE n < 3` and `SELECT [MAP {'a': 1}, NULL][1]['a'] AS b, {'m': MAP {1: 2}}.m[1] AS c` are executed
- **THEN** they return `(1, NULL)`, `(2, '{1=''x''}')`; `('[{1=''x''}, {}]')`; and `(1, 2)`

#### Scenario: Refused map operations
- **WHEN** each of `SELECT m + 1 FROM 'testdata/maps.parquet'`, `SELECT m || 'x' FROM 'testdata/maps.parquet'`, `SELECT upper(m) FROM 'testdata/maps.parquet'`, `SELECT len(m) FROM 'testdata/maps.parquet'`, `SELECT m.a FROM 'testdata/maps.parquet'` and `SELECT unnest(m) FROM 'testdata/maps.parquet'` is executed
- **THEN** each fails with category `type` and a message containing `MAP(VARCHAR, INTEGER)`

#### Scenario: Map type names
- **WHEN** `SELECT typeof(m) AS a, typeof(i) AS b, typeof(MAP {'a': [1]}) AS c, typeof(map()) AS d FROM 'testdata/maps.parquet' LIMIT 1` is executed
- **THEN** the row is `('MAP(VARCHAR, INTEGER)', 'MAP(BIGINT, VARCHAR)', 'MAP(VARCHAR, BIGINT[])', 'MAP(NULL, NULL)')`

#### Scenario: Maps in tables
- **WHEN** `CREATE TABLE t (id INTEGER, m MAP(VARCHAR, INTEGER[]))`, `INSERT INTO t VALUES (1, MAP {'a': [1]}), (2, NULL), (3, MAP {})` and `SELECT id, m, m['a'] AS a FROM t ORDER BY id` are executed
- **THEN** the rows are `(1, '{''a''=[1]}', '[1]')`, `(2, NULL, NULL)`, `(3, '{}', NULL)` in that order

#### Scenario: Maps survive a restart
- **WHEN** a table with a column `m MAP(VARCHAR, STRUCT(c INTEGER))` gets the rows `MAP {'x': {'c': 1}, 'y': NULL}`, `NULL` and `MAP {}` in a data directory, and the database is opened again, once before and once after `CHECKPOINT`
- **THEN** `SELECT m FROM t` returns the three values unchanged both times

### Requirement: Map construction
The system SHALL build map values from:

- `MAP {key: value, ...}` (`MAP` right before `{`), keys and values any
  expressions; `MAP {}` the empty map;
- `map(keys, values)`, two lists of equal length, entry `i` made of their
  `i`-th elements; `map()` the empty map;
- `map_from_entries(entries)`, a list of structs of two fields (key and
  value by position, whatever their names), as in DuckDB 2.0.1 (tested).

The key type SHALL be the common type of the keys and the value type the
common type of the values, as for list elements (see "List literals"); a
quoted literal is `VARCHAR`. A NULL key SHALL fail with category
`execution` and a message containing `NULL`; a key equal to an earlier
key with category `execution` and a message containing `unique`; key
and value lists of different lengths with category `execution`. A NULL
argument of `map` or `map_from_entries` SHALL give NULL (DuckDB 2.0.1
gives NULL for `map` and fails for `map_from_entries(NULL)`, tested). An
argument of `map` that is not a list, or of `map_from_entries` that is
not a list of two-field structs, SHALL fail with category `type`. `map`
stays usable as a name; `MAP` starts a literal only right before `{`.

#### Scenario: Construction forms
- **WHEN** `SELECT MAP {'a': 1, 'b': 2} AS a, map(['x', 'y'], [1.5, NULL]) AS b, MAP {} AS c, map() AS d, map_from_entries([{'k': 1, 'v': 'x'}, {'k': 2, 'v': NULL}]) AS e, MAP {1: 'a', 2.5: 'b'} AS f, typeof(MAP {1: 'a', 2.5: 'b'}) AS g` is executed
- **THEN** the row is `('{''a''=1, ''b''=2}', '{''x''=1.5, ''y''=NULL}', '{}', '{}', '{1=''x'', 2=NULL}', '{1.0=''a'', 2.5=''b''}', 'MAP(DECIMAL(20,1), VARCHAR)')`

#### Scenario: Maps from columns
- **WHEN** `SELECT n, map(['n'], [n]) AS m FROM 'testdata/maps.parquet' WHERE n < 3 ORDER BY n` is executed
- **THEN** the rows are `(1, '{''n''=1}')` and `(2, '{''n''=2}')` in that order

#### Scenario: NULL arguments
- **WHEN** `SELECT map(NULL, [1]) IS NULL AS a, map(['a'], NULL) IS NULL AS b, map_from_entries(NULL) IS NULL AS c` is executed
- **THEN** the row is `(true, true, true)`

#### Scenario: Broken key rules
- **WHEN** each of `SELECT MAP {NULL: 1}`, `SELECT map(['a', NULL], [1, 2])`, `SELECT MAP {'a': 1, 'a': 2}`, `SELECT map(['a'], [1, 2])` and `SELECT map_from_entries([{'k': NULL, 'v': 1}])` is executed
- **THEN** each fails with category `execution`

#### Scenario: Wrong arguments
- **WHEN** `SELECT map([1], 'x')`, `SELECT map_from_entries([1])` and `SELECT map(['a'])` are executed
- **THEN** the first two fail with category `type` and the third with category `binding`

#### Scenario: map as a name
- **WHEN** `SELECT map FROM (VALUES (7)) AS t(map)` is executed
- **THEN** the result is the single row `(7)`

### Requirement: Map lookup and functions
The system SHALL return, for `m[k]` and `map_extract_value(m, k)`, the
value of the entry of `m` whose key equals `k`, NULL when there is none,
when `m` is NULL or when `k` is NULL, as DuckDB 2.0.1 does (tested); `k`
SHALL be compared with the keys as `=` compares them (a quoted literal
adapts to the key type; types that do not combine fail with category
`type`). The system SHALL provide `map_keys(m)` and `map_values(m)`, the
keys and the values as lists in entry order; `map_entries(m)`, the
entries as a list of `STRUCT(key K, value V)`; `map_contains(m, k)`,
whether a key equals `k` (NULL when `m` or `k` is NULL); and
`cardinality(m)`, the number of entries (`BIGINT`). Each returns NULL for
a NULL map. Other arguments than a map SHALL fail with category `type`.

#### Scenario: Lookups and functions
- **WHEN** `SELECT n, m['a'] AS a, map_extract_value(i, 2) AS b, m['zz'] AS c, map_keys(m) AS k, map_values(m) AS v, cardinality(m) AS e, map_contains(i, -1) AS d FROM 'testdata/maps.parquet' ORDER BY n` is executed
- **THEN** the rows are `(1, 1, NULL, NULL, '[''a'', ''b'']', '[1, NULL]', 2, false)`, `(2, NULL, NULL, NULL, NULL, NULL, NULL, false)`, `(3, NULL, 'y', NULL, '[]', '[]', 0, true)`, `(4, NULL, NULL, NULL, '[''c'']', '[3]', 1, NULL)` in that order

#### Scenario: Entries and NULL keys
- **WHEN** `SELECT map_entries(MAP {'a': 1}) AS e, typeof(map_entries(MAP {'a': 1})) AS t, (MAP {'a': 1})[NULL] AS u, map_contains(MAP {'a': 1}, NULL) AS w` is executed
- **THEN** the row is `('[{''key'': ''a'', ''value'': 1}]', 'STRUCT(key VARCHAR, value BIGINT)[]', NULL, NULL)`

#### Scenario: Key types
- **WHEN** `SELECT (MAP {1: 'x'})['1'] AS a, (MAP {1: 'x'})[1.0] AS b` and `SELECT (MAP {'a': 1})[1]` are executed
- **THEN** the first returns `('x', 'x')`; the second fails with category `type`

### Requirement: Map text
The text of a map value SHALL be `{`, its entries as `key=value`
separated by `, `, then `}`, the key and the value written as elements in
"List text" (`NULL`, numbers, booleans, lists, structs and maps as their
text, every other value as a quoted SQL string). DuckDB 2.0.1 writes the
same form with strings unquoted (`{a=1}`, tested).

#### Scenario: Maps as text
- **WHEN** `SELECT CAST(MAP {'a': [1, NULL], 'it''s': NULL} AS VARCHAR) AS t, CAST(MAP {DATE '2024-01-15': {'x': 'y'}} AS VARCHAR) AS u, CAST(map() AS VARCHAR) AS v` is executed
- **THEN** the row is `('{''a''=[1, NULL], ''it''''s''=NULL}', '{''2024-01-15''={''x'': ''y''}}', '{}')`

### Requirement: Map type names and casts
`MAP(K, V)` SHALL name a map type wherever a type name is accepted
(`CAST`, `::`, column types of `CREATE TABLE`), `[]` after it naming a
list of maps. `CAST` SHALL convert: a map to another map type, key by key
and value by value, failing as their conversion fails and, when
converted keys become equal, with category `execution` and a message
containing `unique`; `VARCHAR` text to a map type; a map to `VARCHAR`
(see "Map text"); NULL to any map type. Other conversions to or from map
types SHALL fail with category `type`.

Map text SHALL be read as "Map text" writes it: `{`, entries `key=value`
separated by `,`, `}`, blanks ignored; keys and values as elements of
list text (`NULL`, a quoted string, a list, a struct, a map, or unquoted
text up to the next `=`, `,` or `}`). Text not of this form, or a key or
value that does not convert, SHALL fail with category `type`; a `NULL`
key or a repeated key with category `execution`, as in "Map
construction".

#### Scenario: Casts between map types
- **WHEN** `SELECT CAST(MAP {'a': 1} AS MAP(VARCHAR, DOUBLE)) AS a, typeof(CAST(NULL AS MAP(INTEGER, VARCHAR[]))) AS b, CAST(MAP {1: 'x'} AS MAP(VARCHAR, VARCHAR)) AS c` is executed
- **THEN** the row is `('{''a''=1.0}', 'MAP(INTEGER, VARCHAR[])', '{''1''=''x''}')`

#### Scenario: Text to maps
- **WHEN** `SELECT CAST('{a=1, ''b c''=NULL}' AS MAP(VARCHAR, INTEGER)) AS a, CAST('{}' AS MAP(INTEGER, INTEGER)) AS b, CAST('{1=[1, 2]}' AS MAP(INTEGER, INTEGER[])) AS c` is executed
- **THEN** the row is `('{''a''=1, ''b c''=NULL}', '{}', '{1=[1, 2]}')`

#### Scenario: Conversions that fail
- **WHEN** `SELECT CAST(MAP {1.4: 'a', 1.2: 'b'} AS MAP(INTEGER, VARCHAR))`, `SELECT CAST('{a=1, a=2}' AS MAP(VARCHAR, INTEGER))`, `SELECT CAST('{NULL=1}' AS MAP(VARCHAR, INTEGER))`, `SELECT CAST('{a=x}' AS MAP(VARCHAR, INTEGER))`, `SELECT CAST('{a=1' AS MAP(VARCHAR, INTEGER))`, `SELECT CAST(MAP {'a': 1} AS INTEGER)` and `SELECT CAST([1] AS MAP(INTEGER, INTEGER))` are executed
- **THEN** the first three fail with category `execution` and the others with category `type`

#### Scenario: Round trip through text
- **WHEN** `SELECT CAST(CAST(i AS VARCHAR) AS MAP(BIGINT, VARCHAR)) = i AS same FROM 'testdata/maps.parquet' WHERE n = 3` is executed
- **THEN** the result is the single row `(true)`

### Requirement: Map comparison and ordering
Two map types SHALL combine (common type, comparisons, `CASE`,
`coalesce`, `VALUES` columns, `UNION`, list elements) when their key
types combine and their value types combine; the result is the map of
the common types. A quoted literal next to a map SHALL be read as map
text. Maps SHALL compare (`=`, `<>`, `<`, `<=`, `>`, `>=`, `IN`,
`BETWEEN`) as lists of their entries in insertion order, each entry by
key, then value (NULL values equal to each other and greater than every
value), so two maps with the same entries in another order are not equal,
as in DuckDB 2.0.1 (tested); PostgreSQL has no map type (its `hstore`
compares as a set, from documentation). A comparison with a NULL map
SHALL be NULL. The same order SHALL hold for `ORDER BY`, and the same
equality for `GROUP BY`, `DISTINCT`, set operations, join keys,
`PARTITION BY` and `min`/`max`. Map types that do not combine, and a map
compared with a list, SHALL fail with category `type`.

#### Scenario: Comparing maps
- **WHEN** `SELECT MAP {'a': 1} = MAP {'a': 1.0} AS a, MAP {'a': 1, 'b': 2} = MAP {'b': 2, 'a': 1} AS b, MAP {'a': 1} < MAP {'b': 1} AS c, MAP {'a': 1} < MAP {'a': 1, 'b': 0} AS d, MAP {} < MAP {'a': 1} AS e, CAST(NULL AS MAP(VARCHAR, INTEGER)) = MAP {'a': 1} AS f, MAP {'a': 1} IN (MAP {'a': 2}, MAP {'a': 1}) AS g, typeof(coalesce(MAP {'a': 1}, MAP {'b': 2.5})) AS h` is executed
- **THEN** the row is `(true, false, true, true, true, NULL, true, 'MAP(VARCHAR, DECIMAL(20,1))')`

#### Scenario: Ordering and grouping maps
- **WHEN** `SELECT m, count(*) AS c FROM (VALUES (MAP {'b': 1}), (MAP {'a': 2}), (NULL), (MAP {'a': 1, 'b': 0}), (MAP {'a': 2})) AS t(m) GROUP BY m ORDER BY m` is executed
- **THEN** the rows are `('{''a''=1, ''b''=0}', 1)`, `('{''a''=2}', 2)`, `('{''b''=1}', 1)`, `(NULL, 1)` in that order

#### Scenario: Maps that do not combine
- **WHEN** `SELECT MAP {'a': 1} = MAP {1: 1}` and `SELECT MAP {'a': 1} = ['a']` are executed
- **THEN** both fail with category `type`
