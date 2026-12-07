## Context

A `Database` has one catalog, `scratchdb` (`exec/catalog.zig`,
`catalog_name`). The pieces involved:
- `Database` holds the catalog's committed snapshot (`current`), the
  next identity (`next_id`), and optionally a data directory
  (`storage.Directory`: lock, write-ahead log, checkpoints).
- A `Transaction` holds `base` and `work` snapshots of that one catalog.
- Statements resolve names through `Held.find`, which takes the binder's
  `ObjectName`. `Snapshot.resolve` refuses any catalog name but
  `scratchdb`.
- The binder compares a column reference's catalog with `scratchdb`
  (`qualifierMatches`), and binds a view's query in the reading
  statement's environment.

The parser rejects `ATTACH` as "not supported yet" (`later_statements`).

## Goals / Non-Goals

**Goals:**
- Several data directories in one database, each a catalog with its own
  durability (log, checkpoints, lock).
- Every statement that names tables and views works across catalogs, and
  so do queries that join them.
- Transactions keep snapshot isolation across catalogs.

**Non-Goals:** see the proposal (listing catalogs comes with step 12;
no `USE`, no in-memory or read-only attach, no extension catalogs, no
remembered attachments, no writes to two catalogs in one transaction).

## Decisions

### D1. Syntax

```
ATTACH [DATABASE] [IF NOT EXISTS] '<dir>' [AS name]
DETACH [DATABASE] [IF EXISTS] name
CHECKPOINT [name]
```

The path is a string literal; the name is an identifier. Without `AS`,
the name is the last component of the path, with trailing slashes
ignored. `DATABASE`, `IF NOT EXISTS` and `IF EXISTS` are DuckDB's
spelling (tested with DuckDB 2.0.1). SQLite writes `ATTACH [DATABASE]
'file' AS name` and `DETACH [DATABASE] name` (from documentation).
PostgreSQL has no `ATTACH`; it reaches other databases through foreign
data wrappers.

`ATTACH`, `DETACH` and `CHECKPOINT` are statements' first words only, so
`attach` and `detach` stay names elsewhere.

### D2. Shared by the database, not remembered

An attached catalog belongs to the `Database`, so every session sees it,
as with DuckDB (one instance, many connections). In SQLite an attached
database belongs to its connection (from documentation). Per-session
attachments would not fit the lock: two sessions in one process could
not both lock the same directory. Attachments are not remembered: after
a restart, `ATTACH` runs again, as in DuckDB and SQLite.

Rejected:
- Per session: the lock conflict above, and a server's sessions would
  need it repeated.
- Remembered in the main catalog file: a moved or deleted directory
  would make every opening fail or warn.

### D3. Opening and errors

`ATTACH` opens the directory as `--data-dir` does
(`storage.Directory.open`): created if missing, a non-empty directory
that is not a data directory refused, locked, checkpoint loaded, log
replayed. Every failure there keeps its category (`io`).

Before that, the name is checked:
- `scratchdb`, or the name of an attached catalog (case-insensitive),
  fails with `binding`: `catalog "x" already exists`. `IF NOT EXISTS`
  then does nothing.
- An empty name fails with `binding`.

The resolved path is then compared with the main directory and the
attached ones. A directory attached already fails with `io`: `"<path>"
is already attached as "x"`. The main directory fails with
`"<path>" is the database's data directory`. This replaces the lock's
generic message naming our own process id. DuckDB refuses attaching
one file twice (tested: "already attached by database").

`DETACH` of an unknown name fails with `binding`: `catalog "x" does not
exist`. `IF EXISTS` then does nothing. `DETACH scratchdb` fails with
`binding`: the main catalog cannot be detached (DuckDB refuses
`DETACH` of its default database too, tested).

### D4. Names

Every table or view name resolves to a catalog, a schema and a name:

| Written | Resolves to |
|---|---|
| `c.s.n` | catalog `c`, schema `s` |
| `x.n` | schema `x` of the default catalog if it has one; else catalog `x`, schema `public`; both: `binding`, `"x" is ambiguous: a schema and a catalog`, hinting `scratchdb.x.n` or `x.public.n` |
| `n` | the default catalog, schema `public` |

The default catalog is `scratchdb`, and the view's own catalog while a
view's query is bound. So a view keeps meaning the same tables wherever
it is read from, as in DuckDB (tested: `CREATE VIEW o.v AS SELECT a
FROM t` reads `o.t`).

A two-part name that reaches neither a schema nor a catalog keeps
today's error: `schema "x" does not exist`. DuckDB resolves `x.n` the
same way and calls the case of both ambiguous (tested). Column
references may carry the catalog (`o.public.t.a`). It must be the
catalog of the table reference without an alias, as the schema must
today.

Rejected: three-part names only for attached catalogs. That is simpler
but less friendly, and DuckDB users write `o.t`.

