#!/usr/bin/env bash
# Client compatibility tests (pg-wire and flight-sql specs, "Client
# compatibility"): psql, psycopg 3 and pgjdbc over the Postgres wire protocol;
# ADBC (Python) and the Arrow Flight SQL JDBC driver over Flight SQL. Not part
# of `just check`: needs psql, uv and a JDK, and network access for the Python
# packages and the JDBC jars.
# A missing tool is a failure, so a green run means every client was tested.
set -euo pipefail
cd "$(dirname "$0")/.."

PGJDBC_VERSION=42.7.15
PGJDBC_SHA256=9776fca62dfc84f312d5c1aff9791f6f3cf56d518a8eca4a3a8dca7a95ef8881
# Arrow Flight SQL JDBC driver; Maven publishes SHA-1 only, this is the
# SHA-256 of the jar whose SHA-1 matched Maven's.
FLIGHT_JDBC_VERSION=20.0.0
FLIGHT_JDBC_SHA256=dcab7a551324d02bda3ebf2e4e5e29ec62f40d12eb561b8991e144a6bcc7a2a9
PASSWORD=compat-pw

missing=0
command -v psql >/dev/null 2>&1 || { echo "compat: psql not found (brew install libpq)" >&2; missing=1; }
command -v uv >/dev/null 2>&1 || { echo "compat: uv not found (brew install uv)" >&2; missing=1; }
java -version >/dev/null 2>&1 || { echo "compat: no Java runtime found (brew install openjdk)" >&2; missing=1; }
(( missing )) && exit 1

cargo build -q -p scratchdb
work=target/compat
mkdir -p "$work"

jar="$work/postgresql-$PGJDBC_VERSION.jar"
if [[ ! -f "$jar" ]]; then
  curl -sfL -o "$jar.part" \
    "https://repo1.maven.org/maven2/org/postgresql/postgresql/$PGJDBC_VERSION/postgresql-$PGJDBC_VERSION.jar"
  mv "$jar.part" "$jar"
fi
echo "$PGJDBC_SHA256  $jar" | shasum -a 256 -c --status || { echo "compat: checksum mismatch for $jar" >&2; rm -f "$jar"; exit 1; }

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

# Start a fresh server (each client gets an empty database) for one protocol
# (pg or flight; default pg) and set $port.
start_server() {
  stop_server
  local protocol=${1:-pg} label listen
  case $protocol in
    pg) label="Postgres wire protocol"; listen="pg=0,flight=off" ;;
    flight) label="Arrow Flight SQL"; listen="pg=off,flight=0" ;;
  esac
  local log="$work/serve.log"
  SCRATCHDB_PASSWORD=$PASSWORD target/debug/scratchdb serve --listen "$listen" 2>"$log" &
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

echo "==> psql"
start_server
out=$(psql "postgresql://scratchdb:$PASSWORD@127.0.0.1:$port/scratchdb" -c "SELECT 1 + 2 AS three")
grep -q three <<<"$out" && grep -q " 3" <<<"$out" || { echo "compat: unexpected psql output: $out" >&2; exit 1; }

# pg-catalog: \dt and \d (pg-wire spec "Client compatibility").
url="postgresql://scratchdb:$PASSWORD@127.0.0.1:$port/scratchdb"
expect() { # expect <description> <output> <extended regex>...
  local what=$1 out=$2; shift 2
  for pattern in "$@"; do
    grep -Eq -- "$pattern" <<<"$out" || { echo "compat: psql $what: no match for '$pattern' in:" >&2; echo "$out" >&2; exit 1; }
  done
}
out=$(psql "$url" -c '\dt' 2>&1)
expect '\dt (empty)' "$out" 'Did not find any (tables|relations)'
psql "$url" -q -c "CREATE TABLE t (id INTEGER NOT NULL, name VARCHAR)" -c "CREATE VIEW v AS SELECT id FROM t" \
  -c "CREATE SCHEMA s" -c "CREATE TABLE s.u (a INTEGER)"
out=$(psql "$url" -c '\dt')
expect '\dt' "$out" '^ *public *\| *t *\| *table *\| *scratchdb *$'
if grep -Eq '\| *(v|u) *\|' <<<"$out"; then echo "compat: psql \\dt lists v or s.u:" >&2; echo "$out" >&2; exit 1; fi
out=$(psql "$url" -c '\d t')
expect '\d t' "$out" 'Table "public\.t"' '^ *id *\| *integer *\| *\| *not null' '^ *name *\| *character varying *\|'
out=$(psql "$url" -c '\d nope' 2>&1 || true)
expect '\d nope' "$out" 'Did not find any relation named "nope"'
echo "psql: ok"

echo "==> psycopg"
start_server
uv run --quiet --no-project --with 'psycopg[binary]>=3.2' python tests/compat/psycopg_test.py "$port" "$PASSWORD"

echo "==> pgjdbc"
start_server
java -cp "$jar" tests/compat/JdbcTest.java "$port" "$PASSWORD"

echo "==> ADBC (Flight SQL)"
start_server flight
uv run --quiet --no-project --with 'adbc-driver-flightsql>=1.13' --with pyarrow \
  python -W "ignore:Cannot disable autocommit" tests/compat/adbc_test.py "$port" "$PASSWORD"

echo "==> Flight SQL JDBC"
start_server flight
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
