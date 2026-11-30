"""flight-sql spec, Client compatibility, scenario "ADBC from Python".

Run by scripts/compat.sh: python adbc_test.py <port> <password>
"""

import datetime
import decimal
import sys

import adbc_driver_flightsql.dbapi as flight_sql
import pyarrow as pa

port, password = sys.argv[1], sys.argv[2]

QUERY = (
    "SELECT id, name, CAST(1.5 AS DOUBLE), CAST(1.25 AS DECIMAL(5,2)), true, "
    "DATE '2024-01-02', TIMESTAMP '2024-01-02 03:04:05', CAST(NULL AS INTEGER) "
    "FROM p WHERE id = ?"
)

with flight_sql.connect(
    f"grpc://127.0.0.1:{port}",
    db_kwargs={"username": "scratchdb", "password": password},
) as conn:
    with conn.cursor() as cur:
        cur.execute("CREATE TABLE p (id INTEGER, name VARCHAR)")
        cur.execute("INSERT INTO p VALUES (?, ?)", (1, "alice"))
        assert cur.rowcount == 1, cur.rowcount
    conn.commit()

    with conn.cursor() as cur:
        cur.execute(QUERY, (1,))
        rows = cur.fetchall()
        expected = [
            (
                1,
                "alice",
                1.5,
                decimal.Decimal("1.25"),
                True,
                datetime.date(2024, 1, 2),
                datetime.datetime(2024, 1, 2, 3, 4, 5),
                None,
            )
        ]
        assert rows == expected, rows

        cur.execute(QUERY, (1,))
        table = cur.fetch_arrow_table()
        assert table.num_rows == 1, table
        assert table.schema.field("name").type == pa.string(), table.schema

        try:
            cur.execute("SELECT foo")
            cur.fetchall()
        except Exception as e:  # the driver's DB-API error class
            assert "Error [binding]:" in str(e), e
        else:
            raise AssertionError("SELECT foo did not fail")

print("adbc: ok")
