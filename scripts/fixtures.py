# /// script
# requires-python = ">=3.10"
# dependencies = ["pyarrow==26.0.0"]
# ///
"""Writes the Parquet test fixtures into the directory given as argument.

Run through `zig build fixtures` (uv run --script scripts/fixtures.py testdata).
Every fixture is described in testdata/README.md; the parquet-reader specs
name their schemas and rows. Unless a fixture says otherwise it is written with
PLAIN encoding, data page v1 and Snappy compression.
"""

import decimal
import pathlib
import sys

import pyarrow as pa
import pyarrow.parquet as pq

D = decimal.Decimal

PLAIN = dict(
    use_dictionary=False,
    compression="snappy",
    data_page_version="1.0",
    store_decimal_as_integer=True,
)


def write(out: pathlib.Path, name: str, table: pa.Table, **options) -> None:
    path = out / name
    path.parent.mkdir(parents=True, exist_ok=True)
    pq.write_table(table, path, **{**PLAIN, **options})


def people_schema() -> pa.Schema:
    return pa.schema(
        [
            pa.field("id", pa.int32(), nullable=False),
            pa.field("name", pa.string()),
            pa.field("age", pa.int32()),
        ]
    )


def people() -> pa.Table:
    return pa.table(
        {"id": [1, 2, 3], "name": ["alice", "bob", "carol"], "age": [34, None, 27]},
        schema=people_schema(),
    )


def types() -> pa.Table:
    return pa.table(
        {
            "b": pa.array([True, False, None], pa.bool_()),
            "i": pa.array([-(2**31), 2**31 - 1, None], pa.int32()),
            "l": pa.array([-(2**63), 2**63 - 1, None], pa.int64()),
            "d": pa.array([-1.5, 2.25, None], pa.float64()),
            "s": pa.array(["", "a string longer than twelve bytes", None], pa.string()),
            "d1": pa.array([D("-999.99"), D("123.45"), None], pa.decimal128(5, 2)),
            "d2": pa.array([D("-12345678901234.5678"), D("0.0001"), None], pa.decimal128(18, 4)),
            "d3": pa.array(
                [D("-1234567890123456789012345678.0123456789"), D("0.0000000001"), None],
                pa.decimal128(38, 10),
            ),
        }
    )


def events() -> pa.Table:
    schema = pa.schema([pa.field("id", pa.int64(), nullable=False), pa.field("ts", pa.timestamp("us"))])
    return pa.table({"id": [1, 2], "ts": [pa.scalar(1704067200000000, pa.timestamp("us")).as_py(), None]}, schema=schema)


def bad_utf8() -> pa.Table:
    # "ok", then the bytes ff fe; from_buffers skips UTF-8 validation.
    offsets = pa.py_buffer((0).to_bytes(4, "little") + (2).to_bytes(4, "little") + (4).to_bytes(4, "little"))
    values = pa.py_buffer(b"ok\xff\xfe")
    return pa.table({"s": pa.Array.from_buffers(pa.string(), 2, [None, offsets, values])})


def many_rows() -> pa.Table:
    n = list(range(5000))
    s = [
        None if i % 7 == 0 else f"value {i}" + (" with a long tail" if i % 3 == 0 else "")
        for i in n
    ]
    schema = pa.schema([pa.field("n", pa.int64(), nullable=False), pa.field("s", pa.string())])
    return pa.table({"n": n, "s": s}, schema=schema)


def sales(rows) -> pa.Table:
    return pa.table(
        {"region": [r for r, _ in rows], "amount": [a for _, a in rows]},
        schema=pa.schema([pa.field("region", pa.string()), pa.field("amount", pa.int32())]),
    )


def corrupt() -> bytes:
    # Magic at both ends; the footer starts a FileMetaData (field 1, version
    # = 1; field 2, a list of 4 schema elements) and then ends.
    footer = bytes([0x15, 0x02, 0x19, 0x4C])
    return b"PAR1" + footer + len(footer).to_bytes(4, "little") + b"PAR1"


def main() -> None:
    if len(sys.argv) != 2:
        sys.exit("usage: fixtures.py <output directory>")
    out = pathlib.Path(sys.argv[1])
    out.mkdir(parents=True, exist_ok=True)

    write(out, "people.parquet", people())
    write(out, "empty.parquet", people().slice(0, 0))
    write(out, "upper_ext.PARQUET", people())
    write(out, "people_uncompressed.parquet", people(), compression="none")
    write(out, "people_dictionary.parquet", people(), use_dictionary=True)
    write(out, "people_brotli.parquet", people(), compression="brotli")
    write(out, "types.parquet", types())
    write(out, "events.parquet", events())
    write(out, "bad_utf8.parquet", bad_utf8())
    write(out, "many_rows.parquet", many_rows(), row_group_size=3000, data_page_size=1024, write_batch_size=128)
    write(out, "sales/part-0.parquet", sales([("eu", 10), ("us", 20)]))
    write(out, "sales/part-1.parquet", sales([("eu", 5)]))
    (out / "not_parquet.parquet").write_bytes(b"this is plain text, not a Parquet file\n")
    (out / "corrupt.parquet").write_bytes(corrupt())


if __name__ == "__main__":
    main()
