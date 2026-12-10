//! Iceberg tables (step 10.1, table format spike): Avro object container
//! files for manifests and manifest lists, the table schema, table
//! metadata, commits that create the next metadata file atomically, and
//! deletion vectors in Puffin files (change deletion-vectors).
//! Imports: `types`, `parquet`.

pub const avro = @import("iceberg/avro.zig");
pub const schema = @import("iceberg/schema.zig");
pub const manifest = @import("iceberg/manifest.zig");
pub const table = @import("iceberg/table.zig");
pub const dv = @import("iceberg/dv.zig");

pub const Table = table.Table;

test {
    _ = avro;
    _ = schema;
    _ = manifest;
    _ = table;
    _ = dv;
}
