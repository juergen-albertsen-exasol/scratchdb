"""flight-sql spec, Client compatibility, scenarios "ADBC from Python",
"ADBC metadata" and "ADBC ingest".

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

    # Scenario: ADBC metadata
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

    # Scenario: ADBC ingest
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

print("adbc: ok")
