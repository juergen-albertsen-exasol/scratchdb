## Context

Step 19.3 of `ROADMAP.md`, decisions 12 to 19 of "Server limits" (all
as recommended). Step 19.1 gave statements a `Cancel` token with a
deadline; step 19.2 gave them records and `KILL`. The Flight SQL server
(`src/server/`) keeps an `Entry` per token in `sessions.Registry`, with
its held results by ticket and its prepared statement handles.

## Goals / Non-Goals

Goals: the limits of decisions 12 to 19, each observable through
Flight SQL and, for the settings, through SQL.

Non-goals: writing a stalled large result to a temporary file
(decision 15: it ends by `stream_timeout` instead); limits per user; the
deprecated `CancelQuery` action; a timeout on socket writes (see Risks).

## Decisions

### D1. Call deadlines (decision 12)

`grpc-timeout` is read as gRPC defines it: 1 to 8 digits and a unit
`H`, `M`, `S`, `m`, `u`, `n`; anything else is ignored, as if absent
(grpc-go does the same for a malformed value on the server: it fails
the call, but ignoring keeps a server tolerant of odd clients; no client
we know sends a malformed one). The deadline is the time the call was
dispatched plus the timeout, on the awake clock.

The token gets a second deadline (`Cancel.call_deadline`) with its own
reason `deadline` and message "the call's deadline passed
(grpc-timeout)"; `requested` checks both, the earlier one first. A
token's waits (`stream.Buffer.put`) wait until the earlier of the two
(`Cancel.wakeAt`). The server sets `Session.call_deadline` under the
entry's `call_lock` around every statement it runs (statement queries,
prepared queries, updates, ingest, metadata answers); `Session.run`
copies it into the token. `DoGet` of a bound query moves the query's
token deadline to the `DoGet` call's (`Query.limitTo`), since the
`GetFlightInfo` that bound it has ended; its sends wait at most until
the deadline too (D3). A failure of category `cancelled` while the
call's deadline has passed is answered `DEADLINE_EXCEEDED`, everything
else `cancelled` stays `CANCELLED`.

### D2. `CancelFlightInfo` (decision 13)

The action's body is a `CancelFlightInfoRequest` (field 1: the
`FlightInfo`); the ticket of its first endpoint is unpacked as for
`DoGet`. The entry keeps the tickets being streamed
(`Entry.streaming`, ticket number to `*Query`, under `results_lock`,
added by `DoGet` before the query starts and removed before it is
released). So under `results_lock`:

- a held ticket: removed and released after the lock; `CANCELLED`;
- a streaming one: `Query.cancelByClient` requests `client` on its token
  and wakes its buffer; `CANCELLING` (it stops at its next check, and
  its `DoGet` ends with `CANCELLED`);
- the ticket of `CommandGetSqlInfo` or a metadata command (nothing is
  held): `NOT_CANCELLABLE`;
- anything else: `NOT_FOUND`, as `DoGet` of that ticket would be.

The result is `CancelFlightInfoResult` (field 1, the `CancelStatus`)
in one `Result`, as Arrow's servers send it.

### D3. A stream its client does not read (decision 14)

