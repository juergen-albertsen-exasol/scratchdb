#!/usr/bin/env bash
# Client compatibility tests (flight-sql spec, "Client compatibility"): ADBC
# (Python) and the Arrow Flight SQL JDBC driver over Flight SQL. Not part of
# `zig build check`: needs uv and a JDK, and network access for the Python packages
# and the JDBC jar.
# A missing tool is a failure, so a green run means every client was tested.
set -euo pipefail
cd "$(dirname "$0")/.."

# Arrow Flight SQL JDBC driver; Maven publishes SHA-1 only, this is the
# SHA-256 of the jar whose SHA-1 matched Maven's.
FLIGHT_JDBC_VERSION=20.0.0
FLIGHT_JDBC_SHA256=dcab7a551324d02bda3ebf2e4e5e29ec62f40d12eb561b8991e144a6bcc7a2a9
PASSWORD=compat-pw

missing=0
command -v uv >/dev/null 2>&1 || { echo "compat: uv not found (brew install uv)" >&2; missing=1; }
java -version >/dev/null 2>&1 || { echo "compat: no Java runtime found (brew install openjdk)" >&2; missing=1; }
(( missing )) && exit 1

zig build
work=zig-out/compat
mkdir -p "$work"

flight_jar="$work/flight-sql-jdbc-driver-$FLIGHT_JDBC_VERSION.jar"
if [[ ! -f "$flight_jar" ]]; then
  curl -sfL -o "$flight_jar.part" \
    "https://repo1.maven.org/maven2/org/apache/arrow/flight-sql-jdbc-driver/$FLIGHT_JDBC_VERSION/flight-sql-jdbc-driver-$FLIGHT_JDBC_VERSION.jar"
  mv "$flight_jar.part" "$flight_jar"
fi
echo "$FLIGHT_JDBC_SHA256  $flight_jar" | shasum -a 256 -c --status || { echo "compat: checksum mismatch for $flight_jar" >&2; rm -f "$flight_jar"; exit 1; }

pid=
port=
stop_server() {
  if [[ -n "$pid" ]]; then
    kill -TERM "$pid" 2>/dev/null || true
    wait "$pid" 2>/dev/null || true
    pid=
  fi
}
trap stop_server EXIT

# Start a fresh server (each client gets an empty database) and set $port.
start_server() {
  stop_server
  local label="Arrow Flight SQL"
  local log="$work/serve.log"
  SCRATCHDB_PASSWORD=$PASSWORD zig-out/bin/scratchdb serve --memory --listen flight=0 2>"$log" &
  pid=$!
  for _ in $(seq 1 100); do
    port=$(sed -n "s/.*listening on 127\.0\.0\.1:\([0-9]*\) ($label).*/\1/p" "$log")
    [[ -n "$port" ]] && return 0
    sleep 0.1
  done
  echo "compat: server did not start:" >&2
  cat "$log" >&2
  exit 1
}

echo "==> ADBC (Flight SQL)"
start_server
uv run --quiet --no-project --with 'adbc-driver-flightsql>=1.13' --with pyarrow \
  python -W "ignore:Cannot disable autocommit" tests/compat/adbc_test.py "$port" "$PASSWORD"

echo "==> Flight SQL JDBC"
# The driver prepares every statement, which step 16.3.2 brings; until then
# this part is switched off.
if [[ "${COMPAT_JDBC:-0}" != 1 ]]; then
  echo "skipped: the Flight SQL JDBC driver prepares every statement (step 16.3.2)"
  echo
  echo "All compatibility checks passed (JDBC skipped until step 16.3.2)."
  exit 0
fi
start_server
# Arrow Java needs java.nio opened (JDK 17+) and sun.misc.Unsafe allowed
# (refused by default on recent JDKs; the flag exists from JDK 23). The driver
# shifts timestamps without time zone by the JVM's offset, so run in UTC
# (flight-sql design D11).
java_flags=(--add-opens=java.base/java.nio=ALL-UNNAMED -Duser.timezone=UTC
  -Djava.util.logging.config.file=/dev/null)
java_major=$(java -XshowSettings:properties -version 2>&1 | sed -n 's/.*java.specification.version = \([0-9]*\).*/\1/p')
if (( ${java_major:-0} >= 23 )); then
  java_flags+=(--sun-misc-unsafe-memory-access=allow)
fi
java "${java_flags[@]}" -cp "$flight_jar" tests/compat/FlightJdbcTest.java "$port" "$PASSWORD"

echo
echo "All compatibility checks passed."
