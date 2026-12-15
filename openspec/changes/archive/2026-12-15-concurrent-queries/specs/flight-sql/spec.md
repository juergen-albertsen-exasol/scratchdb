## MODIFIED Requirements

### Requirement: Flight SQL over gRPC
The server SHALL speak Arrow Flight SQL: the gRPC service
`arrow.flight.protocol.FlightService` over HTTP/2 without TLS (clients
connect to `grpc://127.0.0.1:<port>`; HTTP/2 with prior knowledge, no
upgrade from HTTP/1.1), with Flight SQL commands packed as
`google.protobuf.Any` in `FlightDescriptor`s, tickets and actions, and
results as Arrow IPC streams in `FlightData` messages.

Each connection SHALL be served independently: several clients SHALL be
connected at the same time, each with its own calls, and their
queries SHALL run at the same time, and no statement of a client SHALL
wait for another client's running query (see query-execution, "Queries
of several sessions run at the same time"); statements that write run
one at a time. A connection that breaks the protocol (bytes that are no
HTTP/2, a malformed frame or header block) SHALL be closed without
affecting other connections. A request message larger than 256 MiB
SHALL fail with `RESOURCE_EXHAUSTED`.

#### Scenario: Two clients at once
- **WHEN** clients A and B connect and authenticate, A executes `CREATE TABLE t AS SELECT 1 AS a`, B executes `INSERT INTO t VALUES (2)`, and A executes `SELECT sum(a) AS s FROM t`
- **THEN** A receives the single row `3`

#### Scenario: A connection that is no HTTP/2
- **WHEN** a client connects and sends `GET / HTTP/1.1\r\nHost: x\r\n\r\n`, and a second client then connects, authenticates and executes `SELECT 1 AS a`
- **THEN** the server closes the first connection, and the second client receives the single row `1`

#### Scenario: A request too large
- **WHEN** a client sends a `GetFlightInfo` whose gRPC message is 300 MiB long
- **THEN** the call fails with `RESOURCE_EXHAUSTED`, and the client's next `GetFlightInfo` for `SELECT 1 AS a` on the same connection succeeds

#### Scenario: A running query does not hold up another client
- **WHEN** clients A and B connect and authenticate, `CREATE TABLE t AS SELECT 1 AS a` is executed, A executes `SELECT sum(a) AS s FROM t`, held running by a test hook, and meanwhile B executes `INSERT INTO t VALUES (2)` and `SELECT sum(a) AS s FROM t`
- **THEN** B's statements complete while A's query runs and B receives the single row `3`; A then receives the single row `1`
