# /// script
# requires-python = ">=3.11"
# dependencies = ["pyarrow==26.0.1", "duckdb==2.0.1", "polars==2.2.0", "datafusion==55.0.0", "pyspark==4.3.0", "pandas==2.3.3"]
# ///
"""Writes the Parquet files of testdata/writers/ with several writers.

Run by hand (uv run scripts/writers.py testdata/writers); needs a JDK for
Spark. The files are checked in; zig build fixtures does not run this.
"""
import datetime as dt
import decimal
import glob
import os
import shutil
import sys

import pyarrow as pa

out = sys.argv[1]
os.makedirs(out, exist_ok=True)

N = 50


def row(i):
    null = i % 7 == 3
    if null:
        return dict(id=i)
    return dict(
        id=i,
        b=i % 2 == 0,
        i8=(i % 100) - 50,
        i16=i * 300 - 7000,
        i32=i * 100000 - 2000000,
        i64=i * 10**12 - 10**13,
        f32=i / 4.0,
        f64=i / 8.0,
        dec=decimal.Decimal(i * 1234 - 30000).scaleb(-2),
        decw=decimal.Decimal(i * 10**20 + 1).scaleb(-4),
        s=f"str{i % 5}" + "x" * (i % 20),
        bin=bytes([i % 256, 0, 255]),
        d=dt.date(2020, 1, 1) + dt.timedelta(days=i * 37),
        ts=dt.datetime(2021, 3, 4, 5, 6, 7) + dt.timedelta(seconds=i * 12345, microseconds=i * 17),
        tstz=dt.datetime(2021, 3, 4, 5, 6, 7, tzinfo=dt.timezone.utc) + dt.timedelta(hours=i * 5),
        t=dt.time(i % 24, i % 60, (i * 7) % 60, i * 1000),
        l=[] if i % 5 == 0 else [i, None, i + 1][: (i % 3) + 1],
    )


schema = pa.schema([
    ("id", pa.int64()), ("b", pa.bool_()), ("i8", pa.int8()), ("i16", pa.int16()),
    ("i32", pa.int32()), ("i64", pa.int64()), ("f32", pa.float32()), ("f64", pa.float64()),
    ("dec", pa.decimal128(9, 2)), ("decw", pa.decimal128(30, 4)), ("s", pa.string()),
    ("bin", pa.binary()), ("d", pa.date32()), ("ts", pa.timestamp("us")),
    ("tstz", pa.timestamp("us", tz="UTC")), ("t", pa.time64("us")), ("l", pa.list_(pa.int64())),
])
table = pa.Table.from_pylist([row(i) for i in range(N)], schema=schema)

# DuckDB: its default codec (Snappy), Brotli, page v2, and the types only
# DuckDB writes (UUID, INTERVAL; deterministic values).
import duckdb

con = duckdb.connect()
con.register("src", table)
def duck(name, options="", select="SELECT * FROM src"):
    con.execute(f"COPY ({select}) TO '{out}/duckdb_{name}.parquet' (FORMAT parquet{options})")
duck("snappy")
duck("brotli", ", COMPRESSION brotli")
duck("v2", ", PARQUET_VERSION v2")
duck("extra", select="""
    SELECT id,
           CASE WHEN id % 7 = 3 THEN NULL ELSE md5(CAST(id AS VARCHAR))::UUID END AS u,
           CASE WHEN id % 7 = 3 THEN NULL
                ELSE to_months(CAST(id AS INTEGER)) + to_days(CAST(id * 3 AS INTEGER)) + to_milliseconds(id * 1001) END AS iv
    FROM src""")

# Polars (its own Rust writer): default zstd, Brotli, LZ4 (written as LZ4_RAW),
# small row groups and pages.
import polars as pl

df = pl.from_arrow(table)
df.write_parquet(f"{out}/polars_zstd.parquet")
df.write_parquet(f"{out}/polars_brotli.parquet", compression="brotli")
df.write_parquet(f"{out}/polars_lz4.parquet", compression="lz4")
df.write_parquet(f"{out}/polars_small_groups.parquet", row_group_size=8, data_page_size=64)

# arrow-rs, through DataFusion: Snappy, Brotli, and the deprecated LZ4 codec
# (Hadoop framing).
import datafusion

ctx = datafusion.SessionContext()
ctx.register_record_batches("src", [table.to_batches()])
for codec in ["snappy", "brotli", "lz4"]:
    ctx.sql("SELECT * FROM src").write_parquet(f"{out}/arrowrs_{codec}.parquet", compression=codec)

# Spark (parquet-java): default Snappy with INT96 timestamps, the deprecated
# LZ4 codec (Hadoop framing), millisecond timestamps, the legacy format.
from pyspark.sql import SparkSession

spark = (SparkSession.builder.master("local[1]").appName("writers")
         .config("spark.sql.session.timeZone", "UTC")
         .config("spark.ui.enabled", "false").getOrCreate())
sdf = spark.createDataFrame(table.drop_columns(["t"]))
def sparkfile(name, **conf):
    for k, v in conf.items():
        spark.conf.set(k, v)
    tmp = f"{out}/spark_{name}.dir"
    sdf.coalesce(1).write.mode("overwrite").parquet(tmp)
    (part,) = glob.glob(f"{tmp}/*.parquet")
    shutil.move(part, f"{out}/spark_{name}.parquet")
    shutil.rmtree(tmp)
    for k in conf:
        spark.conf.unset(k)
sparkfile("snappy")
sparkfile("lz4", **{"spark.sql.parquet.compression.codec": "lz4"})
sparkfile("millis", **{"spark.sql.parquet.outputTimestampType": "TIMESTAMP_MILLIS"})
sparkfile("legacy", **{"spark.sql.parquet.writeLegacyFormat": "true"})
spark.stop()