### D5. Catalogs in the session layer

`session/catalogs.zig` defines `Catalog`, reference counted:
- the name,
- the committed snapshot (`current`, made on first use),
- `next_id`,
- the data directory (always set for an attached catalog, optional for
  the main one),
- `detached`.

`Database.main` is the main catalog (`scratchdb`), and
`Database.attached` holds the others in attachment order. Commit,
checkpoint and close work per catalog. `Database.deinit` checkpoints and
closes all of them.

`Snapshot.resolve` no longer checks a catalog name. The session finds
the catalog first (D4), then resolves the schema in that catalog's
snapshot.

### D6. Transactions

A transaction holds one part per catalog it has used (`Part`: catalog,
`base`, `work`). The main catalog's part is made at `BEGIN`, as today.
An attached catalog's part is made at the catalog's first use in the
transaction, from its committed snapshot at that moment. DuckDB also
starts its per-database transactions on first use (from documentation).
Reads therefore see each catalog as of its first use.

Writing to a catalog when another part has changes fails with
`execution`: `a transaction can write to one catalog only: it has
written to "x" already`, hinting to commit first. The rule is DuckDB's
(tested: "a single transaction can only write to a single attached
database"). A single statement writes at most one catalog anyway
(`INSERT INTO o.t SELECT ... FROM t` writes `o`), so autocommit
statements never hit it.

A failed statement restores every part's `work` as it was at the
statement's start. Parts the statement added are reset to their base.

`COMMIT` commits the one changed part, as today, into its catalog. When
that catalog was detached meanwhile, the commit fails with `conflict`:
`catalog "x" was detached`. Reads of a detached catalog by a transaction
that already holds its part keep working on that snapshot. New lookups
of the name fail, since it no longer exists.

### D7. `ATTACH` and `DETACH` outside transactions

Like `SET` and `LOAD`, both act at once and are not undone by
`ROLLBACK`, which matches DuckDB (tested: `DETACH` inside a transaction
is not rolled back). `DETACH` checkpoints the catalog first; a failed
checkpoint loses nothing, as at close. It then closes the directory,
which releases its lock, removes the name, and drops the database's
reference. Transactions holding a part keep the catalog object until
they end.

### D8. Checkpoints

`CHECKPOINT` checkpoints the main catalog and every attached one, so one
statement persists everything. `CHECKPOINT name` checkpoints only that
catalog (unknown: `binding`). This deviates from DuckDB, where
`CHECKPOINT` without a name checkpoints only the default database
(from documentation). Ease of use is the reason: a user who types
`CHECKPOINT` expects everything written. Each directory has its own
automatic checkpoint after a commit that leaves its log at the
threshold.

### D9. Identities

Each catalog numbers its own schemas and tables (`Catalog.next_id`), as
each data directory did alone. Tables of different catalogs never meet
in one commit.

### D10. Messages

The hint "the only catalog is scratchdb" becomes "ATTACH adds catalogs".
A table's name in conflict and key messages stays without its catalog.

### D11. Tests

- `tests/slt/catalog/attach.slt` (with `$__TEST_DIR__` paths):
  - attach and three-part names; two-part names and their ambiguity;
  - views reading their own catalog;
  - writes in a transaction to two catalogs;
  - `DETACH`, `IF [NOT] EXISTS` and the errors;
  - the same directory twice, and the main data directory;
  - `CHECKPOINT name`;
  - data surviving `DETACH` and a new `ATTACH`, and surviving `restart`
    after attaching again.
- Session tests: a detached catalog's commit conflicts; sessions share
  attachments; close checkpoints attached directories; the lock is
  released at `DETACH`.
- Parser tests for the statements.

### D12. What implementation revealed

- Transaction parts are allocated one by one (`ArrayList(*Part)`). A
  statement's lookups add parts while earlier ones are in use (`CREATE
  TABLE o.t AS SELECT ... FROM t` binds its query after resolving `o`),
  so pointers into a growing list would dangle.
- `Snapshot.resolve` (catalog and schema) is gone. The session resolves
  the catalog (`resolveName`) and asks that catalog's snapshot for the
  schema.
- `CHECKPOINT now` used to be a syntax error and is now `CHECKPOINT` of
  a catalog named `now` (`binding`: does not exist). The
  `checkpoints.slt` record moved to `CHECKPOINT now later`.
- SQL logic tests need `control substitution on` for `$__TEST_DIR__`
  in SQL (only `load` lines substitute without it).

## Risks / Trade-offs

- **Reads per catalog as of first use**: a transaction that reads `o`
  late may see commits made after its `BEGIN`. DuckDB does the same.
  Taking every catalog's snapshot at `BEGIN` would be stricter, but
  would not cover catalogs attached after it.
- **No listing of catalogs yet**: until step 12, a user cannot ask which
  catalogs are attached.

## Migration Plan

None: no format change.

## Open Questions

None.
