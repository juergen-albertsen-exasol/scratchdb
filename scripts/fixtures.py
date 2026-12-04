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

import datetime
import decimal
import pathlib
import sys

import pyarrow as pa
import pyarrow.parquet as pq

D = decimal.Decimal
# Negating the 38-digit extremes must not round them.
decimal.getcontext().prec = 80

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


def nan() -> pa.Table:
    return pa.table({"id": pa.array([1, 2, 3], pa.int32()), "d": pa.array([1.5, float("nan"), None], pa.float64())})


def events() -> pa.Table:
    schema = pa.schema([pa.field("id", pa.int64(), nullable=False), pa.field("ts", pa.timestamp("us"))])
    return pa.table({"id": [1, 2], "ts": [pa.scalar(1704067200000000, pa.timestamp("us")).as_py(), None]}, schema=schema)


EPOCH = datetime.date(1970, 1, 1)


def days(y: int, m: int, d: int) -> int:
    return (datetime.date(y, m, d) - EPOCH).days


def micros(y: int, m: int, d: int, hh: int = 0, mm: int = 0, ss: int = 0, us: int = 0) -> int:
    return days(y, m, d) * 86_400_000_000 + ((hh * 60 + mm) * 60 + ss) * 1_000_000 + us


def tod_micros(hh: int, mm: int, ss: int, us: int = 0) -> int:
    return ((hh * 60 + mm) * 60 + ss) * 1_000_000 + us


