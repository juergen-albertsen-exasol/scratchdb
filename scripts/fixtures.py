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
import shutil
import struct
import subprocess
import sys
import tempfile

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
            pa.field("bin", pa.binary()),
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
            "bin": [i.to_bytes(2, "big") for i in n],
        },
        schema=schema,
    )


def binary() -> pa.Table:
    schema = pa.schema(
        [
            pa.field("n", pa.int64(), nullable=False),
            pa.field("b", pa.binary()),
            pa.field("f", pa.binary(4)),
            pa.field("raw", pa.binary()),
        ]
    )
    return pa.table(
        {
            "n": [1, 2, 3, 4],
            "b": [b"\x00\xff", b"", b"abc", None],
            "f": [b"\xde\xad\xbe\xef", b"\x00\x00\x00\x01", b"abcd", None],
            "raw": [b"\xff\xfe", None, None, None],
        },
        schema=schema,
    )


def list_of(t: pa.DataType, nullable_elements: bool = True) -> pa.DataType:
    return pa.list_(pa.field("element", t, nullable=nullable_elements))


def lists() -> pa.Table:
    schema = pa.schema(
        [
            pa.field("n", pa.int64(), nullable=False),
            pa.field("i", list_of(pa.int32())),
            pa.field("s", list_of(pa.string())),
            pa.field("nn", list_of(list_of(pa.int64()))),
            pa.field("d", list_of(pa.date32())),
            pa.field("bb", list_of(pa.binary())),
            pa.field("r", list_of(pa.int32(), nullable_elements=False), nullable=False),
        ]
    )
    return pa.table(
        {
            "n": [1, 2, 3, 4],
            "i": [[1, 2, 3], [], None, [None, -5]],
            "s": [["a", "b c"], [], None, [None, "it's", ""]],
            "nn": [[[1], [2, 3]], [], None, [None, [], [None]]],
            "d": [[days(2024, 1, 15), days(2024, 2, 29)], [], None, [None]],
            "bb": [[b"\xab", b""], [], None, [None]],
            "r": [[1], [], [2, 3], [4]],
        },
        schema=schema,
    )


def structs() -> pa.Table:
    p = pa.struct([pa.field("x", pa.int32()), pa.field("y", pa.string())])
    inner = pa.struct([pa.field("d", pa.date32())])
    q = pa.struct([pa.field("a", pa.int64(), nullable=False), pa.field("inner", inner)])
    sl = pa.struct([pa.field("l", list_of(pa.int32()))])
    schema = pa.schema(
        [
            pa.field("n", pa.int64(), nullable=False),
            pa.field("p", p),
            pa.field("q", q, nullable=False),
            pa.field("sl", sl),
        ]
    )
    return pa.table(
        {
            "n": [1, 2, 3, 4],
            "p": [{"x": 1, "y": "a"}, None, {"x": None, "y": None}, {"x": -4, "y": "it's"}],
            "q": [
                {"a": 10, "inner": {"d": days(2024, 1, 15)}},
                {"a": 20, "inner": None},
                {"a": 30, "inner": {"d": None}},
                {"a": 40, "inner": {"d": days(2024, 2, 29)}},
            ],
            "sl": [{"l": [1]}, None, {"l": None}, {"l": []}],
        },
        schema=schema,
    )


def structs_long() -> pa.Table:
    n = list(range(5000))
    p = [None if i % 11 == 0 else {"x": None if i % 7 == 0 else i, "y": f"v{i % 13}"} for i in n]
    t = pa.struct([pa.field("x", pa.int64()), pa.field("y", pa.string())])
    schema = pa.schema([pa.field("n", pa.int64(), nullable=False), pa.field("p", t)])
    return pa.table({"n": n, "p": p}, schema=schema)


