//! The Parquet reader (design D1 of zig-parquet-one-file and of
//! zig-parquet-encodings): the Thrift compact protocol, file metadata and
//! the schema's mapping to SQL types, codecs (Snappy, gzip, zstd), the
//! `RLE`/bit-packed hybrid encoding, dictionary and delta decoders, and
//! column readers that decode pages into arrays. It knows nothing of
//! vectors or plans.
//! Imports: `types`.

pub const thrift = @import("parquet/thrift.zig");
pub const metadata = @import("parquet/metadata.zig");
pub const snappy = @import("parquet/snappy.zig");
pub const codec = @import("parquet/codec.zig");
pub const levels = @import("parquet/levels.zig");
pub const delta = @import("parquet/delta.zig");
pub const dictionary = @import("parquet/dictionary.zig");
pub const file = @import("parquet/file.zig");

pub const File = file.File;
pub const Column = file.Column;
pub const ColumnReader = file.ColumnReader;
pub const Output = file.Output;

test {
    _ = thrift;
    _ = metadata;
    _ = snappy;
    _ = codec;
    _ = levels;
    _ = file;
    _ = delta;
    _ = dictionary;
    _ = @import("parquet/conformance.zig");
}
