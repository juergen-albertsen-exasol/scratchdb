//! The Parquet reader (design D1 of zig-parquet-one-file and of
//! zig-parquet-encodings): the Thrift compact protocol, file metadata and
//! the schema's mapping to SQL types, codecs (Snappy, gzip, zstd,
//! `LZ4_RAW`, the deprecated `LZ4`, Brotli with its static dictionary), the
//! `RLE`/bit-packed hybrid encoding, dictionary and delta decoders, and
//! column readers that decode pages into arrays; and the writer of
//! `COPY ... TO` (Thrift compact writer, Snappy encoder, `PLAIN` pages,
//! design D5 of copy-to). It knows nothing of vectors or plans.
//! Imports: `types`.

pub const thrift = @import("parquet/thrift.zig");
pub const metadata = @import("parquet/metadata.zig");
pub const snappy = @import("parquet/snappy.zig");
pub const lz4 = @import("parquet/lz4.zig");
pub const brotli = @import("parquet/brotli.zig");
pub const codec = @import("parquet/codec.zig");
pub const levels = @import("parquet/levels.zig");
pub const delta = @import("parquet/delta.zig");
pub const dictionary = @import("parquet/dictionary.zig");
pub const file = @import("parquet/file.zig");
pub const writer = @import("parquet/writer.zig");

pub const File = file.File;
pub const Column = file.Column;
pub const ColumnReader = file.ColumnReader;
pub const Output = file.Output;
pub const Lists = file.Lists;
pub const Writer = writer.Writer;

test {
    _ = thrift;
    _ = metadata;
    _ = snappy;
    _ = lz4;
    _ = brotli;
    _ = codec;
    _ = levels;
    _ = file;
    _ = delta;
    _ = dictionary;
    _ = writer;
    _ = @import("parquet/conformance.zig");
}
