#!/usr/bin/env bash
# Reads a table written by the spike with pyiceberg and DuckDB.
# Expected: 289 rows, sum(id) = 45150 - (150+...+160) = 43445.
set -euo pipefail
cd "$(dirname "$0")"
dir=$(mktemp -d)
meta=$(cargo run -q --example leave_table -- "$dir/warehouse")
echo "metadata: $meta"
uv run -q --no-project --with 'pyiceberg[pyarrow]' python -I - "$meta" <<'PY'
import sys
from pyiceberg.table import StaticTable
t = StaticTable.from_metadata(sys.argv[1])
a = t.scan().to_arrow()
print("pyiceberg:", a.num_rows, "rows, sum(id) =", sum(a.column("id").to_pylist()))
for s in t.snapshots():
    print("  snapshot", s.snapshot_id, s.summary.operation.value, "total-records", s.summary["total-records"])
PY
duckdb -c "INSTALL iceberg; LOAD iceberg; SELECT 'duckdb: ' || count(*) || ' rows, sum(id) = ' || sum(id) FROM iceberg_scan('$meta');"
rm -rf "$dir"
