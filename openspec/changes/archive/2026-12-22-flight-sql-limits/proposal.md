## Why

Since step 18.5 a server may listen beyond localhost, and step 19.2 made
it possible to watch and stop what runs. What is still missing are the
limits a server needs against clients that misbehave, whether by
accident or on purpose: a client that never reads its ticket or its
stream, a session left open forever, a deadline the client set and the
server ignores, password guessing, and a flood of sign-ins that each
cost 19 MiB of Argon2id memory. This change is step 19.3 ("Server
limits" under "Decided" in `ROADMAP.md`, decisions 12 to 19).

## What Changes

- **Call deadlines.** The gRPC header `grpc-timeout` gives a call a
  deadline. Every statement the call runs (and a bound query that
  `DoGet` streams) stops at it with `cancelled`, "the call's deadline
  passed (grpc-timeout)", answered `DEADLINE_EXCEEDED`;
  `statement_timeout` still applies, and the earlier of the two wins.
- **`CancelFlightInfo`.** The action takes a `FlightInfo` the server
  gave: a ticket not yet redeemed is dropped (`CANCELLED`, a later
  `DoGet` gets `NOT_FOUND`), a stream that runs stops (`CANCELLING`; its
  `DoGet` ends with `CANCELLED`, "the statement was cancelled by its
  client"); a ticket the token does not hold is `NOT_FOUND`.
- **Expiry, as global settings on by default** (Flight SQL sessions
  only):
  - `ticket_timeout` (`5min`): a ticket never redeemed is dropped,
  - `stream_timeout` (`5min`): a result stream whose client reads
    nothing for that long ends with `DEADLINE_EXCEEDED`,
  - `idle_session_timeout` (`1h`): a session without a call for that
    long ends: its transaction is rolled back, its token refused.
  They take the units of `statement_timeout`; `0` turns one off.
- **Sign-in limits.**
  - Per client address, the first three failed sign-ins within 10 minutes
    are answered at once; after that every attempt from the address
    waits first, 1 second after the third failure, twice as long after
    each further one, at most 30 seconds. A success, or 10 minutes
    without a failure, resets it. No account is ever locked.
  - At most 4 password checks run at once; others wait.
  - The global setting `max_sessions` (default 100) caps Flight SQL
    sessions; a `Handshake` beyond it fails with `RESOURCE_EXHAUSTED`.
- Prepared statement handles keep living as long as their session
  (unchanged, now stated), so they end with an idle session.

## Capabilities

### New Capabilities

(none)

### Modified Capabilities

- `flight-sql`: call deadlines, `CancelFlightInfo`, expiring tickets,
  streams and sessions, sign-in limits.
- `sql-admin`: the settings `ticket_timeout`, `stream_timeout`,
  `idle_session_timeout` and `max_sessions`; they appear in `SHOW ALL`,
  `information_schema.settings` and `current_setting`.

## Impact

- `src/wire/http2.zig`: a send that waits for flow-control window gives
  up after the stream's stall time or deadline and resets the stream.
- `src/server/`: `grpc-timeout`, `CancelFlightInfo`, the registry's
  expiry task, sign-in delays, the check gate, `max_sessions`.
- `src/exec/cancel.zig`: a second deadline, the call's, with its own
  reason; `src/session/session.zig`: `Session.call_deadline`, limits as
  atomics in `Database`; `src/session/settings.zig`: four settings.
- No new dependency.
