## Context

This is step 8.3 of `ROADMAP.md`: transactions in memory with snapshot
isolation, on top of step 8.1's tables and step 8.2's schemas and views.
The code it builds on:

- **Tables.** `exec/table.zig`: a `Table` holds its definition, its key
  indexes (`Key.index`, a `hash.GroupTable` of every stored key) and
  `current`, a reference-counted, immutable `Version` (a list of
  reference-counted `Segment`s of up to `batch_size` rows). `Table.publish`
  makes a `Built` (private segments, the first possibly a copy of the
  table's partly filled last segment, `replaces_last`) the new version.
- **Inserts.** `exec/insert.zig`: `Insert.begin` records each index's
  count, `push` checks `NOT NULL` and keys (`findOrInsert` straight into
  the table's index) and copies rows, `commit` publishes, `abort` frees and
  `truncate`s the indexes.
- **Catalog.** `exec/catalog.zig`: one mutable `Catalog` of `Schema`s,
  each with `tables: ArrayList(*Table)` and `views: ArrayList(*View)`,
  owned by `Database.catalog`. DDL in `session.zig` (`createTable`,
  `createView`, `dropObject`, `createSchema`, `dropSchema`) changes it in
  place.
- **Statements.** `Session.execute` → `runStatement`: the binder finds
  tables through `Held.find`, which retains each table's current version
  until the statement ends. Statements of one database run one at a time
  because there is only one thread. Nothing is locked.
- **Clock.** `runStatement` reads the real clock once per statement into
  `binder.Env.now`.

Decided before proposing (2026-12-06, recorded in `ROADMAP.md`): inserts
never conflict except on a duplicate key; DDL is transactional; a failed
statement undoes only itself; a stray `BEGIN`/`COMMIT`/`ROLLBACK` is an
`execution` error; the clock is the transaction's start; other conflicts
get the new category `conflict`. Decided while proposing, as implementation
or test-tool choices (see the decisions below): one statement at a time
per database (D6), `SET`/`LOAD` outside transactions (D8), the snapshot
taken at `BEGIN` (D3), and the `session <name>` record prefix (D9).

## Goals / Non-Goals

**Goals:**
- Transactions with snapshot isolation over tables, views and schemas,
  with the same code path for autocommit and explicit transactions.
- Sessions of one database usable from several threads.
- Scans keep pushing segments without copying; autocommit inserts cost
  what they cost today.

**Non-Goals:**
- Durability (step 10.2), `UPDATE`/`DELETE` (step 10.3), savepoints,
  isolation levels, parallel statements in one database, waiting on locks,
  Flight SQL transactions.

## Decisions

### D1. The catalog becomes immutable snapshots

`exec/catalog.zig`'s mutable `Catalog` is replaced by `Snapshot`: an
immutable, reference-counted value of the whole catalog. A change never
modifies a snapshot. It builds a new one that shares everything it did not
change (copy-on-write, at the granularity of schemas and entries):

```
Snapshot { refs, schemas: []*Schema }
Schema   { refs, name, entries: []Entry }        // immutable once built
Entry    = .{ .table = TableEntry } | .{ .view = *View }
TableEntry { table: *Table, version: *Version }
```

- `Table` keeps its definition and its committed key indexes (D4), but
  loses `current`: the rows a snapshot sees are its `TableEntry.version`.
  `Table` becomes reference counted (`refs`), because several snapshots
  list it. It is destroyed, with its indexes, when the last one is
  released.
- `View` becomes reference counted too. It stays immutable.
- A `Schema` value is replaced as a whole when one of its entries changes
  (rows inserted give a new `version`; an object created, replaced or
  dropped). Since copy-on-write gives a changed schema a new pointer, a
  schema's identity across snapshots is a separate field, `Schema.id:
  u64`, assigned from `Database.next_id` at `CREATE SCHEMA` and carried
  into every later value of that schema. `Table` and `View` pointers are
  their own identities; a snapshot keeps them alive, so a pointer cannot
  be reused while a transaction compares against it.
- `Database.current: *Snapshot` is the latest committed snapshot.
  `Database.init` builds the first one with `public` (allocated lazily on
  first use, so `init` still allocates nothing, as today).

Copy cost: one changed entry copies its schema's entry slice and the
snapshot's schema slice, O(objects in the schema + schemas). Catalogs
hold tens or hundreds of objects, and a change happens at most once per
statement (D2), so this is negligible next to the statement. Lookups stay
linear scans with `std.ascii.eqlIgnoreCase`.

Alternatives: keep one mutable catalog and give every object a commit
timestamp with version chains, as MVCC databases do per row (much more
code, and every lookup has to filter by timestamp). Copy the whole catalog
per transaction (simple, but O(catalog) per autocommit statement; sharing
makes it O(schema)). A lock per table (would block readers, contradicting
snapshot reads).

### D2. A transaction: base, working snapshot, change log

```
Transaction {
    base: *Snapshot,      // Database.current at BEGIN, retained
    work: *Snapshot,      // base plus this transaction's changes, retained
    changes: ArrayList(Change),
    keys: ArrayList(PrivateKeys),   // D4
    now: i64,             // the clock at BEGIN (D7); memory: D10
}
Change = union(enum) {
    create_schema: { name },          drop_schema: { id },
    create: { schema_id, name, entry },   // table or view
    replace: { schema_id, name, old, entry },
    drop: { schema_id, name, old },
    insert: { schema_id, table: *Table, from_rows: u64 },
}
```

Every statement reads and writes `work`. `Held.find` resolves names in
`work` instead of the database's catalog. DDL builds a new `work` and
appends a `Change`. An `INSERT` publishes its rows into a new `work` (the
table entry's new version) and appends one `insert` change per statement
(merged with an earlier one on the same table). Statements run against
`work` exactly as they run against the catalog today, so the binder,
planner and executor do not change.

**Autocommit** is the same code: `Session.execute` without an open
transaction makes a transaction for the one statement and commits it at
the end. Because statements run one at a time (D6), `base` is still
`Database.current` at that commit. Validation (D5) has nothing to check,
and the commit takes `work` as the new current snapshot as it is. That is
the fast path: no rebase, no copying of rows.

**Failed statement** (spec "Failed statements in a transaction"): before
each statement the session records `work` (retained), `changes.items.len`
and the private key marks (D4). On failure it releases the newer `work`,
restores the recorded one, truncates `changes` and the private indexes,
and the transaction goes on. Because snapshots are immutable, restoring
one pointer undoes every effect of the statement.

**`ROLLBACK`** and session end release `base`, `work` and the private
indexes. Nothing was ever visible.

### D3. The snapshot is taken at BEGIN

`BEGIN` retains `Database.current` as `base`. PostgreSQL takes the
snapshot of a `REPEATABLE READ` transaction at its first statement (from
documentation). DuckDB starts the transaction at `BEGIN`. The decided wording
("a transaction sees the state at its start") and the clock at `BEGIN`
(D7) both point to `BEGIN`, and it is the simpler rule to explain.

### D4. Keys: committed indexes plus private keys

The committed index of each key stays on the `Table` (`Key.index`). It
holds the keys of the newest committed version, and grows only at commit,
under the database lock (D6). A transaction keeps, per (table, key) it
inserted into, a private `GroupTable` of its own new keys
(`PrivateKeys { table, key, index, mark }`).

- `INSERT` checks each row's key with `Key.index.find` (committed, no
  insert) and then `private.findOrInsert`. Found in either: the
  `constraint` error, with the message of today. The committed index is
  the newest one, not the snapshot's, so a key committed after `BEGIN`
  fails the `INSERT` (spec "Key committed before the insert"). That
  reveals only committed state, and PostgreSQL's unique checks behave the
  same way (from documentation).
- `COMMIT` checks every private key against the committed index again,
  which may have grown since the `INSERT`. Found: the `constraint` error
  ("duplicate key ..."), and the whole transaction is rolled back. If
  every key is free, they are added (`findOrInsert` + `commit`). If adding
  fails partway (out of memory), the indexes are truncated back to their
  marks.
- A table the transaction created or replaced is private until commit,
  so its rows go straight into that table's own index, as today.
- `GroupTable` already has `find`, `findOrInsert`, `commit` and
  `truncate`. The private index copies the key columns it hashes. Rows
  only live in segments, but a `GroupTable` stores its keys itself, so
  nothing new is needed.

Complexity: one extra hash probe per inserted row at `INSERT`, and one
per row at `COMMIT`.

### D5. Commit: validate against the current snapshot, then rebase

`COMMIT`, under the database lock:

1. **Fast path:** `base == Database.current`. Nothing committed in
   between, so `work` becomes current as it is.
2. **Validate** each change against `cur = Database.current`, comparing
   with `base` (spec "Conflicts"):
   - `create_schema name` / `create schema_id name`: the name must not
     exist in `cur` unless it existed with the same identity in `base`. A
     name created meanwhile is a `conflict`.
   - `insert table`, `replace old`, `drop old`: the entry under the name in
     `cur` must still be the same `*Table`/`*View` as in `base`. Dropped or
     replaced meanwhile is a `conflict`. For `replace`/`drop` of a table,
     its `version` must also be the one in `base`; otherwise rows were
     inserted meanwhile, which is a `conflict`.
   - every change in a schema: the schema must still exist in `cur` with
     the same `id`. Dropped meanwhile is a `conflict`.
   - `drop_schema id`: the schema in `cur` must have the same entries
     (identities and versions) as in `base`. Created or dropped objects
     meanwhile are a `conflict`.
   The message names the object and says `concurrent` (e.g. `table "t"
   was changed by a concurrent transaction`).
3. **Check private keys** (D4).
4. **Rebase:** replay the changes onto `cur` into a new snapshot. Creates,
   replaces and drops are applied by name. An `insert` makes a new version
   of the table in `cur`: `cur`'s segments, then this transaction's rows.
   Those rows are the rows of the table's version in `work` from
   `from_rows` on. If `cur`'s last segment is partly filled, it is copied
   and refilled, as `Insert.copy` does today, so a table does not
   fragment into small segments. At most `batch_size - 1` foreign rows are
   copied, plus this transaction's own rows (the same O(rows) as the
   original insert).
5. Publish: `Database.current = new`, and release the old one, `base` and
   `work`.

Validation is O(changes × schema size). A failure in steps 2–3 rolls the
transaction back and returns the error. The session is then outside a
transaction.

Alternative: rebase every statement onto the newest snapshot as it runs
(read committed). Rejected: decided as snapshot isolation.

### D6. One statement at a time per database

`Database.lock: std.Io.Mutex`, taken with `lockUncancelable(io)` for the
whole of `Session.execute` and `Session.deinit`. A transaction does not
hold the lock between statements, so sessions interleave statement by
statement. This makes everything under `Database` safe for threads at
once: the snapshots and their reference counts (plain integers stay
correct), the key indexes, the extension registry, the zone cache, the
interned list types, the Brotli dictionary and the type registry. Results
are returned after the lock is released. They own their memory in their
own arena, and the accounting allocator counts with atomics, so freeing a
`Result` on another thread is safe. This requires the backing allocator
to be thread-safe (`std.heap.smp_allocator`, or `DebugAllocator` with its
default `thread_safe`), which `Database.init` documents.

A long query blocks the other sessions until it ends. That is acceptable
before the server (step 16), and parallel execution (step 15) uses every
core within the statement anyway. Step 16 revisits finer locking (e.g.
binding under the lock and executing outside it on retained snapshots,
which D1 already makes possible) if the server's tests show the need.

Alternatives: a reader/writer lock (readers in parallel). Rejected for
now: the extension registry, zone cache and list interning would need
their own synchronization first, which is the step-16 question. Atomic
reference counts without any lock. Rejected: commit validation and the
key indexes need mutual exclusion anyway.

### D7. Clock

`Transaction.now` is read when the transaction begins: at `BEGIN`, or at
the start of an autocommit statement, which is the same instant
`runStatement` reads today. `binder.Env.now` takes it from the
transaction. The time zone is still read per statement from the session's
settings, so `SET TimeZone` inside a transaction changes `localtimestamp`
but not `now()`.

### D8. Not bound: transaction statements, `SET`, `LOAD`

The parser reads `BEGIN`, `START TRANSACTION`, `COMMIT`, `END`,
`ROLLBACK`, `ABORT` (each with optional `TRANSACTION`/`WORK`, `START`
only with `TRANSACTION`) into `ast.Transaction { kind: begin | commit |
rollback }`. A transaction option after `BEGIN`/`START TRANSACTION`, and
`SAVEPOINT`, `RELEASE`, `ROLLBACK TO`, parse into `ast.Transaction { kind
= .unsupported, what }`, which the session fails with `binding` ("...
transaction options are not supported: every transaction runs with
snapshot isolation"). It is a parse result rather than a syntax error, so
the category is the one the spec names. None of these words becomes
reserved. They start a statement only in the first position, and `end`
stays usable as a name elsewhere (`CASE ... END` is unaffected: the
statement parser looks only at the first token).

`SET`, `RESET`, `SHOW` and `LOAD` keep running outside the transaction
machinery, as today: settings are per session, extensions per process.

### D9. Named sessions in SQL logic tests

A `session <name>` line before a record (with the conditions, in any
order with them) runs the record in the session `<name>` of the file's
database. Records without it run in the session `default`. Sessions are
created on first use and all end when the file ends (a fresh database per
file, as today). `src/slt/parser.zig` stores the name in `Record.session`
(empty for `default`). `Engine.VTable.execute` takes the name.
`SessionEngine` (`src/slt.zig`) keeps a small list of named sessions, and
`reset` ends them all (`Session.deinit`) before the database. The fake
engine in `runner.zig` ignores the name. The `sqlite` dialect never sets
it. A record in a named session must run in the written order, which the
runner already guarantees.

Why a prefix line: our `statement error <regex>` carries the regex on the
header line, so DuckDB's trailing connection name (`statement ok con1`)
would be ambiguous there. A prefix line also reads like the existing
`onlyif` conditions. The testing decision in `ROADMAP.md` asked for
"records prefixed with a session name".

### D10. Memory and lifetimes

- Snapshots, schemas, entries, tables, views, versions and segments are
  allocated through the database's accounting allocator and reference
  counted (plain `u32`, under the lock). Releasing a snapshot releases its
  schemas. Releasing a schema releases its tables, views and versions.
- A `Transaction` is allocated from the database allocator when it
  begins. Its change log and private key indexes use that allocator and
  are freed at commit or rollback. Strings in `Change`s point into
  objects the snapshots keep alive (names of `Table`/`View`/`Schema`), so
  the log copies nothing.
- `Session` gets `transaction: ?*Transaction` and a `deinit` that rolls
  back an open transaction. Every interface calls it: the CLI (`run.zig`,
  `shell.zig`), the SLT engine and the unit tests. `Database.deinit`
  requires every session to have ended (asserted in debug builds through a
  session count), then releases `current`.
- `Held` keeps retaining the versions a statement binds, so a statement's
  plan never depends on how long `work` lives; it costs one count per
  table reference.

### D11. The new category

`types.Category` gets `conflict` between `constraint` and `resources`.
Every place that prints categories uses the tag name, so only the
switches over `Category` (if any outside `diagnostic.zig`) need a case.
Flight SQL (step 16) maps it to gRPC `ABORTED`, PostgreSQL's 40001
counterpart; that is recorded in the reference's error mapping when step
16 comes.

### D12. Tests

- SQL logic tests in `tests/slt/transactions/` (new directory, one file
  per requirement), using `session` prefixes for the multi-session
  scenarios. `tests/slt/query-execution/transaction_statements.slt` moves
  there (`git mv`) and is rewritten for the new behavior. The
  `transactions` label becomes supported and its `onlyif` lines go.
- Threaded unit tests in `src/session/session.zig`: "Concurrent inserts
  lose nothing" (10 threads × 100 single-row inserts) and "Concurrent
  transactions lose nothing" (8 threads × 50 transactions). They use
  `std.Thread.spawn` with one `Session` per thread over one `Database`
  backed by `std.testing.allocator` (thread-safe), and also check that
  nothing leaks.
- Unit tests for commit validation and rebase in `exec/catalog.zig`
  (every conflict rule, the fast path, segment refill on rebase).
- "Ending a session discards its transaction": unit test through the
  session API. "A CLI script without COMMIT": a CLI check in `build.zig`
  next to the existing ones.
- External suites: the SQLite sqllogictest corpus (`zig build conformance
  -- sqlite`) must not get worse. Its files use `BEGIN`/`COMMIT`/`ROLLBACK`
  in places (`skipif`/`onlyif` per engine), and known-failure counts may
  only go down. sqltest and TPC-DS (the "Step 8.3 or later" row) stay
  later: they need nothing from transactions.

## Risks / Trade-offs

- **One statement at a time** serializes sessions. A long query delays
  short ones. This is acceptable without a server, and D1 leaves the door
  open to running statements on retained snapshots outside the lock.
- **Rebase copies a partly filled segment** (up to 2,047 foreign rows) per
  table per commit, but only when another transaction committed into the
  same table in between. Autocommit never pays it.
- **Key checks against the newest committed index** show that a key was
  committed after the snapshot, which a pure snapshot reader would not
  see. This is intended, and is how PostgreSQL behaves.
- **Memory held by old snapshots:** a long-open transaction keeps every
  version it saw alive, plus every dropped table. The memory limit (step
  13) will count it, since it is in the accounting allocator.
- **More reference counting** on more object kinds. Leaks show up in the
  unit tests (`std.testing.allocator`) and in `Database.deinit` checks.

## Implementation notes

- **No change log (D2, D5).** `Transaction` holds `base`, `work`, the
  private key indexes and `now`; there is no `changes` list. Commit finds
  the changes by comparing `base` and `work` (`catalog.merge`): schemas by
  `id`, entries by name. An entry only in `work` was created, only in
  `base` dropped, a different object replaced, and the same table with
  another version had rows inserted (from `base`'s row count on). The
  conflict rules of D5 apply to that diff unchanged. Creating and
  dropping the same name within one transaction leaves no trace, and a
  drop followed by a create of the same name is a replace, which needs
  the same "unchanged meanwhile" check as a drop. This removes the log's
  bookkeeping (and its references to objects that later statements of
  the transaction may free); a failed statement still just restores one
  `work` pointer.
- **Private tables (D4).** A table the transaction created has
  `Table.committed = false` until the commit that publishes it; inserts
  into it go straight into its own key indexes. Commit marks every table
  of the published snapshot committed.
- **Keys taken back by the insert (D4).** `Insert` records each target
  index's size at `begin`, and `undoKeys` truncates them when the
  statement fails (also when the new working snapshot cannot be built),
  so the statement mark needs no key marks. Commit checks each private
  index against the committed one (`GroupTable.firstIn`) and adds it
  (`GroupTable.addAll`, chunk by chunk); a partial add is truncated back.
  Private keys of a table the transaction dropped again are ignored.
- **Rebase only when needed (D5).** In the merge, a table into which only
  this transaction inserted keeps the transaction's version; rows are
  copied (`table.rebase`) only when the current snapshot lists another
  version of the table than `base` did.
- **Messages.** A conflict: `table "t" was changed by a concurrent
  transaction` (also `view`, `schema`; a table outside `public` as
  `s.t`), hint "retry the transaction". `BEGIN` inside a transaction: `a
  transaction is already open`; `COMMIT`/`ROLLBACK` without one: `no
  transaction is open`. Rejected forms: `transaction options are not
  supported: every transaction runs with snapshot isolation`, and
  `SAVEPOINT` / `RELEASE SAVEPOINT` / `ROLLBACK TO SAVEPOINT is not
  supported: a transaction commits or rolls back as a whole`.
- **`END` stays reserved.** It was already a reserved word (it closes
  `CASE`, as in PostgreSQL), so task 2.1's `SELECT 1 AS end` was never
  valid; the tests use `"end"` and check that bare `end` is a syntax
  error. `BEGIN`, `COMMIT`, `ROLLBACK`, `ABORT`, `START`, `SAVEPOINT` and
  `RELEASE` are names everywhere but as a statement's first word.
- **The first snapshot** is made by the first statement that runs in a
  transaction, so tests comparing `bytesUsed` run one statement first.
- **"Shared database"** got an SLT file of its own
  (`tests/slt/catalog/shared_database.slt`), using named sessions, next to
  the unit test.