def maps() -> pa.Table:
    schema = pa.schema(
        [
            pa.field("n", pa.int64(), nullable=False),
            pa.field("m", pa.map_(pa.string(), pa.int32())),
            pa.field("i", pa.map_(pa.int64(), pa.string())),
            pa.field("mn", pa.map_(pa.string(), list_of(pa.int32()))),
        ]
    )
    return pa.table(
        {
            "n": [1, 2, 3, 4],
            "m": [[("a", 1), ("b", None)], None, [], [("c", 3)]],
            "i": [[(1, "x")], [], [(2, "y"), (-1, "it's")], None],
            "mn": [[("k", [1])], None, [], None],
        },
        schema=schema,
    )


def maps_long() -> pa.Table:
    n = list(range(5000))
    m = [None if i % 11 == 0 else [(f"k{j}", None if (i + j) % 7 == 0 else i + j) for j in range(i % 4)] for i in n]
    schema = pa.schema([pa.field("n", pa.int64(), nullable=False), pa.field("m", pa.map_(pa.string(), pa.int64()))])
    return pa.table({"n": n, "m": m}, schema=schema)


def lists_long() -> pa.Table:
    n = list(range(5000))
    l = [None if i % 11 == 0 else [i + k for k in range(i % 7)] for i in n]
    schema = pa.schema([pa.field("n", pa.int64(), nullable=False), pa.field("l", list_of(pa.int64()))])
    return pa.table({"n": n, "l": l}, schema=schema)


def lists_legacy() -> pa.Table:
    """Written in the three-level form with REQUIRED elements; the footer is
    then rewritten into the legacy forms (lists_legacy_footer)."""
    schema = pa.schema(
        [
            pa.field("n", pa.int64(), nullable=False),
            pa.field("two", list_of(pa.int32(), nullable_elements=False)),
            pa.field("bare", list_of(pa.int32(), nullable_elements=False), nullable=False),
        ]
    )
    return pa.table({"n": [1, 2, 3], "two": [[1, 2], [], None], "bare": [[1, 2], [], [3]]}, schema=schema)


def lists_unsupported() -> pa.Table:
    schema = pa.schema(
        [
            pa.field("n", pa.int64(), nullable=False),
            pa.field("ls", pa.list_(pa.struct([pa.field("a", pa.int32())]))),
            pa.field("m", pa.map_(pa.string(), pa.int32())),
            pa.field("l", list_of(pa.int32())),
        ]
    )
    return pa.table({"n": [1], "ls": [[{"a": 1}]], "m": [[("k", 1)]], "l": [[1]]}, schema=schema)


def lists_legacy_footer(path: pathlib.Path) -> None:
    """`two`: the middle group removed, the element made REPEATED (a LIST
    group whose repeated child is a primitive); `bare`: both groups removed,
    the leaf named `bare` and REPEATED, no annotation. The levels are the
    same before and after, so the pages stay valid."""
    data = path.read_bytes()
    length = struct.unpack("<I", data[-8:-4])[0]
    start = len(data) - 8 - length
    meta, _ = thrift_struct(data, start)
    et, schema = get_field(meta, 2)[2]
    names = [get_field(e, 4)[2].decode() for e in schema]
    # n, two, list, element, bare, list, element (after the root)
    assert names == ["schema", "n", "two", "list", "element", "bare", "list", "element"], names
    two_element = schema[4]
    get_field(two_element, 3)[2] = 2  # repetition_type REPEATED
    bare_leaf = schema[7]
    get_field(bare_leaf, 3)[2] = 2
    get_field(bare_leaf, 4)[2] = b"bare"
    get_field(meta, 2)[2] = (et, [schema[0], schema[1], schema[2], two_element, bare_leaf])
    paths = {b"two": [b"two", b"element"], b"bare": [b"bare"]}
    for row_group in get_field(meta, 4)[2][1]:
        for chunk in get_field(row_group, 1)[2][1]:
            column = get_field(chunk, 3)[2]
            path_field = get_field(column, 3)
            first = path_field[2][1][0]
            if first in paths:
                path_field[2] = (path_field[2][0], paths[first])
    footer = thrift_encode_struct(meta)
    path.write_bytes(data[:start] + footer + struct.pack("<I", len(footer)) + b"PAR1")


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


