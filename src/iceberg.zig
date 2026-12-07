//! Iceberg tables (step 10.1, table format spike): Avro object container
//! files for manifests and manifest lists, the table schema, table
//! metadata, and commits that create the next metadata file atomically.
//! Imports: `types`, `parquet`.

pub const avro = @import("iceberg/avro.zig");
pub const schema = @import("iceberg/schema.zig");
pub const manifest = @import("iceberg/manifest.zig");
pub const table = @import("iceberg/table.zig");

pub const Table = table.Table;

test {
    _ = avro;
    _ = schema;
    _ = manifest;
    _ = table;
}
