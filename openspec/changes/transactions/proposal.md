## Why

Since step 8.1 every statement commits on its own. Loading data in several
steps, replacing a table together with the views over it, or trying out
changes and discarding them all need several statements to take effect
together or not at all. Step 8.3 brings real transactions in memory
(decided 2026-12-02), before persistence (step 10.2) makes their commits
durable and DML (step 10.3) adds `UPDATE`/`DELETE` conflicts. It also
makes the database safe for several sessions on several threads, which
the server (step 16) and the memory limit (step 14) need.

## What Changes

- `BEGIN [TRANSACTION | WORK]`, `START TRANSACTION`, `COMMIT [TRANSACTION |
  WORK]`, `END [TRANSACTION | WORK]`, `ROLLBACK [TRANSACTION | WORK]` and
  `ABORT [TRANSACTION | WORK]`. Each returns no columns and no rows. Outside
  a transaction every statement is a transaction of its own (autocommit),
  as today.
- **Snapshot isolation:** a transaction reads every table, view and schema
  as it was when the transaction began, plus its own changes. Its changes
  become visible to other sessions at `COMMIT`, all at once, and
  `ROLLBACK` discards them.
- **Inserts never conflict with each other** (decided 2026-12-06). Only
  when two transactions insert the same `PRIMARY KEY`/`UNIQUE` value does
  the second fail, with category `constraint`: at `COMMIT` if the first had
  not committed when the second inserted, otherwise at the `INSERT`, as
  today.
- **DDL is transactional** (decided 2026-12-06): `CREATE`/`DROP` of tables,
  views and schemas, and `CREATE TABLE ... AS`, inside a transaction are
  invisible to others until `COMMIT` and undone by `ROLLBACK`.
- **New error category `conflict`** (decided 2026-12-06): conflicts other
  than a duplicate key fail the second `COMMIT` with it, meaning "retry the
  transaction". Examples are two transactions creating the same name, or
  one changing a table, view or schema that another dropped or replaced.
  The transaction is rolled back.
- **A failed statement undoes only itself** (decided 2026-12-06); the
  transaction stays open and usable.
- **`BEGIN` inside a transaction, and `COMMIT`/`ROLLBACK` without one**,
  fail with category `execution` and leave the state unchanged (decided
  2026-12-06).
- **Clock functions** (`now()`, `current_timestamp`, `localtimestamp`,
  `current_date`) return the transaction's start (decided 2026-12-06).
  Outside a transaction that is still the statement's start.
- A session that ends with a transaction open rolls it back. In the CLI
  that happens when a `-c` script, standard input or the interactive shell
  ends.
- Transaction options (`ISOLATION LEVEL`, `READ ONLY`, `READ WRITE`,
  `DEFERRABLE`) and savepoints (`SAVEPOINT`, `RELEASE`, `ROLLBACK TO`) fail
  with category `binding` and a message containing `transaction`, as the
  reference specifies.
- `SET`/`RESET` and `LOAD` are not part of transactions: they take effect
  at once and `ROLLBACK` keeps them (DuckDB keeps `SET` too; PostgreSQL
  rolls `SET` back). Settings are per session, and extensions are
  process-wide.
- **Sessions on several threads:** one database may be used by sessions on
  different threads. Statements run one at a time per database (a lock
  around each statement), and transactions interleave between statements.
- SQL logic tests get **named sessions**: a `session <name>` line before a
  record runs it in that session of the file's database, as decided for
  the testing row in `ROADMAP.md`. Multi-session scenarios such as "Insert
  during a scan" use it.
  A threaded unit test covers "Concurrent inserts lose nothing".

**BREAKING:** none for behavior that existed. `BEGIN`, `COMMIT` and
`ROLLBACK` were syntax errors until now. The reference's "transaction
statements are no-ops" is not taken over.

SQL surface: the transaction statements above. No functions, settings or
system tables; whether a session has an open transaction becomes visible
through SQL with step 12's introspection.

## Capabilities

### New Capabilities
- `transactions`: transaction statements, snapshot isolation, commit and
  rollback, conflicts (duplicate keys, the `conflict` category),
  transactional DDL, failed statements in a transaction, wrong-state
  errors, rollback at session end, rejected options and savepoints, and
  concurrent sessions.

### Modified Capabilities
- `query-execution`: "Categorized errors" adds `conflict`; "Clock
  functions" uses the transaction's start.
- `table-storage`: "Snapshot reads" covers transactions and takes over the
  reference scenarios "Insert during a scan" and "Concurrent inserts lose
  nothing"; the Purpose no longer lists transactions as missing.
- `catalog`: "Shared database" makes changes visible to other sessions at
  commit.

## Non-Goals

- Durability: commits live in memory until step 10.2.
- `UPDATE`, `DELETE`, `MERGE` and their conflicts (step 10.3).
- Savepoints, isolation levels other than snapshot isolation, read-only
  transactions.
- Statements running in parallel within one database: one statement runs
  at a time (parallel execution is step 13; finer locking comes with the
  server, step 16, if it is needed).
- Flight SQL transactions (step 16; the reference keeps them
  `UNIMPLEMENTED`).
- Waiting on locks: a conflict fails, it never blocks.

## Impact

- `src/sql/`: parser and AST for the transaction statements and the
  rejected options.
- `src/exec/catalog.zig`, `src/exec/table.zig`, `src/exec/insert.zig`: an
  immutable, reference-counted catalog snapshot published per commit;
  per-transaction changes on top of it; key checks against committed and
  private keys; validation at commit.
- `src/session/`: transaction state per `Session`, a new `Session.deinit`
  (it rolls back), a database lock around each statement, the clock taken
  from the transaction, and the new category `conflict` in
  `types.Category`.
- `src/cli/`: `Session.deinit` at the end of a script or the shell.
- `src/slt/`: named sessions in records; the `transactions` label becomes
  supported. `tests/slt/query-execution/transaction_statements.slt` moves
  to `tests/slt/transactions/` and is rewritten.
- Docs: `AGENTS.md` (capability list, engine notes, label list),
  `ARCHITECTURE.md` (memory and lifetimes, how a statement runs),
  `openspec/config.yaml` (capability names), `ROADMAP.md`.
- No new dependencies.
