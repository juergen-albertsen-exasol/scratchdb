## Context

Nothing stops a running statement today. `Session.run` holds the
database lock, binds, and (for a query) leaves the lock while
`exec.pipeline.run` pushes batches into a sink; a streamed query
(`Session.open`, `Query.stream`) runs its pipeline on a task of its own
and waits in `stream.Buffer.put` while its consumer does not read. Step
19 (server limits) was split into 19.1 to 19.3 on 2026-12-22; its
decisions are the "Server limits" row under "Decided" in `ROADMAP.md`.
This change builds decisions 1 to 5: the category `cancelled`,
`statement_timeout`, the time counted from the statement's start, no
cancellation once a commit has begun, and a cancelled statement undone
like any failed one. Steps 19.2 (`KILL QUERY`) and 19.3 (`grpc-timeout`,
`CancelFlightInfo`) request cancellation through the same token.

## Goals / Non-Goals

**Goals:** one cancellation token per statement that any thread may set
and that every pipeline of the statement (subqueries, CTEs, parallel
workers, streamed queries) checks often enough to stop within a batch's
work; the timeout as its first user; no cost worth measuring when no
timeout is set.

**Non-Goals:** stopping work that passes no batches (a sort of rows held
in memory, a window's computation, key checks, index rebuilds,
checkpoints); `KILL`, client cancellation and Flight SQL limits (19.2,
19.3); interrupting a statement blocked in the operating system (file
reads are short).

## Decisions

### D1 A cancellation token per statement (`exec/cancel.zig`)

```zig
pub const Reason = enum(u8) { none, timeout, killed, client };
pub const Cancel = struct {
    io: std.Io,
    reason: std.atomic.Value(u8) = .init(0),   // a Reason; first one wins
    deadline: ?std.Io.Clock.Timestamp = null,  // on the awake clock
    timeout_ms: u64 = 0,                       // for the message
    pub fn request(c: *Cancel, r: Reason) void;          // cmpxchg from none
    pub fn requested(c: *Cancel) Reason;                 // reason, else the deadline
    pub fn check(c: *Cancel, d: *Diagnostic) error{ Sql, OutOfMemory }!void;
};
```

`requested` loads the reason (acquire); with none set and a deadline, it
reads the awake clock (monotonic: `CLOCK_MONOTONIC`, `CLOCK_UPTIME_RAW`
on macOS) and, past the deadline, requests `timeout` itself, so every
thread that checks afterwards sees the same reason. `check` turns a
reason into the failure (D3). `exec.pipeline.Env.cancel: ?*Cancel` carries
it; `Env` is copied into every `Exec` (subquery runner, the recursive
part's `step_exec`, parallel workers' copies), so they all share one
token. Null (replay at opening, unit tests, the CLI's local client
helpers) checks nothing.

The token lives in the statement's arena (`Session.run`'s, or a streamed
`Query`'s, which outlives the statement), so it lives exactly as long as
every pipeline that points to it. The session points to the current one
in `Session.cancel` while `run` runs (19.2 lists it from there).