def temporal() -> pa.Table:
    # Raw integers, so values beyond Python's datetime precision stay exact.
    return pa.table(
        {
            "d": pa.array([days(2024, 1, 15), days(1, 1, 1), None], pa.date32()),
            "t_ms": pa.array([tod_micros(10, 0, 1, 500_000) // 1000, 0, None], pa.time32("ms")),
            "t_us": pa.array([tod_micros(10, 0, 1, 500_000), tod_micros(23, 59, 59, 999_999), None], pa.time64("us")),
            "t_ns": pa.array([tod_micros(10, 0, 1, 500_000) * 1000 + 500, tod_micros(23, 59, 59, 999_999) * 1000 + 500, None], pa.time64("ns")),
            "ts_ms": pa.array([micros(2024, 1, 15, 10, 0, 0, 123_000) // 1000, micros(9999, 12, 31, 23, 59, 59, 999_000) // 1000, None], pa.timestamp("ms")),
            "ts_us": pa.array([micros(2024, 1, 15, 10, 0, 0, 123_456), micros(1, 1, 1), None], pa.timestamp("us")),
            "ts_ns": pa.array([micros(2024, 1, 15, 10, 0, 0, 123_456) * 1000 + 789, -500, None], pa.timestamp("ns")),
            "ts_utc": pa.array([micros(2024, 1, 15, 10), micros(2024, 1, 15, 11), None], pa.timestamp("us", tz="UTC")),
        }
    )


def temporal_range() -> pa.Table:
    return pa.table(
        {
            "d": pa.array([days(2024, 1, 1), days(9999, 12, 31) + 1], pa.date32()),
            "ts": pa.array([micros(2024, 1, 1), micros(1, 1, 1) - 1], pa.timestamp("us")),
        }
    )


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


def encodings() -> tuple[pa.Table, dict]:
    """The `encodings` table and its write options: every column with a
    suffix uses the encoding the suffix names (see testdata/README.md)."""
    rows = range(1000)

    def i_of(n):
        if n % 11 == 0:
            return None
        return {1: -(2**31), 2: 2**31 - 1}.get(n, (n * 7919) % 20011 - 10005)

    def l_of(n):
        if n % 13 == 0:
            return None
        return {1: -(2**63), 2: 2**63 - 1}.get(n, ((n * 7919) % 20011 - 10005) * 1000000007)

    def s_of(n):
        if n % 7 == 0:
            return None
        if n == 4:
            return ""
        return f"customer-{n // 3:05d}" + ["", "-x", "-with a tail beyond twelve bytes"][n % 3]

    def x_of(n):
        i = i_of(n)
        if i is None:
            return None
        big = D("9999999999999999999999999999.9999999999")
        return {1: -big, 2: big}.get(n, i * D("123456789.0123456789"))

    def y_of(n):
        i = i_of(n)
        if i is None:
            return None
        return {1: D("-9999999.99"), 2: D("9999999.99")}.get(n, D(i) / 100)

    stems = {
        "i": (pa.int32(), i_of, ["delta", "bss", "dict"]),
        "l": (pa.int64(), l_of, ["delta", "bss", "dict"]),
        "d": (pa.float64(), lambda n: None if n % 17 == 0 else n * 0.25 - 100, ["bss", "dict"]),
        "s": (pa.string(), s_of, ["dlba", "dba", "dict"]),
        "b": (pa.bool_(), lambda n: None if n % 5 == 0 else n % 3 == 0, ["rle"]),
        "x": (pa.decimal128(38, 10), x_of, ["bss", "dba", "dict"]),
        "y": (pa.decimal128(9, 2), y_of, ["delta", "bss", "dict"]),
    }
    names = {
        "delta": "DELTA_BINARY_PACKED",
        "dlba": "DELTA_LENGTH_BYTE_ARRAY",
        "dba": "DELTA_BYTE_ARRAY",
        "bss": "BYTE_STREAM_SPLIT",
        "rle": "RLE",
    }
    fields = [pa.field("n", pa.int64(), nullable=False)]
    columns = {"n": list(rows)}
    dictionary = []
    encoding = {"n": "PLAIN"}
    for stem, (t, f, suffixes) in stems.items():
        values = [f(n) for n in rows]
        for suffix in [None, *suffixes]:
            name = stem if suffix is None else f"{stem}_{suffix}"
            fields.append(pa.field(name, t))
            columns[name] = values
            if suffix == "dict":
                dictionary.append(name)
            else:
                encoding[name] = names.get(suffix, "PLAIN")
    r_values = [None if n % 5 == 0 else ["eu", "us", "apac"][n % 3] for n in rows]
    fields.append(pa.field("r_dict", pa.string()))
    columns["r_dict"] = r_values
    dictionary.append("r_dict")
    options = dict(
        use_dictionary=dictionary,
        column_encoding=encoding,
        row_group_size=600,
        data_page_size=4096,
        write_batch_size=128,
        write_statistics=False,
    )
    return pa.table(columns, schema=pa.schema(fields)), options


def dictionary_fallback() -> pa.Table:
    n = list(range(3000))
    schema = pa.schema([pa.field("n", pa.int64(), nullable=False), pa.field("s", pa.string(), nullable=False)])
    return pa.table({"n": n, "s": [f"unique string number {i}" for i in n]}, schema=schema)


def one_column(name: str, values, t: pa.DataType, nullable: bool = True) -> pa.Table:
    return pa.table({name: pa.array(values, t)}, schema=pa.schema([pa.field(name, t, nullable=nullable)]))


GLOB = {
    "a.parquet": "a",
    "b.parquet": "b",
    "9.parquet": "9",
    "10.parquet": "10",
    "C.PARQUET": "C",
    ".hidden.parquet": "hidden",
    "_tmp/t.parquet": "tmp",
    ".dir/d.parquet": "dot dir",
    "special/[x].parquet": "brackets",
    "sub/s.parquet": "s",
    "sub/deep/x.parquet": "x",
}


def evolve_2024() -> pa.Table:
    schema = pa.schema(
        [
            pa.field("id", pa.int32(), nullable=False),
            pa.field("region", pa.string()),
            pa.field("amount", pa.decimal128(9, 2)),
        ]
    )
    return pa.table({"id": [1, 2], "region": ["eu", "us"], "amount": [D("10.50"), D("20.00")]}, schema=schema)


def evolve_2025() -> pa.Table:
    schema = pa.schema(
        [
            pa.field("id", pa.int64(), nullable=False),
            pa.field("Region", pa.string()),
            pa.field("amount", pa.decimal128(18, 4)),
            pa.field("currency", pa.string()),
        ]
    )
    return pa.table({"id": [3], "Region": ["eu"], "amount": [D("5.1234")], "currency": ["EUR"]}, schema=schema)


def pruning() -> pa.Table:
    n = list(range(2000))
    schema = pa.schema(
        [
            pa.field("n", pa.int64(), nullable=False),
            pa.field("s", pa.string()),
            pa.field("d", pa.float64()),
            pa.field("x", pa.decimal128(38, 10)),
            pa.field("b", pa.bool_()),
            pa.field("z", pa.int32()),
            pa.field("t", pa.int16()),
            pa.field("u", pa.uint32()),
            pa.field("ul", pa.uint64()),
            pa.field("f", pa.float32()),
            pa.field("dt", pa.date32()),
            pa.field("ts", pa.timestamp("ms")),
            pa.field("tm", pa.time64("us")),
        ]
    )
    return pa.table(
        {
            "n": n,
            "s": [f"v{i:05d}" for i in n],
            "d": [i * 0.5 for i in n],
            "x": [D(i) for i in n],
            "b": [i < 1000 for i in n],
            "z": [i if i < 1000 else None for i in n],
            "t": [i - 1000 for i in n],
            "u": [i + 2**31 for i in n],
            "ul": [i + 2**63 for i in n],
            "f": [i * 0.5 for i in n],
            "dt": [days(2024, 1, 1) + i for i in n],
            "ts": [micros(2024, 1, 1) // 1000 + i * 3_600_000 for i in n],
            "tm": [i * 1_000_000 for i in n],
        },
        schema=schema,
    )


def numeric() -> pa.Table:
    return pa.table(
        {
            "t": pa.array([-128, 127, None], pa.int8()),
            "s": pa.array([-32768, 32767, None], pa.int16()),
            "ut": pa.array([0, 255, None], pa.uint8()),
            "us": pa.array([0, 65535, None], pa.uint16()),
            "ui": pa.array([0, 2**32 - 1, None], pa.uint32()),
            "ul": pa.array([0, 2**64 - 1, None], pa.uint64()),
            "f": pa.array([-3.4028234663852886e38, 1.1, None], pa.float32()),
        }
    )


def ids(i: int) -> pa.Table:
    return one_column("id", [i], pa.int32())


def hive_sales(i: int) -> pa.Table:
    schema = pa.schema([pa.field("id", pa.int32()), pa.field("amount", pa.int64())])
    return pa.table({"id": [i], "amount": [i * 10]}, schema=schema)


# testdata/hive/: partitioned directories, each written as given (never by
# pyarrow's partitioned writer, so escapes and odd names stay exact). Paths
# map to the single `id INT32` value of their file.
HIVE_IDS = {
    "mixed/other/c.parquet": 3,
    "mixed/region=us/year=2026/d.parquet": 4,
    "mixed/year=2024/region=eu/a.parquet": 1,
    "mixed/year=2025/b.parquet": 2,
    "fname/filename=p/x.parquet": 1,
    "repeat/a=1/a=2/x.parquet": 1,
    "case/YEAR=2/x.parquet": 2,
    "case/Year=1/x.parquet": 1,
    "odd/=1/x.parquet": 1,
    "odd/k=a=b/x.parquet": 2,
    "types/int/n=-3/x.parquet": 2,
    "types/int/n=1/x.parquet": 1,
    "types/int/n=__HIVE_DEFAULT_PARTITION__/x.parquet": 3,
    "types/zero/m=01/x.parquet": 1,
    "types/zero/m=10/x.parquet": 2,
    "types/big/g=1/x.parquet": 1,
    "types/big/g=99999999999999999999/x.parquet": 2,
    "types/dec/d=1.5/x.parquet": 1,
    "types/dec/d=2/x.parquet": 2,
    "types/date/c=2024-01-15/x.parquet": 1,
    "types/ts/t=2024-01-15 10%3A30%3A00/x.parquet": 1,
    "types/ts/t=2024-01-16/x.parquet": 2,
    "types/baddate/c=2024-02-30/x.parquet": 1,
    "types/baddate/c=2024-02-28/x.parquet": 2,
    "types/nulls/k=__HIVE_DEFAULT_PARTITION__/x.parquet": 1,
    "text/v=a%2Fb%20c/x.parquet": 1,
    "text/v=%C3%A4/x.parquet": 2,
    "text/v=a%zz/x.parquet": 3,
    "text/v=a+b/x.parquet": 4,
    "text/v=%FF/x.parquet": 5,
    "text/v=/x.parquet": 6,
    "text/v=NULL/x.parquet": 7,
    "key/my%20key=1/x.parquet": 1,
}


def damage_row_group(path: pathlib.Path, row_group: int) -> None:
    """Overwrites the bytes of every column chunk of one row group with 0xAB;
    the footer (and its statistics) stays intact."""
    meta = pq.ParquetFile(path).metadata.row_group(row_group)
    data = bytearray(path.read_bytes())
    for c in range(meta.num_columns):
        col = meta.column(c)
        start = col.data_page_offset
        if col.has_dictionary_page and col.dictionary_page_offset:
            start = min(start, col.dictionary_page_offset)
        data[start : start + col.total_compressed_size] = b"\xab" * col.total_compressed_size
    path.write_bytes(bytes(data))


def thrift_varint(b: bytes, pos: int) -> tuple[int, int]:
    result = shift = 0
    while True:
        byte = b[pos]
        pos += 1
        result |= (byte & 0x7F) << shift
        shift += 7
        if byte & 0x80 == 0:
            return result, pos


def unknown_encoding(source: bytes, offset: int) -> bytes:
    """`source` with the value encoding of the data page header at `offset`
    rewritten from PLAIN (zigzag 0) to ALP (10, zigzag 20)."""
    pos, field = offset, 0
    path = []  # field ids of the enclosing structs
    while True:
        header = source[pos]
        pos += 1
        if header == 0:  # end of struct
            field = path.pop()
            continue
        delta, ftype = header >> 4, header & 0x0F
        if delta == 0:
            raise ValueError("long-form field header")
        field += delta
        if ftype == 12:  # struct
            path.append(field)
            field = 0
            continue
        if ftype not in (5, 6):  # i32, i64 varints only before the encoding
            raise ValueError(f"unexpected field type {ftype}")
        if path == [5] and field == 2:  # DataPageHeader.encoding
            if source[pos] != 0:
                raise ValueError("the page is not PLAIN")
            return source[:pos] + bytes([20]) + source[pos + 1 :]
        _, pos = thrift_varint(source, pos)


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
    write(out, "people_gzip.parquet", people(), compression="gzip")
    write(out, "people_zstd.parquet", people(), compression="zstd")
    table, options = encodings()
    write(out, "encodings.parquet", table, **options)
    write(out, "encodings_v2.parquet", table, **{**options, "data_page_version": "2.0", "compression": "zstd"})
    write(
        out,
        "dictionary_fallback.parquet",
        dictionary_fallback(),
        use_dictionary=["s"],
        dictionary_pagesize_limit=2048,
        row_group_size=10000,
    )
    uncompressed = out / "people_uncompressed.parquet"
    offset = pq.ParquetFile(uncompressed).metadata.row_group(0).column(1).data_page_offset
    (out / "unknown_encoding.parquet").write_bytes(unknown_encoding(uncompressed.read_bytes(), offset))
    write(out, "types.parquet", types())
    write(out, "events.parquet", events())
    write(out, "nan.parquet", nan())
    write(out, "bad_utf8.parquet", bad_utf8())
    write(out, "many_rows.parquet", many_rows(), row_group_size=3000, data_page_size=1024, write_batch_size=128)
    write(out, "sales/part-0.parquet", sales([("eu", 10), ("us", 20)]))
    write(out, "sales/part-1.parquet", sales([("eu", 5)]))
    for name, label in GLOB.items():
        write(out, f"glob/{name}", one_column("f", [label], pa.string()))
    write(out, "evolve/2024.parquet", evolve_2024())
    write(out, "evolve/2025.parquet", evolve_2025())
    write(out, "clash/1.parquet", one_column("a", [1], pa.int32()))
    write(out, "clash/2.parquet", one_column("a", ["x"], pa.string()))
    write(
        out,
        "ambiguous/1.parquet",
        pa.table({"Amount": pa.array([1], pa.int32()), "AMOUNT": pa.array([2], pa.int32())}),
    )
    write(out, "ambiguous/2.parquet", one_column("amount", [3], pa.int32()))
    write(out, "wide_decimal/1.parquet", one_column("x", [D(1)], pa.decimal128(38, 0)))
    write(out, "wide_decimal/2.parquet", one_column("x", [D(2)], pa.decimal128(38, 10)))
    write(out, "numeric.parquet", numeric())
    write(
        out,
        "widen/1.parquet",
        pa.table({"a": pa.array([1], pa.int8()), "f": pa.array([0.5], pa.float32()), "u": pa.array([1], pa.uint64())}),
    )
    write(
        out,
        "widen/2.parquet",
        pa.table({"a": pa.array([300], pa.int16()), "f": pa.array([2.5], pa.float64()), "u": pa.array([-1], pa.int64())}),
    )
    write(out, "widen/3.parquet", one_column("a", [70000], pa.int32()))
    write(out, "float_int/1.parquet", one_column("x", [1.5], pa.float32()))
    write(out, "float_int/2.parquet", one_column("x", [2], pa.int32()))
    write(out, "temporal.parquet", temporal())
    write(out, "temporal_range.parquet", temporal_range())
    write(out, "widen_time/1.parquet", one_column("k", [days(2024, 1, 15)], pa.date32()))
    write(out, "widen_time/2.parquet", one_column("k", [micros(2024, 1, 16, 10)], pa.timestamp("us")))
    write(out, "date_int/1.parquet", one_column("k", [days(2024, 1, 15)], pa.date32()))
    write(out, "date_int/2.parquet", one_column("k", [1], pa.int32()))
    write(out, "filename_column.parquet", one_column("filename", ["inside"], pa.string()))
    write(out, "pruning.parquet", pruning(), compression="none", row_group_size=1000, write_statistics=True)
    damage_row_group(out / "pruning.parquet", 1)
    write(out, "garbage/good.parquet", one_column("n", [1, 2, 3], pa.int64()), write_statistics=True)
    write(out, "garbage/broken.parquet", one_column("n", [4, 5, 6], pa.int64()), write_statistics=True)
    damage_row_group(out / "garbage/broken.parquet", 0)
    for i, part in enumerate(["year=2024/region=eu", "year=2024/region=us", "year=2025/region=eu", "year=__HIVE_DEFAULT_PARTITION__/region=us"]):
        write(out, f"hive/sales/{part}/part-0.parquet", hive_sales(i + 1))
    for name, i in HIVE_IDS.items():
        write(out, f"hive/{name}", ids(i))
    clash_2024 = pa.schema([pa.field("id", pa.int32()), pa.field("YEAR", pa.int32())])
    write(out, "hive/clash/year=2024/x.parquet", pa.table({"id": [1], "YEAR": [1999]}, schema=clash_2024))
    clash_2025 = pa.schema([pa.field("id", pa.int32()), pa.field("year", pa.string())])
    write(out, "hive/clash/year=2025/x.parquet", pa.table({"id": [2], "year": ["x"]}, schema=clash_2025))
    write(out, "hive/garbage/year=2024/good.parquet", one_column("n", [1, 2, 3], pa.int64()), write_statistics=True)
    for name in ["hive/garbage/year=2025/broken.parquet", "hive/garbage/nokey/broken.parquet"]:
        write(out, name, one_column("n", [4, 5, 6], pa.int64()), write_statistics=True)
        damage_row_group(out / name, 0)
    (out / "not_parquet.parquet").write_bytes(b"this is plain text, not a Parquet file\n")
    (out / "corrupt.parquet").write_bytes(corrupt())


if __name__ == "__main__":
    main()
