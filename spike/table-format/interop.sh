#!/usr/bin/env bash
# Reads a table written by the spike with pyiceberg and DuckDB.
# SPIKE_FORMAT=3 writes format v3 with a nanosecond timestamp column.
# Expected: 289 rows, sum(id) = 45150 - (150+...+160) = 43445.
set -euo pipefail
cd "$(dirname "$0")"
dir=$(mktemp -d)
meta=$(cargo run -q --example leave_table -- "$dir/warehouse")
echo "metadata: $meta"
uv run -q --no-project --with 'pyiceberg[pyarrow]' python -I - "$meta" <<'PY'
import sys
import pyarrow.compute as pc
from pyiceberg.table import StaticTable
t = StaticTable.from_metadata(sys.argv[1])
a = t.scan().to_arrow()
print("pyiceberg: format", t.metadata.format_version, a.num_rows, "rows, sum(id) =", sum(a.column("id").to_pylist()), "ts type", a.schema.field("ts").type, "max ts", pc.max(a.column("ts").cast("int64")).as_py())
for s in t.snapshots():
    print("  snapshot", s.snapshot_id, s.summary.operation.value, "total-records", s.summary["total-records"])
PY
duckdb -c "INSTALL iceberg; LOAD iceberg; SELECT 'duckdb: ' || count(*) || ' rows, sum(id) = ' || sum(id) || ', ts type ' || any_value(typeof(ts)) || ', max ts ' || max(ts) FROM iceberg_scan('$meta');"
rm -rf "$dir"