def zoned() -> pa.Table:
    """Written with every timestamp in UTC and `t_utc` as a naive time;
    `zoned_footer` then makes `legacy_*` legacy-only and `t_utc` UTC-adjusted."""
    utc = lambda unit: pa.timestamp(unit, tz="UTC")
    return pa.table(
        {
            "ts": pa.array([micros(2024, 7, 1, 12, 0, 0, 123_456), micros(1, 1, 1), None], utc("us")),
            "ts_ms": pa.array([micros(2024, 7, 1, 12, 0, 0, 123_000) // 1000, micros(9999, 12, 31, 23, 59, 59, 999_000) // 1000, None], utc("ms")),
            "ts_ns": pa.array([micros(2024, 7, 1, 12, 0, 0, 123_456) * 1000 + 789, -500, None], utc("ns")),
            "t_utc": pa.array([tod_micros(10, 0, 1, 500_000), tod_micros(23, 59, 59, 999_999), None], pa.time64("us")),
            "legacy_ms": pa.array([micros(2024, 7, 1, 12, 0, 0, 123_000) // 1000, 0, None], utc("ms")),
            "legacy_us": pa.array([micros(2024, 7, 1, 12, 0, 0, 123_456), -1_000_000, None], utc("us")),
            "h": pa.array([1.5, -2.0, None], pa.float32()).cast(pa.float16()),
        }
    )


# Thrift compact protocol, enough to rewrite a Parquet footer: a struct is a
# list of (field id, type, value); values keep their wire types.
T_TRUE, T_FALSE, T_BYTE, T_I16, T_I32, T_I64, T_DOUBLE, T_BINARY, T_LIST, T_SET, T_MAP, T_STRUCT = range(1, 13)


def zigzag(n: int) -> int:
    return (n >> 1) ^ -(n & 1)


def thrift_value(b: bytes, pos: int, t: int):
    if t in (T_TRUE, T_FALSE):
        return t == T_TRUE, pos
    if t == T_BYTE:
        return b[pos], pos + 1
    if t in (T_I16, T_I32, T_I64):
        v, pos = thrift_varint(b, pos)
        return zigzag(v), pos
    if t == T_DOUBLE:
        return b[pos : pos + 8], pos + 8
    if t == T_BINARY:
        n, pos = thrift_varint(b, pos)
        return b[pos : pos + n], pos + n
    if t in (T_LIST, T_SET):
        header = b[pos]
        pos += 1
        n, et = header >> 4, header & 0x0F
        if n == 15:
            n, pos = thrift_varint(b, pos)
        items = []
        for _ in range(n):
            if et in (T_TRUE, T_FALSE):  # one byte per bool in a list
                items.append(b[pos] == 1)
                pos += 1
            else:
                v, pos = thrift_value(b, pos, et)
                items.append(v)
        return (et, items), pos
    if t == T_STRUCT:
        return thrift_struct(b, pos)
    raise ValueError(f"unsupported Thrift type {t}")


def thrift_struct(b: bytes, pos: int):
    fields, field = [], 0
    while True:
        header = b[pos]
        pos += 1
        if header == 0:
            return fields, pos
        delta, t = header >> 4, header & 0x0F
        if delta == 0:
            raw, pos = thrift_varint(b, pos)
            field = zigzag(raw)
        else:
            field += delta
        v, pos = thrift_value(b, pos, t)
        fields.append([field, t, v])


def varint(n: int) -> bytes:
    out = bytearray()
    while True:
        if n < 0x80:
            out.append(n)
            return bytes(out)
        out.append((n & 0x7F) | 0x80)
        n >>= 7


def zz(n: int) -> int:
    return (n << 1) ^ (n >> 63)


def thrift_encode_value(t: int, v) -> bytes:
    if t in (T_TRUE, T_FALSE):
        return b""
    if t == T_BYTE:
        return bytes([v])
    if t in (T_I16, T_I32, T_I64):
        return varint(zz(v))
    if t == T_DOUBLE:
        return v
    if t == T_BINARY:
        return varint(len(v)) + v
    if t in (T_LIST, T_SET):
        et, items = v
        out = bytes([(min(len(items), 15) << 4) | et])
        if len(items) >= 15:
            out += varint(len(items))
        for item in items:
            out += bytes([1 if item else 2]) if et in (T_TRUE, T_FALSE) else thrift_encode_value(et, item)
        return out
    if t == T_STRUCT:
        return thrift_encode_struct(v)
    raise ValueError(f"unsupported Thrift type {t}")


def thrift_encode_struct(fields) -> bytes:
    out, last = bytearray(), 0
    for field, t, v in fields:
        if t in (T_TRUE, T_FALSE):
            t = T_TRUE if v else T_FALSE
        delta = field - last
        if 0 < delta <= 15:
            out.append((delta << 4) | t)
        else:
            out.append(t)
            out += varint(zz(field))
        out += thrift_encode_value(t, v)
        last = field
    out.append(0)
    return bytes(out)


def get_field(fields, field: int):
    return next((f for f in fields if f[0] == field), None)


def rewrite_meta(path: pathlib.Path, change) -> None:
    """Decodes the footer's FileMetaData, lets `change` edit its field list,
    writes it back."""
    data = path.read_bytes()
    assert data[-4:] == b"PAR1"
    length = struct.unpack("<I", data[-8:-4])[0]
    start = len(data) - 8 - length
    meta, end = thrift_struct(data, start)
    assert end == len(data) - 8
    change(meta)
    footer = thrift_encode_struct(meta)
    path.write_bytes(data[:start] + footer + struct.pack("<I", len(footer)) + b"PAR1")


def rewrite_footer(path: pathlib.Path, change) -> None:
    """Lets `change` edit the footer's schema elements (SchemaElement field
    lists, by column name)."""

    def schema(meta) -> None:
        _, elements = get_field(meta, 2)[2]  # schema: list<SchemaElement>
        for element in elements:
            name = get_field(element, 4)
            if name is not None:
                change(name[2].decode(), element)

    rewrite_meta(path, schema)


def zoned_footer(name: str, element) -> None:
    if name.startswith("legacy_"):
        # Keep converted_type (6) TIMESTAMP_MILLIS/MICROS, drop logicalType (10).
        assert get_field(element, 6)[2] in (9, 10)
        element[:] = [f for f in element if f[0] != 10]
    elif name == "t_utc":
        # logicalType (10) TIME (7): isAdjustedToUTC (1) = true.
        time = get_field(get_field(element, 10)[2], 7)[2]
        get_field(time, 1)[2] = True


def zoneinfo(out: pathlib.Path) -> None:
    """Copies of system zones (public-domain tzdata), `Test/Slim` compiled by
    zic from zoneinfo-src/test.zi, and `Test/NoFooter`: the same zone as a
    version 1 file (zic -b fat's 32-bit block alone)."""
    target = out / "zoneinfo"
    for name in ["UTC", "Europe/Berlin", "America/New_York", "Asia/Kolkata"]:
        (target / name).parent.mkdir(parents=True, exist_ok=True)
        shutil.copyfile(pathlib.Path("/usr/share/zoneinfo") / name, target / name)
    source = out / "zoneinfo-src" / "test.zi"
    with tempfile.TemporaryDirectory() as tmp:
        subprocess.run(["zic", "-b", "slim", "-d", str(target), str(source)], check=True)
        subprocess.run(["zic", "-b", "fat", "-d", tmp, str(source)], check=True)
        fat = (pathlib.Path(tmp) / "Test/Slim").read_bytes()
    isutcnt, isstdcnt, leapcnt, timecnt, typecnt, charcnt = struct.unpack(">6I", fat[20:44])
    v1_len = 44 + timecnt * 5 + typecnt * 6 + charcnt + leapcnt * 8 + isstdcnt + isutcnt
    (target / "Test/NoFooter").write_bytes(fat[:4] + b"\0" + fat[5:v1_len])


def uuid_table() -> pa.Table:
    u = lambda text: bytes.fromhex(text.replace("-", ""))
    a = u("a0eebc99-9c0b-4ef8-bb6d-6bb9bd380a11")
    values = [a, u("00000000-0000-0000-0000-000000000000"), u("ffffffff-ffff-ffff-ffff-ffffffffffff"), None, a]
    return pa.table(
        {"n": pa.array([1, 2, 3, 4, 5], pa.int64()), "u": pa.array(values, pa.uuid())},
        schema=pa.schema([pa.field("n", pa.int64(), nullable=False), pa.field("u", pa.uuid())]),
    )


def interval_table(rows) -> pa.Table:
    """`rows` of (months, days, milliseconds) or None, as Parquet INTERVAL
    values: three unsigned 32-bit little-endian integers. Written as
    fixed_size_binary(12); `interval_footer` adds the converted type."""
    values = [None if r is None else struct.pack("<3I", *r) for r in rows]
    return pa.table(
        {"n": pa.array(range(1, len(rows) + 1), pa.int64()), "iv": pa.array(values, pa.binary(12))},
        schema=pa.schema([pa.field("n", pa.int64(), nullable=False), pa.field("iv", pa.binary(12))]),
    )


def interval_footer(name: str, element) -> None:
    if name == "iv":
        # converted_type (6) INTERVAL (21), kept in field order.
        assert get_field(element, 6) is None and get_field(element, 10) is None
        element.append([6, T_I32, 21])
        element.sort(key=lambda f: f[0])


def lzo_footer(meta) -> None:
    """The codec (4) of the `name` column chunk's ColumnMetaData becomes LZO (3)."""
    _, groups = get_field(meta, 4)[2]  # row_groups: list<RowGroup>
    for group in groups:
        _, chunks = get_field(group, 1)[2]  # columns: list<ColumnChunk>
        for chunk in chunks:
            column = get_field(chunk, 3)[2]  # meta_data: ColumnMetaData
            _, path = get_field(column, 3)[2]  # path_in_schema
            if path == [b"name"]:
                get_field(column, 4)[2] = 3


def damage_pages(path: pathlib.Path) -> None:
    """Overwrites the compressed bytes of every page after their first byte
    with 0xAB; page headers and footer stay intact."""
    meta = pq.ParquetFile(path).metadata
    data = bytearray(path.read_bytes())
    for g in range(meta.num_row_groups):
        for c in range(meta.num_columns):
            col = meta.row_group(g).column(c)
            pos = col.data_page_offset
            if col.has_dictionary_page and col.dictionary_page_offset:
                pos = min(pos, col.dictionary_page_offset)
            end = pos + col.total_compressed_size
            while pos < end:
                header, body = thrift_struct(bytes(data), pos)
                size = get_field(header, 3)[2]  # compressed_page_size
                data[body + 1 : body + size] = b"\xab" * max(size - 1, 0)
                pos = body + size
    path.write_bytes(bytes(data))


def damage_middle(source: pathlib.Path, target: pathlib.Path) -> None:
    """A copy of `source` with the middle third of its first column chunk
    overwritten with 0xAB."""
    col = pq.ParquetFile(source).metadata.row_group(0).column(0)
    data = bytearray(source.read_bytes())
    start = col.data_page_offset + col.total_compressed_size // 3
    n = col.total_compressed_size // 3
    data[start : start + n] = b"\xab" * n
    target.write_bytes(bytes(data))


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
    write(out, "people_lz4.parquet", people(), compression="lz4")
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
    write(out, "zoned.parquet", zoned())
    rewrite_footer(out / "zoned.parquet", zoned_footer)
    utc_us = pa.timestamp("us", tz="UTC")
    write(out, "zoned_pruning.parquet", one_column("ts", [micros(2024, 1, 1), micros(2024, 7, 1)], utc_us), row_group_size=1, write_statistics=True)
    damage_row_group(out / "zoned_pruning.parquet", 1)
    write(out, "zones_mixed/a.parquet", one_column("ts", [micros(2024, 1, 1)], pa.timestamp("us")))
    write(out, "zones_mixed/b.parquet", one_column("ts", [micros(2024, 1, 1)], utc_us))
    write(out, "binary.parquet", binary())
    write(out, "lists.parquet", lists())
    long_options = dict(row_group_size=3000, data_page_size=1024, write_batch_size=128)
    write(out, "lists_long.parquet", lists_long(), **long_options)
    write(out, "lists_long_v2.parquet", lists_long(), **long_options, data_page_version="2.0", compression="zstd")
    write(out, "lists_long_lz4.parquet", lists_long(), **long_options, compression="lz4")
    write(out, "lists_legacy.parquet", lists_legacy())
    lists_legacy_footer(out / "lists_legacy.parquet")
    write(out, "lists_unsupported.parquet", lists_unsupported())
    write(out, "structs.parquet", structs())
    write(out, "structs_long.parquet", structs_long(), **long_options)
    write(out, "structs_long_v2.parquet", structs_long(), **long_options, data_page_version="2.0", compression="zstd")
    write(out, "maps.parquet", maps())
    write(out, "maps_long.parquet", maps_long(), **long_options)
    write(out, "maps_long_v2.parquet", maps_long(), **long_options, data_page_version="2.0", compression="zstd")
    write(out, "list_widen/1.parquet", one_column("l", [[1, None]], list_of(pa.int32())))
    write(out, "list_widen/2.parquet", one_column("l", [[2**63 - 1]], list_of(pa.int64())))
    write(out, "list_clash/1.parquet", one_column("l", [[1]], list_of(pa.int32())))
    write(out, "list_clash/2.parquet", one_column("l", [1], pa.int32()))
    write(out, "uuid.parquet", uuid_table())
    write(out, "interval.parquet", interval_table([(1, 2, 3000), (0, 0, 0), (14, 0, 86400000), (0, 0, 4294967295), None]))
    rewrite_footer(out / "interval.parquet", interval_footer)
    write(out, "interval_range.parquet", interval_table([(1, 0, 0), (2147483648, 0, 0)]))
    rewrite_footer(out / "interval_range.parquet", interval_footer)
    write(
        out,
        "brotli_long.parquet",
        many_rows(),
        row_group_size=3000,
        data_page_size=1024,
        write_batch_size=128,
        compression="brotli",
        compression_level=11,
    )
    shutil.copyfile(out / "people_uncompressed.parquet", out / "people_lzo.parquet")
    rewrite_meta(out / "people_lzo.parquet", lzo_footer)
    shutil.copyfile(out / "people_brotli.parquet", out / "brotli_damaged.parquet")
    damage_pages(out / "brotli_damaged.parquet")
    damage_middle(out / "parquet-testing/hadoop_lz4_compressed_larger.parquet", out / "lz4_damaged.parquet")
    zoneinfo(out)
    (out / "not_parquet.parquet").write_bytes(b"this is plain text, not a Parquet file\n")
    (out / "corrupt.parquet").write_bytes(corrupt())
    arrow_fixtures(out)


def write_stream(out: pathlib.Path, name: str, table: pa.Table) -> None:
    """An Arrow IPC stream (what `FlightData` messages carry), one batch per
    record batch of `table`."""
    path = out / name
    path.parent.mkdir(parents=True, exist_ok=True)
    with pa.OSFile(str(path), "wb") as f, pa.ipc.new_stream(f, table.schema) as w:
        for batch in table.to_batches():
            w.write_batch(batch)


def arrow_scalars() -> pa.Table:
    """Every scalar Arrow type of the flight-sql spec's table, a row of values
    and a row of NULLs."""
    uuid = bytes.fromhex("00112233445566778899aabbccddeeff")
    zone = pa.timestamp("us", tz="Europe/Berlin")
    columns = {
        "nul": pa.array([None, None], pa.null()),
        "b": pa.array([True, None], pa.bool_()),
        "i8": pa.array([-1, None], pa.int8()),
        "i16": pa.array([300, None], pa.int16()),
        "i32": pa.array([2, None], pa.int32()),
        "i64": pa.array([1, None], pa.int64()),
        "f32": pa.array([0.5, None], pa.float32()),
        "f64": pa.array([1.5, None], pa.float64()),
        "d": pa.array([D("1.25"), None], pa.decimal128(5, 2)),
        "s": pa.array(["x", None], pa.utf8()),
        "bin": pa.array([b"\x00\xff", None], pa.binary()),
        "dt": pa.array([19724, None], pa.date32()),
        "t": pa.array([3723500000, None], pa.time64("us")),
        "ts": pa.array([1704164645000000, None], pa.timestamp("us")),
        "tz": pa.array([1704164645000000, None], zone),
        "iv": pa.array([pa.MonthDayNano([1, 2, 3000000000]), None], pa.month_day_nano_interval()),
        "u": pa.ExtensionArray.from_storage(pa.uuid(), pa.array([uuid, None], pa.binary(16))),
    }
    return pa.table(columns)


def arrow_nested() -> pa.Table:
    """Lists, fixed-size lists, structs and maps, with a NULL row and a NULL
    element; two batches, so a stream has more than one record batch."""
    struct = pa.struct([("k", pa.int64()), ("v", pa.utf8())])
    columns = {
        "l": pa.array([["a", None], None, []], pa.list_(pa.utf8())),
        "a": pa.array([[1, 2], None, [3, None]], pa.list_(pa.int32(), 2)),
        "st": pa.array([{"k": 1, "v": "x"}, None, {"k": None, "v": "y"}], struct),
        "m": pa.array([[("one", 1)], None, []], pa.map_(pa.utf8(), pa.int64())),
    }
    table = pa.table(columns)
    return pa.concat_tables([table.slice(0, 2), table.slice(2)])


def arrow_sql_info() -> pa.Table:
    """The shape of a `GetSqlInfo` result: `info_name: uint32`, `value`: the
    dense union Flight SQL fixes; a string, a bool and an int32 value."""
    fields = [
        pa.field("string_value", pa.utf8()),
        pa.field("bool_value", pa.bool_()),
        pa.field("bigint_value", pa.int64()),
        pa.field("int32_bitmask", pa.int32()),
        pa.field("string_list", pa.list_(pa.utf8())),
        pa.field("int32_to_int32_list_map", pa.map_(pa.int32(), pa.list_(pa.int32()))),
    ]
    children = [
        pa.array(["scratchdb"], pa.utf8()),
        pa.array([False], pa.bool_()),
        pa.array([], pa.int64()),
        pa.array([0], pa.int32()),
        pa.array([], pa.list_(pa.utf8())),
        pa.array([], pa.map_(pa.int32(), pa.list_(pa.int32()))),
    ]
    union = pa.UnionArray.from_dense(
        pa.array([0, 1, 3], pa.int8()),
        pa.array([0, 0, 0], pa.int32()),
        children,
        [f.name for f in fields],
    )
    schema = pa.schema([pa.field("info_name", pa.uint32(), nullable=False), pa.field("value", union.type, nullable=False)])
    return pa.Table.from_arrays([pa.array([0, 3, 8], pa.uint32()), union], schema=schema)


def flight_messages(out: pathlib.Path) -> None:
    """Protobuf bytes of Flight messages as pyarrow's Flight serializes them,
    for the decoders in src/wire/flight.zig."""
    import pyarrow.flight as fl

    path = out / "flight"
    path.mkdir(parents=True, exist_ok=True)
    schema = pa.schema([("id", pa.int64()), ("name", pa.utf8())])
    descriptor = fl.FlightDescriptor.for_command(b"command bytes")
    info = fl.FlightInfo(schema, descriptor, [fl.FlightEndpoint(b"t0000000000000001", [])], 2, -1)
    (path / "flight_info.bin").write_bytes(info.serialize())
    (path / "descriptor.bin").write_bytes(descriptor.serialize())
    (path / "ticket.bin").write_bytes(fl.Ticket(b"t0000000000000001").serialize())
    (path / "action.bin").write_bytes(fl.Action("CloseSession", b"").serialize())


def arrow_fixtures(out: pathlib.Path) -> None:
    write_stream(out, "arrow/scalars.arrows", arrow_scalars())
    write_stream(out, "arrow/nested.arrows", arrow_nested())
    write_stream(out, "arrow/sql_info.arrows", arrow_sql_info())
    flight_messages(out)


if __name__ == "__main__":
    main()
