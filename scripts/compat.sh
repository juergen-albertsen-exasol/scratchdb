#!/usr/bin/env bash
# Client compatibility tests for the Postgres wire server (pg-wire spec,
# "Client compatibility"): psql, psycopg 3, pgjdbc. Not part of `just check`:
# needs psql, uv and a JDK, and network access for psycopg and the JDBC jar.
# A missing tool is a failure, so a green run means every client was tested.
set -euo pipefail
cd "$(dirname "$0")/.."

PGJDBC_VERSION=42.7.15
PGJDBC_SHA256=9776fca62dfc84f312d5c1aff9791f6f3cf56d518a8eca4a3a8dca7a95ef8881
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
  local log="$work/serve.log"
  SCRATCHDB_PASSWORD=$PASSWORD target/debug/scratchdb serve --pg-port 0 2>"$log" &
  pid=$!
  for _ in $(seq 1 100); do
    port=$(sed -n 's/.*listening on 127\.0\.0\.1:\([0-9]*\).*/\1/p' "$log")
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

echo
echo "All compatibility checks passed."
