# privileges Specification

## Purpose
What users may read, write, create and drop: owners of tables, views and
schemas, the privileges `SELECT`, `INSERT`, `UPDATE`, `DELETE` and
`CREATE` granted on tables, views, schemas and catalogs to users, roles
and `PUBLIC`, roles granted to users and roles, the admin attribute and
the statements only admins run, views that read with their owner's
privileges, what `information_schema` shows a user, and how long grants
and owners last (step 18.2, change `privileges-and-roles`).

## Requirements
### Requirement: Who is checked
Privileges SHALL be checked for sessions that signed in as a user (Flight
SQL, the CLI's client mode). A session that signed in as no one (the local
CLI, a database opened by the SLT runner without `@`) SHALL be allowed
everything, as an admin is. A user with the admin attribute (see "Admins")
SHALL be allowed everything. Every other user SHALL be allowed only what
their privileges, their ownership and the privileges of `PUBLIC` and of
their roles allow. Checks SHALL happen when a statement is bound (for a
prepared statement: at `PREPARE` and at every `EXECUTE`); a query that is
already running SHALL NOT be affected by a later `REVOKE`. A missing
privilege SHALL fail with category `permission`, and the statement SHALL
change nothing.

#### Scenario: The local CLI may do everything
- **WHEN** `CREATE USER alice PASSWORD 'pw'`, `CREATE TABLE t (a INTEGER)` and `SELECT count(*) FROM t` are executed in the local CLI
- **THEN** every statement succeeds and the count is `0`

#### Scenario: A new user may do nothing
- **WHEN** the local CLI executes `CREATE USER alice PASSWORD 'pw'` and `CREATE TABLE t (a INTEGER)`, and a session signed in as `alice` executes `SELECT * FROM t`, `INSERT INTO t VALUES (1)` and `CREATE TABLE u (a INTEGER)`
- **THEN** each fails with category `permission`; the first two messages contain `permission denied for table "t"`, the third `permission denied for schema "public"`

#### Scenario: Queries that read no table
- **WHEN** a session signed in as a user without any privilege executes `SELECT 1 + 1 AS two` and `SELECT count(*) FROM generate_series(1, 3)`
- **THEN** the rows are `2` and `3`

### Requirement: Granting privileges
The system SHALL support `GRANT`:
`GRANT <privileges> ON <object> [, <object> ...] TO <grantee> [, <grantee>
...]` SHALL give the privileges on the objects to each grantee. Privileges
are a list of `SELECT`, `INSERT`, `UPDATE`, `DELETE`, `CREATE`, or `ALL
[PRIVILEGES]`. An object is `[TABLE] <name>` (a table or a view, one to
three parts as in queries), `SCHEMA <name>` (`schema` or
`catalog.schema`), or `CATALOG <name>` (also spelled `DATABASE <name>`). A
grantee is a user, a role, or `PUBLIC` (everyone, in any case); names are
matched case-insensitively.

