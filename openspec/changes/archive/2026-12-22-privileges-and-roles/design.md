## Context

Step 18.2 of `ROADMAP.md`. Step 18.1 gave a database users (a
`storage.saved.Saved` map of name → PHC string in the main data directory
or in memory) and a session its user (`Session.user`, null for the local
CLI); every user may do everything. Thirteen decisions of 2026-12-22 (put
to the owner as one list and all taken as recommended) fix the behavior;
they are D1 to D13 below with their comparisons. D14 onwards are the
agent's implementation choices. Neither DuckDB 2.0.1 nor SQLite has
privileges (tested: both reject `GRANT` with a syntax error); the other
comparisons are from documentation.

## Goals / Non-Goals

**Goals:** privileges, owners, roles and admins checked when statements
are bound; views with their owner's rights; listings that show only what a
user may use; everything kept with the data directory.

**Non-Goals:** see the proposal (column privileges, `WITH GRANT OPTION`,
`SET ROLE`, owner transfer, default privileges, file policy of step 18.3).

## Decisions

### D1. The privileges (decision 1)

`SELECT`, `INSERT`, `UPDATE`, `DELETE` on tables, `SELECT` on views,
`CREATE` on schemas and catalogs, `ALL [PRIVILEGES]`. `MERGE` and upserts
need the privileges of the actions they contain. PostgreSQL also has
`TRUNCATE`, `REFERENCES`, `TRIGGER`, `USAGE`, `CONNECT`, `TEMPORARY` and
column privileges; MySQL and ClickHouse have many more (`DROP`, `ALTER`,
`SHOW`, ...); Snowflake has `OWNERSHIP` as a privilege. Rejected: column
privileges (later, if asked for); `DROP`/`ALTER` privileges (ownership
covers them).

Which writes need `SELECT` follows PostgreSQL, which requires `SELECT` on
the columns a statement reads: `UPDATE` needs it unless it has no `WHERE`,
no `FROM` and only constant values (a bound value whose expression is a
`constant` after folding, or `DEFAULT`); `DELETE` needs it with `WHERE` or
`USING`; upserts with `DO UPDATE` and `MERGE` always (their `ON`/conflict
target reads the table). PostgreSQL checks per column; we check per
table, which refuses a few statements PostgreSQL allows (`UPDATE t SET a
= b` with `SELECT` on `b` only), acceptable without column privileges.

### D2. Grants cover what is inside (decision 2)

