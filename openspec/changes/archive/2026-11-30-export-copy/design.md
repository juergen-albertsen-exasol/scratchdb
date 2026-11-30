## Context

DataFusion 56 already implements `COPY ... TO` (`LogicalPlan::Copy`, executed
by the file sinks of `datafusion-datasource-{parquet,csv,json}`), and scratchdb
passes it through today. Probing it through the CLI (2026-11-30) showed:

| Probe | DataFusion today |
|---|---|
| `TO 'x.parquet'` / `.csv` / `.json` | works, format from extension, returns `count` (`UInt64`) |
| `COPY t TO ...` | works for tables |
| empty result | valid empty file; CSV gets the header line |
| existing target | silently overwritten |
| `TO 'x.csv' STORED AS PARQUET` | Parquet written into `x.csv` |
| `TO 'dir/'` | directory with randomly named part files |
| missing parent directory | created |
| failing query (`1/0`) | partial file left behind |
| `(FORMAT csv, OVERWRITE)` | syntax error; DataFusion wants `STORED AS csv OPTIONS ('format.has_header' 'false')` |
| `PARTITIONED BY (a)` | writes `a=1/…`, then fails |
| JSON NULL | key omitted from the row object |

The writers are sound; the surface is not. Decisions taken in exploration
(formerly in `ROADMAP.md`): wrap DataFusion's COPY rather than replace it or
expose its syntax; single-file output only; options `FORMAT`, `OVERWRITE`,
`HEADER`, `DELIMITER`; return `count`; any local path for now; no parent
directory creation.

## Goals / Non-Goals

**Goals:**
- The `data-export` spec: DuckDB/PostgreSQL-style `COPY ... TO` with the four
  options, overwrite protection, atomic writes, clear errors.
- Reuse DataFusion's plan and writers; scratchdb owns parsing, validation and
  file placement.

**Non-Goals:**
- Directory or partitioned output, object storage, writer tuning options,
  `COPY FROM`, path restrictions (see proposal).

## Decisions

### D1. Intercept `COPY` before DataFusion parses it

`Session::execute_statement` already routes `DESCRIBE` by its tokens. A
statement whose first significant token is the word `COPY` goes to a new
`copy.rs`, never to DataFusion's parser. `copy.rs` parses with the tokens from
`sql::significant_tokens`:

```
COPY  <name>[.<name>[.<name>]]  TO  '<path>'  [ [WITH] ( <opt> [, <opt>]* ) ]
COPY  ( <query> )               TO  '<path>'  [ [WITH] ( <opt> [, <opt>]* ) ]
<opt> := FORMAT <word|'string'> | OVERWRITE [<bool>] | HEADER [<bool>] | DELIMITER '<string>'
```

The query is the text between the balanced outer parentheses, taken from the
original SQL by token positions (re-joined token text would lose the original
spelling that `naming.rs` uses for column names). Anything else after the path,
including `STORED AS`, `PARTITIONED BY` and `OPTIONS`, is a `syntax` error
("unexpected ... after COPY target"). Option-level problems are `binding`
errors, matching how unknown settings are reported.

*Alternatives:* (a) let DataFusion parse and rewrite its `CopyToStatement` AST:
rejected, DataFusion's parser cannot parse the `(FORMAT csv, OVERWRITE)` form at
all. (b) Expose DataFusion's syntax and only add checks: rejected in
exploration, the syntax is DataFusion-specific and unfamiliar to agents.
(c) A custom writer: rejected, DataFusion's writers already work.

### D2. Plan the source with the normal pipeline, then wrap it in `CopyTo`

The source becomes a query: `SELECT * FROM <name>` for a table or view, the
query text otherwise. It runs through the same steps as any query (`naming.rs`
column names, `info_schema.rs` rewrite, `statement_to_plan`), so file column
names equal result column names. `copy.rs` then builds
`LogicalPlanBuilder::copy_to(input, temp_url, file_type, options, vec![])` with
the file type from `format_as_file_type` over the format's factory; `HEADER`
and `DELIMITER` become `CsvOptions::has_header` and `CsvOptions::delimiter`.