Tables take `SELECT`, `INSERT`, `UPDATE`, `DELETE` (`ALL` is these four);
views take `SELECT` only (`ALL` is `SELECT`); schemas and catalogs take
all five (`ALL` is all five). A privilege on a catalog SHALL cover every
schema, table and view in it, and one on a schema every table and view in
it, also those created later (a deviation from PostgreSQL, whose grants
cover existing tables only and which also needs `USAGE` on the schema; as
MySQL's `db.*`, ClickHouse's `db.*` and Snowflake's future grants do).
`CREATE` on a schema allows creating tables and views in it, on a catalog
creating schemas, tables and views in it. Granting what is granted
already SHALL change nothing. No privilege is granted on
`information_schema`.

It SHALL fail with category `binding`: for an unknown object (as a query
names it), user or role (`role "<name>" does not exist`); for a privilege
the object does not take (`INSERT` on a view, `CREATE` on a table: message
naming the privilege); for an object of `information_schema`
(`information_schema is read-only`). It SHALL fail with category
`permission` unless the session's user is an admin, the owner of the
object, or (for a table, a view or the schema itself) the owner of its
schema; a grant on a catalog needs an admin. `WITH GRANT OPTION`, column
lists and `ON ALL TABLES IN SCHEMA` SHALL be `syntax` errors.

#### Scenario: Grant SELECT on a table
- **WHEN** the local CLI executes `CREATE USER alice PASSWORD 'pw'`, `CREATE TABLE t (a INTEGER)`, `INSERT INTO t VALUES (1)` and `GRANT SELECT ON t TO alice`, and a session signed in as `alice` executes `SELECT a FROM t` and `INSERT INTO t VALUES (2)`
- **THEN** the query returns `1`, and the insert fails with category `permission` and a message containing `permission denied for table "t"`

#### Scenario: A schema grant covers later tables
- **WHEN** the local CLI executes `CREATE USER alice PASSWORD 'pw'`, `CREATE SCHEMA sales`, `GRANT SELECT, INSERT ON SCHEMA sales TO alice`, `CREATE TABLE sales.orders (id INTEGER)`, and a session signed in as `alice` executes `INSERT INTO sales.orders VALUES (7)` and `SELECT id FROM sales.orders`
- **THEN** the query returns `7`

#### Scenario: A catalog grant covers every schema
- **WHEN** the local CLI executes `CREATE USER alice PASSWORD 'pw'`, `CREATE SCHEMA s`, `CREATE TABLE s.t (a INTEGER)`, `GRANT SELECT ON DATABASE scratchdb TO alice`, and a session signed in as `alice` executes `SELECT count(*) FROM s.t`
- **THEN** the count is `0`

#### Scenario: PUBLIC and lists
- **WHEN** the local CLI executes `CREATE USER alice PASSWORD 'a'`, `CREATE USER bob PASSWORD 'b'`, `CREATE TABLE t (a INTEGER)`, `CREATE TABLE u (a INTEGER)` and `GRANT SELECT ON t, u TO public`, and sessions signed in as `alice` and as `bob` execute `SELECT count(*) FROM u`
- **THEN** both counts are `0`

#### Scenario: ALL PRIVILEGES
- **WHEN** the local CLI executes `CREATE USER alice PASSWORD 'pw'`, `CREATE TABLE t (a INTEGER)` and `GRANT ALL PRIVILEGES ON TABLE t TO alice`, and a session signed in as `alice` executes `INSERT INTO t VALUES (1)`, `UPDATE t SET a = 2`, `DELETE FROM t WHERE a = 2` and `SELECT count(*) FROM t`
- **THEN** every statement succeeds and the count is `0`

#### Scenario: Grants that are refused
- **WHEN** the local CLI executes `CREATE TABLE t (a INTEGER)`, `CREATE VIEW v AS SELECT 1 AS one`, `CREATE USER alice PASSWORD 'pw'`, then `GRANT SELECT ON nope TO alice`, `GRANT SELECT ON t TO nobody`, `GRANT INSERT ON v TO alice`, `GRANT CREATE ON t TO alice`, `GRANT SELECT ON information_schema.tables TO alice` and `GRANT SELECT ON t TO alice WITH GRANT OPTION`
- **THEN** the first five fail with category `binding` and messages containing `nope`, `role "nobody" does not exist`, `INSERT`, `CREATE` and `information_schema is read-only`, and the last fails with category `syntax`

#### Scenario: Only owners and admins grant
- **WHEN** the local CLI executes `CREATE USER alice PASSWORD 'a'`, `CREATE USER bob PASSWORD 'b'`, `CREATE TABLE t (a INTEGER)` and `GRANT SELECT ON t TO alice`, and a session signed in as `alice` executes `GRANT SELECT ON t TO bob` and `GRANT SELECT ON CATALOG scratchdb TO bob`
- **THEN** both fail with category `permission`

### Requirement: Revoking privileges
`REVOKE <privileges> ON <object> [, ...] FROM <grantee> [, ...]` SHALL
take the privileges from what was granted on exactly that object to
exactly that grantee; it SHALL NOT change grants on the object's schema or
catalog, nor what a grantee gets through `PUBLIC` or a role. Revoking what
was not granted SHALL change nothing and not fail. Names, privileges and
the permission to revoke SHALL be checked as for `GRANT`.

#### Scenario: Revoke SELECT
- **WHEN** the local CLI executes `CREATE USER alice PASSWORD 'pw'`, `CREATE TABLE t (a INTEGER)`, `GRANT SELECT, INSERT ON t TO alice` and `REVOKE SELECT ON t FROM alice`, and a session signed in as `alice` executes `INSERT INTO t VALUES (1)` and `SELECT * FROM t`
- **THEN** the insert succeeds and the query fails with category `permission`

#### Scenario: A schema grant outlives a table revoke
- **WHEN** the local CLI executes `CREATE USER alice PASSWORD 'pw'`, `CREATE TABLE t (a INTEGER)`, `GRANT SELECT ON SCHEMA public TO alice` and `REVOKE SELECT ON t FROM alice`, and a session signed in as `alice` executes `SELECT count(*) FROM t`
- **THEN** the count is `0`

### Requirement: Checks of reads and writes
Statements SHALL be checked against the privileges they need. Reading a table or view (in a query, a subquery, a CTE, `INSERT ...
SELECT`, `CREATE TABLE ... AS`, `COPY (query) TO`, `DESCRIBE`, `USING` and
`FROM` items) SHALL need `SELECT` on it. Writing SHALL need, on the
target table:
- `INSERT` (also `INSERT OR IGNORE` and `ON CONFLICT DO NOTHING`):
  `INSERT`;
- `INSERT ... ON CONFLICT DO UPDATE` and `INSERT OR REPLACE`: `INSERT`,
  `UPDATE` and `SELECT`;
- `UPDATE`: `UPDATE`, and `SELECT` unless it has no `WHERE` and no `FROM`
  and every value is a constant or `DEFAULT`;
- `DELETE`: `DELETE`, and `SELECT` when it has a `WHERE` or `USING`;
- `MERGE`: `SELECT`, and `INSERT`, `UPDATE` and `DELETE` for the clauses
  that take those actions.

The privileges on tables of `information_schema` SHALL NOT be checked
(see "What a user sees"). The message of a missing privilege SHALL be
`permission denied for table "<name>"` (`view` for a view), the name as
the statement writes it, with a hint naming the privilege to grant.

#### Scenario: UPDATE with WHERE needs SELECT
- **WHEN** the local CLI executes `CREATE USER alice PASSWORD 'pw'`, `CREATE TABLE t (a INTEGER)`, `INSERT INTO t VALUES (1)` and `GRANT UPDATE ON t TO alice`, and a session signed in as `alice` executes `UPDATE t SET a = 2` and `UPDATE t SET a = 3 WHERE a = 2`
- **THEN** the first returns the count `1`, and the second fails with category `permission` and a message containing `"t"` and a hint containing `SELECT`

#### Scenario: DELETE without WHERE
- **WHEN** the local CLI executes `CREATE USER alice PASSWORD 'pw'`, `CREATE TABLE t (a INTEGER)`, `INSERT INTO t VALUES (1), (2)` and `GRANT DELETE ON t TO alice`, and a session signed in as `alice` executes `DELETE FROM t WHERE a = 1` and `DELETE FROM t`
- **THEN** the first fails with category `permission`, the second returns the count `2`

#### Scenario: Upserts
- **WHEN** the local CLI executes `CREATE USER alice PASSWORD 'pw'`, `CREATE TABLE k (id INTEGER PRIMARY KEY, v INTEGER)` and `GRANT INSERT ON k TO alice`, and a session signed in as `alice` executes `INSERT INTO k VALUES (1, 1) ON CONFLICT DO NOTHING` and `INSERT INTO k VALUES (1, 2) ON CONFLICT (id) DO UPDATE SET v = excluded.v`
- **THEN** the first succeeds and the second fails with category `permission`

#### Scenario: MERGE needs the privileges of its clauses
- **WHEN** the local CLI executes `CREATE USER alice PASSWORD 'pw'`, `CREATE TABLE t (id INTEGER, v INTEGER)` and `GRANT SELECT, INSERT ON t TO alice`, and a session signed in as `alice` executes `MERGE INTO t USING (VALUES (1, 1)) AS s(id, v) ON t.id = s.id WHEN NOT MATCHED THEN INSERT VALUES (s.id, s.v)` and `MERGE INTO t USING (VALUES (1, 5)) AS s(id, v) ON t.id = s.id WHEN MATCHED THEN UPDATE SET v = s.v`
- **THEN** the first returns the count `1` and the second fails with category `permission`

#### Scenario: Reading another table in a write
- **WHEN** the local CLI executes `CREATE USER alice PASSWORD 'pw'`, `CREATE TABLE src (a INTEGER)`, `CREATE TABLE dst (a INTEGER)` and `GRANT INSERT ON dst TO alice`, and a session signed in as `alice` executes `INSERT INTO dst SELECT a FROM src` and `INSERT INTO dst SELECT * FROM (SELECT 1) AS x(a) WHERE EXISTS (SELECT 1 FROM src)`
- **THEN** both fail with category `permission` and messages containing `"src"`

#### Scenario: Prepared statements are checked when executed
- **WHEN** the local CLI executes `CREATE USER alice PASSWORD 'pw'`, `CREATE TABLE t (a INTEGER)` and `GRANT SELECT ON t TO alice`; a session signed in as `alice` executes `PREPARE q AS SELECT count(*) FROM t`; the local CLI executes `REVOKE SELECT ON t FROM alice`; and the session executes `EXECUTE q`
- **THEN** `EXECUTE q` fails with category `permission`

### Requirement: Owners
Whoever creates a schema, table or view SHALL own it; an object created by
a session that signed in as no one, or before this change, SHALL have no
owner (only admins manage it). The owner of an object SHALL have every
privilege on it, and the owner of a schema every privilege on the schema
and everything in it. Only the owner of an object, the owner of its
schema, or an admin SHALL drop it, replace it with `CREATE OR REPLACE`, or
grant and revoke on it; others SHALL fail with category `permission` and
a message containing `must be the owner of`. `CREATE OR REPLACE` SHALL
keep the owner. Within its own open transaction, a session SHALL have
every privilege on the objects that transaction created.

#### Scenario: The creator owns a table
- **WHEN** the local CLI executes `CREATE USER alice PASSWORD 'pw'` and `GRANT CREATE ON SCHEMA public TO alice`, and a session signed in as `alice` executes `CREATE TABLE mine (a INTEGER)`, `INSERT INTO mine VALUES (1)`, `SELECT count(*) FROM mine` and `SELECT table_owner FROM information_schema.tables WHERE table_name = 'mine'`
- **THEN** the count is `1` and the owner is `alice`

#### Scenario: Only the owner drops
- **WHEN** the local CLI executes `CREATE USER alice PASSWORD 'a'`, `CREATE USER bob PASSWORD 'b'`, `GRANT CREATE ON SCHEMA public TO alice, bob`; `alice` executes `CREATE TABLE mine (a INTEGER)`; `bob` executes `DROP TABLE mine` and `CREATE OR REPLACE TABLE mine (b INTEGER)`; `alice` executes `DROP TABLE mine`
- **THEN** both statements of `bob` fail with category `permission` and messages containing `must be the owner of table "mine"`, and `alice`'s drop succeeds

#### Scenario: A schema's owner
- **WHEN** the local CLI executes `CREATE USER alice PASSWORD 'a'`, `CREATE USER bob PASSWORD 'b'` and `GRANT CREATE ON DATABASE scratchdb TO alice, bob`; `alice` executes `CREATE SCHEMA a_s`; `bob` executes `CREATE TABLE a_s.t (x INTEGER)`; `alice` executes `GRANT CREATE ON SCHEMA a_s TO bob`; `bob` executes `CREATE TABLE a_s.t (x INTEGER)`; `alice` executes `SELECT count(*) FROM a_s.t` and `DROP TABLE a_s.t`
- **THEN** `bob`'s first create fails with category `permission` and a message containing `permission denied for schema "a_s"`, and every later statement succeeds

#### Scenario: Objects of the own transaction
- **WHEN** the local CLI executes `CREATE USER alice PASSWORD 'pw'` and `GRANT CREATE ON SCHEMA public TO alice`, and a session signed in as `alice` executes `BEGIN`, `CREATE TABLE t (a INTEGER)`, `INSERT INTO t VALUES (1)`, `SELECT count(*) FROM t` and `COMMIT`
- **THEN** the count is `1` and the commit succeeds

#### Scenario: Objects without an owner
- **WHEN** the local CLI executes `CREATE TABLE t (a INTEGER)` and `SELECT table_owner FROM information_schema.tables WHERE table_name = 't'`
- **THEN** the owner is NULL

### Requirement: Creating objects
Creating SHALL need `CREATE`: `CREATE TABLE`, `CREATE TABLE ... AS`, `CREATE VIEW` (and their `OR
REPLACE` forms) SHALL need `CREATE` on the target schema; `CREATE SCHEMA`
SHALL need `CREATE` on the catalog. A missing one SHALL fail with category
`permission` and a message containing `permission denied for schema
"<name>"` (`catalog "<name>"` for a schema). `DROP SCHEMA` SHALL need the
owner of the schema or an admin, and `CASCADE` SHALL then drop the objects
in it whoever owns them.

#### Scenario: CREATE SCHEMA needs CREATE on the catalog
- **WHEN** the local CLI executes `CREATE USER alice PASSWORD 'pw'`, and a session signed in as `alice` executes `CREATE SCHEMA s`; the local CLI executes `GRANT CREATE ON CATALOG scratchdb TO alice`; the session executes `CREATE SCHEMA s` and `CREATE TABLE s.t (a INTEGER)`
- **THEN** the first fails with category `permission` and a message containing `permission denied for catalog "scratchdb"`, the others succeed

#### Scenario: DROP SCHEMA CASCADE by its owner
- **WHEN** the local CLI executes `CREATE USER alice PASSWORD 'a'`, `CREATE USER bob PASSWORD 'b'` and `GRANT CREATE ON CATALOG scratchdb TO alice`; `alice` executes `CREATE SCHEMA s` and `GRANT CREATE ON SCHEMA s TO bob`; `bob` executes `CREATE TABLE s.t (a INTEGER)` and `DROP SCHEMA s CASCADE`; `alice` executes `DROP SCHEMA s CASCADE`
- **THEN** `bob`'s drop fails with category `permission` and `alice`'s succeeds

### Requirement: Admins
The admin attribute SHALL be set by `CREATE USER` and `ALTER USER`:
`CREATE USER <name> [WITH] <options>` and `ALTER USER <name> [WITH]
<options>` SHALL take, in any order, `PASSWORD '<password>'` and one of
`ADMIN`, `NOADMIN`, `SUPERUSER` (the same as `ADMIN`) and `NOSUPERUSER`
(the same as `NOADMIN`); `CREATE USER` needs `PASSWORD`, and a new user is
no admin unless `ADMIN` is given. An admin SHALL be allowed everything.
Only an admin (or a session signed in as no one) SHALL run `CREATE USER`,
`ALTER USER` (except a user changing their own password), `DROP USER`,
`CREATE ROLE`, `DROP ROLE`, `GRANT`/`REVOKE` of roles, a grant on a
catalog, `SET GLOBAL`, `RESET GLOBAL`, `LOAD`, `ATTACH`, `DETACH` and
`CHECKPOINT`; for anyone else they SHALL fail with category `permission`
and a message containing `needs an admin`, before anything is read.

#### Scenario: An admin may do everything
- **WHEN** the local CLI executes `CREATE USER root PASSWORD 'pw' ADMIN` and `CREATE TABLE t (a INTEGER)`, and a session signed in as `root` executes `SELECT count(*) FROM t`, `CREATE USER bob PASSWORD 'b'`, `SET GLOBAL threads = 2` and `DROP TABLE t`
- **THEN** every statement succeeds

#### Scenario: Admin-only statements
- **WHEN** the local CLI executes `CREATE USER alice PASSWORD 'pw'` and `CREATE ROLE r`, and a session signed in as `alice` executes `CREATE USER bob PASSWORD 'b'`, `CREATE ROLE r2`, `GRANT r TO alice`, `SET GLOBAL threads = 2`, `CHECKPOINT`, `ATTACH 'x' AS x` and `LOAD 'x.sdbx'`
- **THEN** each fails with category `permission` and a message containing `needs an admin`

#### Scenario: Changing one's own password
- **WHEN** the local CLI executes `CREATE USER alice PASSWORD 'pw'` and `CREATE USER bob PASSWORD 'b'`, and a session signed in as `alice` executes `ALTER USER alice PASSWORD 'new'`, `ALTER USER alice ADMIN` and `ALTER USER bob PASSWORD 'x'`
- **THEN** the first succeeds, the other two fail with category `permission`

#### Scenario: Making and unmaking admins
- **WHEN** the local CLI executes `CREATE USER alice WITH SUPERUSER PASSWORD 'pw'`, `CREATE USER bob PASSWORD 'b'`, `ALTER USER bob ADMIN`, `ALTER USER alice NOADMIN` and `SELECT user_name, is_admin FROM information_schema.users ORDER BY 1`
- **THEN** the rows are `('alice', 'NO')`, `('bob', 'YES')`

#### Scenario: Conflicting options
- **WHEN** `CREATE USER alice PASSWORD 'a' ADMIN NOADMIN` and `ALTER USER alice` are executed
- **THEN** both fail with category `syntax`

### Requirement: Files until file access
Files SHALL need an admin until a file-access policy exists (step 18.3):
reading files (`FROM '<file>'`, `read_parquet(...)`) and writing them
(`COPY ... TO`) SHALL need an admin, also inside a view; anyone else SHALL fail with category
`permission` and a message containing `needs an admin` and a hint that
names file access.

#### Scenario: Files need an admin
- **WHEN** the local CLI executes `CREATE USER alice PASSWORD 'pw'`, and a session signed in as `alice` executes `SELECT count(*) FROM 'testdata/people.parquet'`, `SELECT count(*) FROM read_parquet('testdata/people.parquet')` and `COPY (SELECT 1) TO 'x.csv'`
- **THEN** each fails with category `permission` and a message containing `needs an admin`

#### Scenario: A view over a file
- **WHEN** the local CLI executes `CREATE USER alice PASSWORD 'pw'`, `CREATE USER root PASSWORD 'r' ADMIN` and `GRANT CREATE ON SCHEMA public TO alice`; `root` executes `CREATE VIEW people AS SELECT * FROM 'testdata/people.parquet'` and `GRANT SELECT ON people TO alice`; `alice` executes `SELECT count(*) > 0 AS some FROM people` and `CREATE VIEW mine AS SELECT * FROM 'testdata/people.parquet'`
- **THEN** the query returns `true`, and the view fails with category `permission`

### Requirement: Roles
`CREATE ROLE [IF NOT EXISTS] <name>` SHALL create a role, `DROP ROLE [IF
EXISTS] <name>` remove it with every grant to it and every membership in
or of it. `GRANT <role> [, ...] TO <user or role> [, ...]` SHALL make each
grantee a member, `REVOKE <role> [, ...] FROM ...` end it. A member SHALL
have the privileges of its roles and of their roles, always (there is no
`SET ROLE`). Users and roles SHALL share one namespace of names, matched
case-insensitively, spelling kept; `public` SHALL be neither. A role
cannot sign in, and a user cannot be granted.

It SHALL fail with category `binding`: a role or user of that name exists
(`role "<name>" already exists`, `user "<name>" already exists`) unless
`IF NOT EXISTS`; an unknown role (`role "<name>" does not exist`) unless
`IF EXISTS`; the name `public` (`"public" is reserved`); granting a user
(`"<name>" is a user`, with a hint that roles are granted); a membership
that would make a cycle, a role granted to itself included (`cycle`);
granting a role to `PUBLIC`. Granting a membership that exists, or
revoking one that does not, SHALL change nothing.

#### Scenario: Privileges through a role
- **WHEN** the local CLI executes `CREATE USER alice PASSWORD 'pw'`, `CREATE ROLE analyst`, `CREATE TABLE t (a INTEGER)`, `GRANT SELECT ON t TO analyst` and `GRANT analyst TO alice`, and a session signed in as `alice` executes `SELECT count(*) FROM t`; the local CLI executes `REVOKE analyst FROM alice`; the session executes `SELECT count(*) FROM t`
- **THEN** the first count is `0` and the second query fails with category `permission`

#### Scenario: Nested roles
- **WHEN** the local CLI executes `CREATE USER alice PASSWORD 'pw'`, `CREATE ROLE reader`, `CREATE ROLE analyst`, `CREATE TABLE t (a INTEGER)`, `GRANT SELECT ON t TO reader`, `GRANT reader TO analyst` and `GRANT analyst TO alice`, and a session signed in as `alice` executes `SELECT count(*) FROM t`
- **THEN** the count is `0`

#### Scenario: Roles and users share names
- **WHEN** `CREATE USER alice PASSWORD 'pw'`, `CREATE ROLE ALICE`, `CREATE ROLE r`, `CREATE USER R PASSWORD 'x'`, `CREATE ROLE public` and `CREATE ROLE IF NOT EXISTS r` are executed
- **THEN** the second fails with category `binding` and a message containing `user "alice" already exists`, the fourth with `role "r" already exists`, the fifth with `"public" is reserved`, and the last succeeds

#### Scenario: Refused memberships
- **WHEN** `CREATE USER alice PASSWORD 'a'`, `CREATE USER bob PASSWORD 'b'`, `CREATE ROLE a`, `CREATE ROLE b`, `GRANT a TO b`, then `GRANT b TO a`, `GRANT a TO a`, `GRANT alice TO bob`, `GRANT a TO public` and `GRANT nope TO bob` are executed
- **THEN** the second and third fail with category `binding` and a message containing `cycle`, the fourth with `"alice" is a user`, the fifth with category `binding`, and the last with `role "nope" does not exist`

#### Scenario: Dropping a role
- **WHEN** `CREATE USER alice PASSWORD 'pw'`, `CREATE ROLE r`, `CREATE TABLE t (a INTEGER)`, `GRANT SELECT ON t TO r`, `GRANT r TO alice`, `DROP ROLE r`, `DROP ROLE IF EXISTS r`, `DROP ROLE r`, `SELECT count(*) FROM information_schema.role_members` and `SELECT count(*) FROM information_schema.grants` are executed
- **THEN** the third `DROP ROLE` fails with category `binding` and a message containing `role "r" does not exist`, and both counts are `0`

#### Scenario: A role cannot sign in
- **WHEN** `CREATE ROLE r` is executed on a server and a client signs in as `r` with any password
- **THEN** the handshake fails with `UNAUTHENTICATED` and `password authentication failed`

### Requirement: Views read with their owner's privileges
Reading a view SHALL need `SELECT` on the view; the tables, views and files
its query reads SHALL be checked with the privileges of the view's owner
(an admin's, when the view has no owner), not the reader's. A view whose
owner lost a privilege SHALL fail for every reader with category
`permission`, naming the object the owner may not read, prefixed `view
"<name>": `.

#### Scenario: A view exposes part of a table
- **WHEN** the local CLI executes `CREATE USER alice PASSWORD 'pw'`, `CREATE TABLE salaries (name VARCHAR, amount INTEGER)`, `INSERT INTO salaries VALUES ('a', 1), ('b', 2)`, `CREATE VIEW names AS SELECT name FROM salaries` and `GRANT SELECT ON names TO alice`, and a session signed in as `alice` executes `SELECT name FROM names ORDER BY 1` and `SELECT * FROM salaries`
- **THEN** the query over the view returns `a`, `b` and the query over the table fails with category `permission`

#### Scenario: The owner's privileges count
- **WHEN** the local CLI executes `CREATE USER alice PASSWORD 'a'`, `CREATE USER bob PASSWORD 'b'`, `CREATE TABLE t (a INTEGER)`, `GRANT SELECT ON t TO alice` and `GRANT CREATE ON SCHEMA public TO alice`; `alice` executes `CREATE VIEW v AS SELECT a FROM t` and `GRANT SELECT ON v TO bob`; `bob` executes `SELECT count(*) FROM v`; the local CLI executes `REVOKE SELECT ON t FROM alice`; `bob` executes `SELECT count(*) FROM v`
- **THEN** the first count is `0`, and the second query fails with category `permission` and a message containing `view "v"` and `"t"`

### Requirement: What a user sees
For a user who is not an admin, `information_schema` SHALL list only:
schemas the user owns, holds a privilege on (directly, through its catalog,
`PUBLIC` or a role), or holds a privilege on an object of; tables and views
the user owns or holds a privilege on (directly or through their schema or
catalog), and their columns and keys (`columns`, `views`,
`table_constraints`, `key_column_usage`); and in `grants` and
`table_privileges` the grants to the user, to `PUBLIC` and to the user's
roles, and the grants on objects the user owns. Catalogs, users, roles,
memberships, functions and settings SHALL be listed for everyone. `SHOW
TABLES`, `SHOW SCHEMAS` and `SHOW GRANTS` SHALL follow. A user who sees no
table SHALL still get an error naming the table when they use it (`permission
denied for table`, not `does not exist`).

#### Scenario: Only what one may use is listed
- **WHEN** the local CLI executes `CREATE USER alice PASSWORD 'pw'`, `CREATE SCHEMA hidden`, `CREATE TABLE hidden.h (a INTEGER)`, `CREATE TABLE open (a INTEGER)`, `CREATE TABLE secret (a INTEGER)` and `GRANT INSERT ON open TO alice`, and a session signed in as `alice` executes `SHOW TABLES` and `SHOW SCHEMAS`
- **THEN** `SHOW TABLES` returns the single row `('scratchdb', 'public', 'open', 'BASE TABLE')` and `SHOW SCHEMAS` the single row `('scratchdb', 'public')`

#### Scenario: Admins see everything
- **WHEN** the local CLI executes `CREATE USER root PASSWORD 'r' ADMIN` and `CREATE TABLE secret (a INTEGER)`, and a session signed in as `root` executes `SELECT count(*) FROM information_schema.tables WHERE table_name = 'secret'`
- **THEN** the count is `1`

### Requirement: Grants and roles outside transactions
`GRANT`, `REVOKE`, `CREATE ROLE` and `DROP ROLE` SHALL take effect when
they run, also inside a transaction, and a `ROLLBACK` SHALL NOT undo them;
they see the objects as committed (an object the session's open
transaction created is unknown to them). A failed one SHALL change
nothing. A change SHALL apply to every session from its next statement.

#### Scenario: ROLLBACK keeps a grant
- **WHEN** the local CLI executes `CREATE USER alice PASSWORD 'pw'`, `CREATE TABLE t (a INTEGER)`, `BEGIN`, `GRANT SELECT ON t TO alice` and `ROLLBACK`, and a session signed in as `alice` executes `SELECT count(*) FROM t`
- **THEN** the count is `0`

#### Scenario: Another session's next statement
- **WHEN** the local CLI executes `CREATE USER alice PASSWORD 'pw'` and `CREATE TABLE t (a INTEGER)`; a session signed in as `alice` executes `SELECT count(*) FROM t`; the local CLI executes `GRANT SELECT ON t TO alice`; the session executes `SELECT count(*) FROM t`
- **THEN** the first query fails with category `permission` and the second returns `0`

### Requirement: Grants and owners last as long as their objects
Grants on and the owner of an object SHALL be kept in the catalog the
object belongs to: with a data directory they SHALL be durable when the
statement (or for owners: the commit) returns and survive a restart, a
crash and a checkpoint; an attached data directory SHALL keep those of its
objects across `DETACH` and `ATTACH` under any name. Dropping an object
(also through `DROP SCHEMA ... CASCADE`) SHALL drop its grants and owner
when the drop commits, so an object created again under the name starts
without grants; `CREATE OR REPLACE` SHALL keep them. Roles, memberships
and the admin attribute SHALL be kept with the users (in the main data
directory, or in memory).

#### Scenario: Grants survive a restart
- **WHEN** with a data directory the local CLI executes `CREATE USER alice PASSWORD 'pw'`, `CREATE ROLE r`, `CREATE TABLE t (a INTEGER)`, `GRANT SELECT ON t TO r` and `GRANT r TO alice`, the database is opened again (once without and once after a `CHECKPOINT`), and a session signed in as `alice` executes `SELECT count(*) FROM t`
- **THEN** the count is `0`

#### Scenario: A dropped table takes its grants
- **WHEN** the local CLI executes `CREATE USER alice PASSWORD 'pw'`, `CREATE TABLE t (a INTEGER)`, `GRANT SELECT ON t TO alice`, `DROP TABLE t` and `CREATE TABLE t (a INTEGER)`, and a session signed in as `alice` executes `SELECT * FROM t`
- **THEN** it fails with category `permission`

#### Scenario: CREATE OR REPLACE keeps grants
- **WHEN** the local CLI executes `CREATE USER alice PASSWORD 'pw'`, `CREATE VIEW v AS SELECT 1 AS a`, `GRANT SELECT ON v TO alice` and `CREATE OR REPLACE VIEW v AS SELECT 2 AS a`, and a session signed in as `alice` executes `SELECT a FROM v`
- **THEN** the row is `2`

#### Scenario: A rolled back drop keeps grants
- **WHEN** the local CLI executes `CREATE USER alice PASSWORD 'pw'`, `CREATE TABLE t (a INTEGER)`, `GRANT SELECT ON t TO alice`, `BEGIN`, `DROP TABLE t` and `ROLLBACK`, and a session signed in as `alice` executes `SELECT count(*) FROM t`
- **THEN** the count is `0`

#### Scenario: Grants of an attached directory
- **WHEN** the local CLI executes `CREATE USER alice PASSWORD 'pw'`, `ATTACH '<dir>' AS a1`, `CREATE TABLE a1.t (x INTEGER)`, `GRANT SELECT ON a1.t TO alice`, `DETACH a1` and `ATTACH '<dir>' AS a2`, and a session signed in as `alice` executes `SELECT count(*) FROM a2.t`
- **THEN** the count is `0`

### Requirement: Listing grants and roles
`information_schema` SHALL have these tables (columns `VARCHAR`), the same
in every catalog's `information_schema`:
- `roles`: `role_name`, one row per role;
- `role_members`: `role_name`, `member_name`, `member_type` (`'USER'` or
  `'ROLE'`), one row per membership;
- `grants`: `grantee` (`PUBLIC` for everyone), `object_type`
  (`'CATALOG'`, `'SCHEMA'`, `'TABLE'` or `'VIEW'`), `object_catalog`,
  `object_schema` (NULL for a catalog), `object_name` (NULL for a catalog
  or schema), `privilege_type` (`'SELECT'`, `'INSERT'`, `'UPDATE'`,
  `'DELETE'` or `'CREATE'`), one row per privilege granted, of every
  catalog;
- `table_privileges` (as the SQL standard's): `grantor` (the object's
  owner, NULL without one), `grantee`, `table_catalog`, `table_schema`,
  `table_name`, `privilege_type`, `is_grantable` (`'NO'`), one row per
  privilege granted on a table or view itself.

Names SHALL be shown as created (`PUBLIC` in capitals). `SHOW ROLES` SHALL
return `role_name` of every role ordered by name; `SHOW GRANTS` SHALL
return the columns `grantee`, `object_type`, `object_catalog`,
`object_schema`, `object_name`, `privilege_type` of `grants` ordered by
these columns, and `SHOW GRANTS FOR <name>` only the rows whose grantee is
`<name>` (case-insensitively; `PUBLIC` for everyone's).

#### Scenario: Grants are listed
- **WHEN** `CREATE USER alice PASSWORD 'pw'`, `CREATE ROLE r`, `CREATE SCHEMA s`, `CREATE TABLE t (a INTEGER)`, `GRANT SELECT, INSERT ON t TO alice`, `GRANT CREATE ON SCHEMA s TO r`, `GRANT r TO alice` and `SHOW GRANTS` are executed
- **THEN** the rows are `('alice', 'TABLE', 'scratchdb', 'public', 't', 'INSERT')`, `('alice', 'TABLE', 'scratchdb', 'public', 't', 'SELECT')`, `('r', 'SCHEMA', 'scratchdb', 's', NULL, 'CREATE')`

#### Scenario: SHOW GRANTS FOR and roles
- **WHEN** `CREATE USER alice PASSWORD 'pw'`, `CREATE ROLE r`, `CREATE TABLE t (a INTEGER)`, `GRANT SELECT ON t TO alice`, `GRANT SELECT ON t TO public`, `GRANT r TO alice`, `SHOW GRANTS FOR ALICE`, `SHOW ROLES` and `SELECT role_name, member_name, member_type FROM information_schema.role_members` are executed
- **THEN** `SHOW GRANTS FOR ALICE` returns the single row `('alice', 'TABLE', 'scratchdb', 'public', 't', 'SELECT')`, `SHOW ROLES` the row `r`, and the query `('r', 'alice', 'USER')`

#### Scenario: table_privileges
- **WHEN** with a session signed in as no one, `CREATE USER alice PASSWORD 'pw'`, `CREATE TABLE t (a INTEGER)`, `GRANT DELETE ON t TO alice` and `SELECT grantor, grantee, table_name, privilege_type, is_grantable FROM information_schema.table_privileges` are executed
- **THEN** the row is `(NULL, 'alice', 't', 'DELETE', 'NO')`