A client that stops reading stops granting HTTP/2 flow-control window;
`Connection.sendData` then waits on the connection's condition forever,
the call task with it, and the query's producer waits in
`stream.Buffer.put` behind it. `Stream` gets `stall_ns` (0: wait
forever) and `deadline` (a call deadline, D1); `sendData` waits for
window at most until the earlier of "now + `stall_ns`" (counted from
each wait's start, so any window granted resets it) and `deadline`. On
timeout the stream is reset (`RST_STREAM` with `CANCEL`) and the send
fails with `StreamClosed`, so the call ends and its `Query.deinit`
cancels the producer. The server sets `stall_ns` from `stream_timeout`
for every call; a client of ours (`--connect`) sets nothing.

The status the client sees: it no longer reads, so nothing reaches it;
a client that resumes reading sees the stream reset (`CANCEL`), which
gRPC clients report as `CANCELLED`. The spec states the reset.

### D4. Tickets and idle sessions expire (decision 14)

Held results get the time they were held (`Entry.Held` gains `since`).
Entries get `last_active` (awake clock, nanoseconds, atomic), set by
`acquire` and `release`. A task of the server (`Server.expireLoop`,
started by `start` with the acceptors, ended by `stop` through an
`Io.Event`) runs `Registry.expire` every 250 ms:

- each entry's held results older than `ticket_timeout` are removed
  under `results_lock` and released after it;
- an entry without a running call (only the registry's reference) whose
  `last_active` is older than `idle_session_timeout` is closed (its
  token removed; destroyed, which rolls back its transaction and frees
  its handles).

Entries are collected with a reference under the registry's lock and
handled after it, so no lock is held while a query is released.
Expiry is therefore at most about a quarter second late. A call with
an expired token gets `UNAUTHENTICATED` with the message of an unknown
token, which now says that a token whose session has ended is unknown
and to sign in again with a `Handshake`. `Entry.closing` marks the idle
entries during the pass, so that each entry is referenced once.

### D5. Settings (decision 14, 19)

Four global settings (`settings.zig`), saved like other globals and
accepted in the config file:

| Setting | Default | Parsed as | `current_setting` |
|---|---|---|---|
| `ticket_timeout` | `5min` | `statement_timeout`'s units, `0` off | `BIGINT` ms |
| `stream_timeout` | `5min` | same | `BIGINT` ms |
| `idle_session_timeout` | `1h` | same | `BIGINT` ms |
| `max_sessions` | `100` | an integer from 1 to 1,000,000 | `BIGINT` |

`idle_session_timeout` is PostgreSQL's name (default off there, from
documentation); ours is on, since a server may listen beyond localhost.
The server reads them often and from tasks that must not wait for the
database lock (a writing statement holds it to its end), so the
`Database` keeps their effective values in atomics (`Database.limits`),
refreshed by `applyServerLimits` wherever `applyMemoryLimit` runs
(after `init`, the config file, opening a directory, and every `SET
GLOBAL`/`RESET GLOBAL`).

### D6. Sign-in delays (decision 17)

`Registry.attempts` maps a client's host (the address without its
port; `[::1]:5` → `::1`; no address: one shared key) to its failure
count and the time of its last failure. A `Handshake`:

1. forgets the record if its last failure is 10 minutes old or more;
2. with 3 or more failures, sleeps `min(1 s × 2^(failures − 3), 30 s)`
   before anything else (`Registry.delayFor`);
3. checks the password; a failure counts up, a success removes the
   record.

The sleep happens before the check, so parallel attempts from one
address all wait, and successful ones too (an address that guessed
wrong three times waits even with the right password; it is the
attacker's address that pays, and an admin who mistyped waits a
second). No account is locked (decision 17). The map is pruned of
records 10 minutes old by `expire`, so it holds only addresses that
failed recently. `delay_unit_ns` (1 s) is a field so tests can shorten
it; the doubling and the cap are tested on `delayFor` directly.

Comparison (from documentation): MySQL's `connection_control` delays
connections after a threshold of failures, growing per failure, and
also offers `FAILED_LOGIN_ATTEMPTS` account locking; PostgreSQL's
`auth_delay` waits a fixed time after each failure; ClickHouse has none.

### D7. Password checks at once, and `max_sessions` (decisions 18, 19)

`Registry.checks` is an `Io.Semaphore` with 4 permits around
`Credentials.check`, so at most 4 × 19 MiB of Argon2id memory is in use
for sign-ins. `max_sessions` is checked before the password (no work
for a refused sign-in) and again under the registry's lock when the
entry is added (a race between two sign-ins at the last place); beyond
it the `Handshake` fails with `RESOURCE_EXHAUSTED` and "too many
sessions: max_sessions is <n>", with a hint to close sessions or raise
the setting. It counts Flight SQL sessions only, not the local CLI's.
Lowering it ends no session.

### D8. Prepared statement handles (decision 16)

Unchanged: a handle lives until `ClosePreparedStatement` or the end of
its session, so an idle session's handles end with it.

## Risks / Trade-offs

- **Socket writes.** A client that grants a large window but does not
  read fills the socket's buffers, and the server's write then blocks in
  the kernel, holding the connection's write lock; `stream_timeout` does
  not cover that wait (std's blocking socket writes treat `EAGAIN` from
  a send timeout as a bug, so `SO_SNDTIMEO` cannot be used). Clients
  grant at most a few MiB (grpc-go grows its window up to 16 MiB), so
  the producer still stops at the buffer limit. Neither `KILL SESSION`
  nor `idle_session_timeout` closes a connection, only its sessions.
  Recorded as an open point under "Server limits" in `ROADMAP.md`.
- **A reset cuts a message.** Found while testing: a stream reset in the
  middle of a gRPC message made our client's `grpc.end` fail with
  `MalformedReply`; it now answers `UNAVAILABLE` ("stream reset") with
  the messages before the cut, as for a reset without trailers.
- **Delays by address.** Clients behind one NAT share a record; one of
  them guessing slows the others' sign-ins, never their sessions.
