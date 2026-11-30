"""pg-wire spec, Client compatibility, scenario "psycopg".

Run by scripts/compat.sh: python psycopg_test.py <port> <password>
"""

import datetime
import decimal
import sys

import psycopg

port, password = sys.argv[1], sys.argv[2]

# Default (non-autocommit) mode: psycopg sends BEGIN before the first statement.
with psycopg.connect(
    host="127.0.0.1", port=port, user="scratchdb", password=password, dbname="scratchdb"
) as conn:
    with conn.cursor() as cur:
        cur.execute("CREATE TABLE p (id INTEGER, name VARCHAR)")
        cur.execute("INSERT INTO p VALUES (%s, %s)", (1, "alice"))
        assert cur.rowcount == 1, cur.rowcount
    conn.commit()

    with conn.cursor() as cur:
        cur.execute(
            "SELECT id, name, CAST(1.5 AS DOUBLE), CAST(1.25 AS DECIMAL(5,2)), true, "
            "DATE '2024-01-02', TIMESTAMP '2024-01-02 03:04:05', CAST(NULL AS INTEGER) "
            "FROM p WHERE id = %s",
            (1,),
        )
        row = cur.fetchone()
        expected = (
            1,
            "alice",
            1.5,
            decimal.Decimal("1.25"),
            True,
            datetime.date(2024, 1, 2),
            datetime.datetime(2024, 1, 2, 3, 4, 5),
            None,
        )
        assert row == expected, row

        try:
            cur.execute("SELECT foo")
        except psycopg.Error as e:
            assert e.sqlstate == "42704", e.sqlstate
        else:
            raise AssertionError("SELECT foo did not fail")
    conn.rollback()

    # Binary parameters and results (psycopg's binary mode).
    with conn.cursor(binary=True) as cur:
        cur.execute("SELECT name FROM p WHERE id = %b", (1,))
        assert cur.fetchone() == ("alice",)

print("psycopg: ok")