A privilege on a catalog or schema covers everything in it, now and
later: a check looks at the object, its schema and its catalog. MySQL
(`GRANT SELECT ON db.*`), ClickHouse (`db.*`) and Snowflake (`GRANT ...
ON FUTURE TABLES IN SCHEMA`) do this; PostgreSQL's `GRANT ... ON ALL
TABLES IN SCHEMA` is a one-time expansion, later tables need `ALTER
DEFAULT PRIVILEGES`, and every use needs `USAGE` on the schema. A
deviation from PostgreSQL for ease of use, recorded in the spec. Rejected:
PostgreSQL's model (its two extra steps are a frequent source of "permission
denied" surprises).

### D3. Owners (decision 3)

The creator owns a schema, table or view; the owner (and the owner of its
schema) has every privilege on it, drops and replaces it, and grants on
it. Objects created by a session without a user (the local CLI) or before
this change have no owner. `DROP USER` of an owner is refused, naming one
object; owner transfer (`ALTER ... OWNER TO`, `REASSIGN OWNED`) is left
for later. PostgreSQL: owners as here (it refuses `DROP ROLE` while the
role owns objects, "role cannot be dropped because some objects depend on
it"), but a schema's owner does not read the tables of others in it;
Snowflake: `OWNERSHIP` granted to roles; MySQL and ClickHouse have no
owners. Giving a schema's owner everything in it keeps the hierarchy of
D2 simple: whoever controls a schema controls its contents. Rejected:
admins-only management (every table would need an admin).

### D4. Who grants (decision 4)

Admins, owners of the object and owners of its schema; grants on a
catalog only admins. No `WITH GRANT OPTION` (PostgreSQL, MySQL, Snowflake
have it; it can be added without changing these rules).

### D5. The admin attribute (decision 5)

`ADMIN`/`NOADMIN` as options of `CREATE USER` and `ALTER USER`, with
`SUPERUSER`/`NOSUPERUSER` as aliases (PostgreSQL's words; ClickHouse's
nearest is `access_management`). Options come in any order after an
optional `WITH`, as PostgreSQL's role options. Rejected: a built-in role
`admin` (a role that cannot be dropped and grants what no privilege
names).

### D6. Admin-only statements (decision 6)

User and role management (except a user's own password), role
memberships, catalog grants, `SET GLOBAL`/`RESET GLOBAL`, `LOAD`,
`ATTACH`, `DETACH`, `CHECKPOINT`. The check runs before the statement
touches anything (no file is opened, no name resolved), so a refusal does
not tell whether `ATTACH 'x'` would have found a directory. PostgreSQL
needs a superuser for `ALTER SYSTEM`, `LOAD` and most file functions;
ClickHouse grants `SYSTEM`, `ACCESS MANAGEMENT` and file access
separately. `SET` of a session setting stays allowed.

### D7. Existing users become admins (decision 7)

A data directory written by step 18.1 has users and no access state. At
opening (`Database.openDirectory`), when the main directory has users and
its access store lacks the key `format`, every user is made an admin and
`format` is written, in one log record: once, durably. Users created
afterwards are not admins. Rejected: only `scratchdb` stays an admin
(users who managed the server could no longer).

### D8. Roles (decision 8; users and roles two kinds, decided earlier)

`CREATE ROLE`, `DROP ROLE`, `GRANT role TO`, `REVOKE role FROM`, roles in
roles; every granted role applies always (PostgreSQL's `INHERIT`, the
default; no `SET ROLE`). `PUBLIC` is everyone (PostgreSQL, the SQL
standard). Users and roles share one namespace of names, as in
PostgreSQL, Snowflake and ClickHouse, so a grantee name is never
ambiguous. A cycle is refused (PostgreSQL: "role ... is a member of role
...").

### D9. Errors and visibility (decision 9)

New category `permission`, Flight SQL `PERMISSION_DENIED` (gRPC 7). The
message names the object as written: `permission denied for table "t"`,
as PostgreSQL's "permission denied for table t" (it names objects that
exist); MySQL and Snowflake answer as if the object did not exist. The
listings show only what the user may use, as PostgreSQL's
`information_schema` (its `pg_catalog` shows everything). Rejected: hiding
existence (it makes "why can't I see it" hard to answer, and names are no
secret worth protecting here).

### D10. Views with their owner's rights (decision 10)

The reader needs `SELECT` on the view; the view's query is bound with its
owner's rights (an admin's without an owner). PostgreSQL's default
(`security_invoker` off), MySQL's `SQL SECURITY DEFINER` default and
Snowflake's views do the same. Rejected: invoker rights (a view could not
expose part of a table).

### D11. Files need an admin until 18.3 (decision 11)

Parquet paths and `read_parquet` in `FROM`, and `COPY ... TO`, need an
admin, checked with the acting rights, so a view an admin created over a
file can be granted (D10). Rejected: allowing files until 18.3 (the server
process's files would be readable by everyone who signs in).

### D12. Where grants live (decision 12)

Grants and owners of objects are kept with the catalog the objects are in;
roles, memberships and admin attributes with the users (the main
directory). `DROP` removes an object's grants when it commits; `CREATE OR
REPLACE` keeps them (PostgreSQL keeps a view's privileges on `CREATE OR
REPLACE VIEW`). `GRANT`, `REVOKE` and role statements run outside
transactions, as the user statements (PostgreSQL's are transactional;
ours follow `SET GLOBAL` and 18.1's users, which are not). Checks happen
at bind time, so another session sees a change at its next statement.

Grants are kept by object name (D14), not by object identity, so a
`DROP TABLE t; CREATE TABLE t ...` inside one transaction keeps `t`'s
grants (the commit sees `t` replaced, as `CREATE OR REPLACE`); outside a
transaction each statement commits and the grants go. Recorded as a known
difference from PostgreSQL, which keeps privileges on the object.

### D13. Listings (decision 13)

`information_schema.roles`, `role_members`, `table_privileges` (SQL
standard and PostgreSQL; `grantor` is the object's owner, since grantors
are not recorded, `is_grantable` always `'NO'`), and `grants`, which
lists every level (the standard has no view of schema and catalog
grants); `users.is_admin`, `schemata.schema_owner` (standard),
`tables.table_owner` (as PostgreSQL's `pg_tables.tableowner`). `SHOW
ROLES` and `SHOW GRANTS [FOR name]` (MySQL, ClickHouse, Snowflake) run
queries over them. `SHOW GRANTS` without `FOR` shows what the user sees,
which for a non-admin is close to MySQL's "my grants".

### D14. The access store

One `storage.saved.Saved` map per catalog, `access`, of text keys to text
values, kept like the settings and users: in the catalog's `Directory`
(log change `access`, tag 11, `{ key, value? }`; the catalog file's
object `access`) or, for the main catalog in memory, in
`Catalog.memory_access`. Keys are a kind and length-prefixed parts,
lower-cased (ASCII), so names with any bytes stay unambiguous:

| key | value | where |
|---|---|---|
| `format` | `1` | main |
| `role/<len>:<role>` | the role's spelling | main |
| `admin/<len>:<user>` | `` | main |
| `member/<len>:<role>/<len>:<member>` | `` | main |
| `owner/schema/<len>:<schema>` | the owner's spelling | each catalog |
| `owner/object/<len>:<schema>/<len>:<name>` | the owner's spelling | each catalog |
| `grant/catalog/<len>:<grantee>` | privilege letters | each catalog |
| `grant/schema/<len>:<schema>/<len>:<grantee>` | letters | each catalog |
| `grant/object/<len>:<schema>/<len>:<name>/<len>:<grantee>` | letters | each catalog |

Letters are `s`, `i`, `u`, `d`, `c` in that order; an empty set drops the
key. The grantee `public` is everyone. The display spelling of a grantee
comes from the users and roles (a grantee that no longer exists is never
written: dropping a user or role drops its keys in every attached
catalog). Reusing `Saved` reuses its prepare/apply split (nothing can
fail after the log record is durable), its log and checkpoint paths and
its tests. A change of several keys (a `GRANT` to several grantees, a
`DROP USER`) is one log record of several `access` changes.

Rejected: owners and ACLs inside the catalog's immutable `Snapshot`
entries (every grant would be a commit of a new snapshot, colliding with
open transactions' merges, and `GRANT` is meant to be outside
transactions); a separate file per catalog (a second durability path).

### D15. Owners at commit

`Database.commit` gets the session's user. For the catalog it commits
into, it compares the current and the next snapshot by name: a schema,
table or view in `next` and not in `current` gets `owner/...` = the user
(when there is one); every `owner/`/`grant/` key whose object is not in
`next` is dropped. Those changes go into the commit's own log record
(`Directory.commit` takes extra changes) and are applied to the store
after it is durable; in memory, directly. The walk is O(objects +
keys) per commit that changed the catalog's structure; commits that only
change rows skip it (the schema list and every entry pointer are shared).
Within an open transaction, an object of the working snapshot that the
catalog's committed snapshot lacks belongs to the transaction's user
(D3's "own transaction" rule), found by a lookup in `Catalog.current`.

### D16. Checks in the binder

`binder.Env` gains `access: ?Access` (null for a session without a user,
so the local CLI and the SLT runner bind exactly as before): a context and
callbacks `object(ctx, catalog, schema, name, kind, needed, acting) bool`,
`schema(...)`, `files(ctx, acting) bool`. `Binder.acting` is `.session`,
or `.owner(?name)` while a view's query is bound (`viewQuery` saves and
sets it; null means an admin's rights); `ViewInfo` carries `owner`. The
binder checks where it resolves names: `tableRef` (a table or view read:
`SELECT`), `insert`, `dml` and `merge` (targets: D1's sets), the Parquet
paths and `read_parquet`. The privileges a write needs are known only
after its parts are bound (`UPDATE`'s constant values), so `dml` checks
after binding. A refusal fills the diagnostic with `permission` and a
hint (`GRANT SELECT ON t TO alice` by an owner or an admin).

The session implements `Access` in `session/access.zig`: per statement it
computes the acting user's set of names once (the user, `public`, and its
roles' closure over `member/` keys) and answers from the catalog's store:
admin → yes; owner of the object or its schema → yes; else the union of
`grant/` letters of object, schema and catalog over the set. The cost is
a handful of hash lookups per name the statement uses.

### D17. Checks in the session

Statements that are not bound check in `session.zig` through the same
module: admin-only statements first in `runParsed` (D6); `CREATE
TABLE`/`VIEW` (`CREATE` on the schema, and ownership when replacing),
`DROP TABLE`/`VIEW` (ownership), `CREATE SCHEMA` (`CREATE` on the
catalog), `DROP SCHEMA` (ownership), `COPY TO` (D11), `GRANT`/`REVOKE`
(D4). Bulk ingest runs its generated statements through these paths, so
it is checked as SQL is. `GRANT`, `REVOKE` and the role statements run in
`runParsed` before any transaction; they resolve object names in a
transaction of their own (`Transaction.begin`, rolled back), which sees
the committed catalogs (D12).

### D18. Visibility

`introspection.Source` gains a `visible` callback (null: everything) that
`Held` implements with the access module: for a table or view "any
privilege or ownership", for a schema "owns it, any privilege on it or
its catalog, or a visible object in it"; grant rows by grantee set and
ownership. `columns`, `views`, `table_constraints` and `key_column_usage`
follow their table. The Flight SQL metadata call `GetTables` with
`include_schema` binds `SELECT * FROM` each listed object to get its
columns; an object listed through `INSERT` alone would fail there, so
that call binds with checks off (`Session.open` with an internal flag):
the object is visible anyway, and the columns are no more than
`information_schema.columns` shows.

### D19. The SLT runner signs in by name

`session @alice` makes the session `@alice`, signed in as `alice`
(`Database.sessionAs`, no password: the runner stands for a client that
signed in). Other session names stay sessions of no one. So privilege
scenarios are SQL logic tests, each file creating its users in the
default session, which is the local CLI's.

### D20. What implementation settled

- **"Created by this transaction"** compares with the transaction
  part's `base` (`access.createdSince`): a name absent from the
  snapshot the part started from is the session's until commit, so the
  creator may insert into, drop or grant its own table before `COMMIT`
  although no owner entry exists yet.
- **An object without an owner** (made before step 18.2, or by the local
  CLI, whose user is null) is owned by no one: only admins drop, replace
  or grant it, and a view of no one reads its tables with an admin's
  rights (`ViewInfo.owner` null).
- **`CREATE` on a catalog** covers creating schemas and creating tables
  and views in every schema of it (D2 applied to `CREATE`).
- **`DROP USER` of an owner** lists everything the user owns, as
  `catalog.schema.name` sorted and joined by `, `, with the hint "drop
  these first, or have an admin drop them".
- **A dropped user's open session** keeps running but has no rights:
  its rights are computed per statement, and the user no longer exists,
  so it is neither admin nor member of anything.
- **Flight SQL `include_schema`** sets `Session.unchecked` while it binds
  `SELECT * FROM` the object, so a listed table the user may only insert
  into still gets its schema (D18); the query is never run.
- **The first admin's key** is built in an arena: a fixed 64-byte buffer
  was too small once the store's list grew (every server test failed).

## Risks / Trade-offs

- [A detached directory keeps grants to a user dropped while it was not
  attached; a later user of that name gets them] → names are the
  identity, as everywhere in scratchdb; `DROP USER` cleans every attached
  catalog, and the risk is recorded in the spec's lifetime requirement as
  "kept by name".
- [Checks at bind time cost lookups per statement] → a role closure per
  statement and hash lookups per name; no measurable cost against a scan.
- [Per-table instead of per-column `SELECT` for writes] → refuses a few
  statements PostgreSQL allows; column privileges are a non-goal.
- [`DROP` + `CREATE` of a name in one transaction keeps grants] → D12;
  rare, and `CREATE OR REPLACE` behaves the same on purpose.

## Migration Plan

Data directories written before have no `access` key in the catalog file
and no `access` records; D7 makes their users admins at the first
opening. Older binaries cannot read a log with tag 11 (they fail the
open with "damaged"), as with every new change tag. Rollback: none beyond
keeping the old binary's data directories apart.

## Open Questions

None.
