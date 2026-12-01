//! The Parquet reader (design D1 of zig-parquet-one-file): the Thrift
//! compact protocol, file metadata and the schema's mapping to SQL types,
//! Snappy, the `RLE`/bit-packed hybrid level encoding, and column readers
//! that decode pages into arrays. It knows nothing of vectors or plans.
//! Imports: `types`.

pub const thrift = @import("parquet/thrift.zig");
pub const metadata = @import("parquet/metadata.zig");
pub const snappy = @import("parquet/snappy.zig");
pub const levels = @import("parquet/levels.zig");
pub const file = @import("parquet/file.zig");

pub const File = file.File;
pub const Column = file.Column;
pub const ColumnReader = file.ColumnReader;
pub const Output = file.Output;

test {
    _ = thrift;
    _ = metadata;
    _ = snappy;
    _ = levels;
    _ = file;
}