The plan executes through `SessionContext::execute_logical_plan`; the returned
`count` batch is passed through unchanged (`UInt64`, shown as
`BIGINT UNSIGNED`, identical to `INSERT`). The file keeps the result's nullability: a column of literals is written as
non-nullable, as `DESCRIBE` of the query result reports it.

### D3. Format and target checks happen before execution

In order, all before the query runs:
1. Path ends in `/` → `binding` ("COPY target must be a file").
2. Format: `FORMAT` if given, else extension (case-insensitive: `parquet`, `csv`,
   `json`/`jsonl`/`ndjson`). Recognized extension contradicting `FORMAT` →
   `binding`. Neither → `binding` naming `FORMAT`.
3. `HEADER`/`DELIMITER` on non-CSV, delimiter not one character → `binding`.
4. Parent directory (`Path::parent`, empty means `.`) not an existing directory
   → `io` ("directory '<p>' does not exist").
5. Target is a directory → `io`. Target exists and not `OVERWRITE` → `io`
   ("'<path>' already exists").

Errors from planning the source (unknown table) come after these checks; that is
fine because nothing has been written yet.

### D4. Atomic write: temporary file plus rename

The plan writes to a temporary file in the target's directory, named
`.<file name>.scratchdb-<pid>-<counter>.<format>`. The leading dot hides it
from directory listings. The copy plan sets DataFusion's `single_file_output`
sink option to `true`, so the URL is always written as one file, whatever its
extension (by default DataFusion decides file vs directory by extension). The
same directory means `std::fs::rename` is atomic on POSIX file systems and
replaces an existing target on overwrite. On any error (planning, execution,
rename) the temporary file is removed and the error returned.

Without `OVERWRITE`, the existence check in D3 races with a concurrent writer
creating the target in between. Before renaming, `copy.rs` checks again and
fails with `already exists` if the target appeared; the remaining window is
between that check and `rename`. Closing it needs `renameat2(RENAME_NOREPLACE)`
or a hard-link trick that is not portable; with one local process and no
concurrent writers to the same path expected before step 5, the window is
accepted and recorded here.

*Alternative:* write directly and delete on failure. Rejected: readers could
observe a partial file, and an overwritten target would be lost on failure.

### D5. JSON NULLs are omitted

DataFusion's JSON sink uses arrow-json's default (`explicit_nulls = false`) and
does not expose the setting. The spec therefore states that a NULL leaves the
key out. Readers of newline-delimited JSON (DataFusion, DuckDB, pandas) read a
missing key as NULL. Writing explicit `null` would need our own JSON writer;
not worth it now. It could come later as an option; changing the default would
be observable, which is why the omission is specified rather than left open.

### D6. Testing

- SQL logic tests in `tests/slt/data-export/` for everything checkable by
  reading results back through SQL (Parquet round trips, `count`, errors).
  Each file turns on sqllogictest's substitution (`control substitution on`);
  the spec's `D` is `$__TEST_DIR__` (note the `$`), a temporary directory per
  file that the runner creates and removes. The runner itself needs no change.
- Rust integration tests in `crates/core/tests/copy.rs` for what SQL cannot
  observe: exact CSV/JSON file contents, directory listings ("no file", "no
  temporary files", "D is empty"), missing-parent and directory targets (SQL
  cannot create directories). They use the `tempfile` crate as a new
  dev-dependency (MIT/Apache-2.0, maintained, already in the tree through
  sqllogictest).

## Risks / Trade-offs

- [DataFusion's sink behavior changes on upgrade, e.g. extension handling or
  JSON nulls] → the SQL logic and Rust tests pin file contents; upgrades are their
  own change (AGENTS.md).
- [Rename race without `OVERWRITE`, D4] → accepted until concurrent writers
  exist; revisit with step 5 or 6.
- [Any path is writable] → only the local CLI exists today; step 3 decides
  file access over the Postgres wire protocol (open question in `ROADMAP.md`).
- [Large exports are buffered?] → no: DataFusion's sinks stream batches to the
  file; memory stays bounded by the query plan.
