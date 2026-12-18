"""flight-sql spec, Client compatibility: the scenario "ADBC from Python".

Steps 16.1, 16.3.2, 16.4 and 16.5 serve statement queries, parameters
and update counts ("ADBC parameters"), metadata ("ADBC metadata") and
bulk ingest ("ADBC ingest").

Run by scripts/compat.sh: python adbc_test.py <port> <password>
"""

import datetime
import decimal
import sys

import adbc_driver_flightsql.dbapi as flight_sql
import pyarrow as pa

port, password = sys.argv[1], sys.argv[2]
# Optional: a CA file, which means TLS (server spec, "TLS"; change tls-serve).
ca = sys.argv[3] if len(sys.argv) > 3 else None

QUERY = (
    "SELECT id, name, CAST(1.5 AS DOUBLE), CAST(1.25 AS DECIMAL(5,2)), true, "
    "DATE '2024-01-02', TIMESTAMP '2024-01-02 03:04:05', [1, 2], "
    "CAST(NULL AS INTEGER) FROM p"
)


def statement_queries(conn):
    """Scenario: ADBC from Python (step 16.1)."""
    with conn.cursor() as cur:
        cur.execute("CREATE TABLE p (id INTEGER, name VARCHAR)")
        cur.execute("INSERT INTO p VALUES (1, 'alice')")

    with conn.cursor() as cur:
        cur.execute(QUERY)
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
                [1, 2],
                None,
            )
        ]
        assert rows == expected, rows

        cur.execute(QUERY)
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


def parameters(conn):
    """Scenario: ADBC parameters (step 16.3.2)."""
    with conn.cursor() as cur:
        cur.execute("INSERT INTO p VALUES (?, ?)", (2, "bob"))
        assert cur.rowcount == 1, cur.rowcount
        cur.execute("SELECT name FROM p WHERE id = ?", (2,))
        assert cur.fetchall() == [("bob",)]
        cur.executemany("INSERT INTO p VALUES (?, ?)", [(3, "carol"), (4, "dave")])
        cur.execute("SELECT count(*) FROM p")
        assert cur.fetchone()[0] == 4


def metadata(conn):
    """Scenario: ADBC metadata (step 16.4)."""
    with conn.cursor() as cur:
        cur.execute("CREATE TABLE k (id INTEGER PRIMARY KEY, note VARCHAR NOT NULL)")
    objects = conn.adbc_get_objects(
        depth="all", catalog_filter="scratchdb", db_schema_filter="public"
    ).read_all().to_pylist()
    catalogs = {c["catalog_name"]: c for c in objects}
    assert list(catalogs) == ["scratchdb"], objects
    schemas = {s["db_schema_name"]: s for s in catalogs["scratchdb"]["catalog_db_schemas"]}
    assert list(schemas) == ["public"], schemas
    tables = {t["table_name"]: t for t in schemas["public"]["db_schema_tables"]}
    assert {"p", "k"} <= set(tables), tables
    columns = [c["column_name"] for c in tables["k"]["table_columns"]]
    assert columns == ["id", "note"], columns

    schema = conn.adbc_get_table_schema("k")
    assert schema.field("id").type == pa.int32() and not schema.field("id").nullable, schema
    assert schema.field("note").type == pa.string() and not schema.field("note").nullable, schema

    types = conn.adbc_get_table_types()
    assert types == ["SYSTEM TABLE", "TABLE", "VIEW"], types


def ingest(conn):
    """Scenario: ADBC ingest."""
    data = pa.table(
        {
            "id": pa.array([1, 2, 3], pa.int64()),
            "name": pa.array(["a", "b", None], pa.string()),
        }
    )

    def count(cur, table):
        cur.execute(f"SELECT count(*) FROM {table}")
        return cur.fetchone()[0]

    with conn.cursor() as cur:
        assert cur.adbc_ingest("ing", data, mode="create") == 3
        assert cur.adbc_ingest("ing", data, mode="append") == 3
        assert count(cur, "ing") == 6
        assert cur.adbc_ingest("ing", data, mode="replace") == 3
        assert count(cur, "ing") == 3
        assert cur.adbc_ingest("ing2", data, mode="create_append") == 3
        assert cur.adbc_ingest("ing2", data, mode="create_append") == 3
        assert count(cur, "ing2") == 6
        try:
            cur.adbc_ingest("ing", data, mode="create")
        except Exception as e:  # the driver's DB-API error class
            assert "already exists" in str(e), e
        else:
            raise AssertionError("ingest with mode create into an existing table did not fail")
        nested = pa.table(
            {
                "s": pa.array(["x"], pa.large_string()),
                "l": pa.array([[1, 2]], pa.list_(pa.int64())),
                "p": pa.array([{"x": 5}], pa.struct([("x", pa.int64())])),
            }
        )
        assert cur.adbc_ingest("nest", nested, mode="create") == 1
        cur.execute("SELECT * FROM nest")
        assert cur.fetchall() == [("x", [1, 2], {"x": 5})], "nest"


db_kwargs = {"username": "scratchdb", "password": password}
if ca is not None:
    with open(ca) as f:
        db_kwargs["adbc.flight.sql.client_option.tls_root_certs"] = f.read()
scheme = "grpc+tls" if ca is not None else "grpc"

with flight_sql.connect(
    f"{scheme}://127.0.0.1:{port}",
    db_kwargs=db_kwargs,
) as conn:
    statement_queries(conn)
    parameters(conn)
    metadata(conn)
    ingest(conn)

print("adbc: ok" + (" (TLS)" if ca is not None else ""))