Alternatives: a per-session flag (rejected: a streamed query outlives its
statement, and a later statement of the session must not see an old
request); `std.Io` task cancellation (rejected: it cancels blocking calls,
not computation, and the pipeline's tasks are not all `Io` tasks).

### D2 Where execution checks

- `pipeline.Stage.push`, the filter and projection of every query level,
  before it evaluates a batch. Every batch of every source passes through
  at least one stage (sources push into their level's first stage;
  aggregation, the window and joins push into a stage), in serial and in
  parallel regions (each worker's stages hold its `Exec` copy, so a
  failure goes into the worker's `Diagnostic` and the region keeps the
  earliest morsel's, which is `cancelled` too).
- `pipeline.run` wraps the sink it is given in a `Checked` sink: a check
  before each batch is passed on, and a second check when the sink
  answers `stop`, so that a consumer stopped by the deadline (D5) fails
  the statement instead of ending it early with fewer rows. This covers
  batches a breaker emits straight into the statement's sink (a sort's
  `finish` pushing millions of sorted rows into a result, `COPY`,
  `INSERT`).
- `join.Probe.flush`, per buffer of 2,048 candidate pairs (`Join.cancel`,
  set where `pipeline` and `parallel` make joins). Found while testing: a
  nested-loop join pairs each probe batch with every build row before it
  pushes anything, so a cross join of a million rows with a filter that
  matches nothing ran for minutes between two stage checks.
- `runRecursive`, before each run of the recursive part: a run that adds
  rows but outputs nothing to a level would otherwise only be checked by
  the stages of the next run.

The cost without a timeout is one atomic load per batch per level; with
one, a clock read (tens of nanoseconds) per batch per level, against the
microseconds a batch of 2,048 rows takes. Checking per expression or per
row was rejected as more code for no visible gain; checking only at the
source was rejected because breakers emit long after their sources end.

### D3 The category `cancelled` and its messages

`types.Category` gains `cancelled` (after `permission`). Messages:

- timeout: `statement timeout: the statement ran longer than <shown>`
  (`<shown>` as `SHOW statement_timeout` shows the value), hint `SET
  statement_timeout = '<longer>' allows more time; 0 turns the timeout
  off`;
- `killed` and `client` are requested by 19.2 and 19.3; their messages
  are written there (`check` already has a case for each:
  `the statement was cancelled`).

Flight SQL's `statusOf` maps `cancelled` to `CANCELLED` (gRPC 1).
`server.client.parseFailure` reads categories by name, so the CLI client
shows `Error [cancelled]:` without a change. PostgreSQL's text is
`canceling statement due to statement timeout`; ours names the setting's
value, which PostgreSQL's does not.

### D4 The setting

`settings.Setting.statement_timeout`, scope `session` (as `threads` and
`TimeZone`: `Settings`, `Globals` and the config file each have a field),
`Value.millis: u64`, `sqlKind` `bigint`. `parseTimeout(text)`: trim, a
number (digits and one `.`), optional spaces, an optional unit matched
ASCII case-insensitively among `ms`, `s`, `min`, `h`, `d` (none:
milliseconds); the product rounded half up to whole milliseconds; more
than `max_timeout_ms` (2147483647, PostgreSQL's `INT_MAX`) or anything
else is the `type` failure naming `statement_timeout`. `SET` takes an
integer literal or a string literal (as for sizes, `-n` reaches
`parseText` as text and fails); the config file takes a TOML integer or
string. `formatTimeout`: `0`, else the largest of `d`, `h`, `min`, `s`,
`ms` dividing the value (`90s`, not `1.5min`, as PostgreSQL). `canonical`
writes the milliseconds, which `parseText` reads back.

### D5 When the time starts and what it covers

`Session.run` reads the awake clock before it takes the database lock and
makes the token with `deadline = start + timeout` once it holds the lock
(the value is read under the lock, where settings change). So the wait
for another session's statement counts, as in PostgreSQL (decision 3).
Statements that never reach `runInTransaction` are not checked at all
(`SET`, `SHOW`, `LOAD`, `CHECKPOINT`, `ATTACH`, users, roles, grants,
transaction statements, `DEALLOCATE`): a statement that sets the timeout
is not limited by it, and `RESET statement_timeout` always works.
`runInTransaction` checks once on entry, so a statement that waited past
its deadline fails before binding, also one without a pipeline (`CREATE
TABLE` without `AS`, `DROP`).

A streamed query's deadline is its statement's: time the client takes to
ask for the ticket and to read counts, as PostgreSQL counts the time a
backend waits for its client to take rows. `stream.Buffer` gets the
token; `put` waits with `Condition.waitTimeout` until the deadline
instead of without end, and returns false (stop) when `requested` says
so; the `Checked` sink (D2) then fails the pipeline with the reason, and
the consumer gets the batches before it, then the failure (as for any
failure, `Buffer.next`). A consumer that reads nothing never sees a
failure before it reads; 19.3 adds the stream timeout for that.

`EXECUTE` and each row of `Session.executeRows` are statements of their
own with a deadline each. An ingest (`Session.ingest`) is one statement.

### D6 Commit is never interrupted

No check runs after `runInTransaction` returns: `Database.commit`
(merge, key checks, the log record, publishing) and the automatic
checkpoint have no check points and take no token. A statement whose
pipeline finished before the deadline therefore commits even when the
commit itself passes the deadline (decision 4). Inside `BEGIN`, a
cancelled statement takes the path of every failed statement:
`tx.restore(mark)` and `Insert.undoKeys` undo it, load files of a
streaming load are dropped with the last reference, a `COPY`'s
temporary file is deleted by its deferred `abort` (decision 5).

### D7 Tests

Timeouts of 50 ms over `range(10000000000)` (seconds of work in any
build mode) make the SQL logic tests deterministic: the statement never
finishes before the deadline, and a check comes within one batch. The
lock-wait scenario is a session unit test that holds `db.lock` from the
test's thread for 300 ms while another thread's session runs `SELECT 1`
with a 50 ms timeout. The unread stream is a session test (`open`,
`stream`, a sleep, then `next` until the failure) and a Flight SQL server
test. `Cancel` has unit tests of its own (first reason wins, the deadline
becomes `timeout`, `check`'s messages).

## Risks / Trade-offs

- [A clock read per batch per level when a timeout is set] → tens of
  nanoseconds against microseconds of work per batch; none without a
  timeout.
- [Long work without batches overruns the timeout] → a sort of a billion
  rows in memory or a large window ends before the check; the spill
  paths emit batches and are checked. Recorded as a non-goal.
- [Timing in tests] → 50 ms against seconds of work; the lock-wait test
  waits six times the timeout.
- [A token in an arena outliving its pointer] → every holder (`Env`, the
  buffer, `Session.cancel`) lives no longer than the statement's or the
  query's arena; `Session.cancel` is cleared when `run` returns.

## Migration Plan

None: a new setting with the default off, a new category.
