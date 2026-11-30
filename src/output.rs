//! Result formatting: table, CSV, JSON (see the cli-shell spec).

use std::io::{self, Write};

use datafusion::arrow::csv::WriterBuilder as CsvWriterBuilder;
use datafusion::arrow::error::ArrowError;
use datafusion::arrow::json::{WriterBuilder as JsonWriterBuilder, writer::JsonArray};
use datafusion::arrow::record_batch::RecordBatch;
use datafusion::arrow::util::display::FormatOptions;
use datafusion::arrow::util::pretty::pretty_format_batches_with_options;
use scratchdb_core::QueryResult;

/// Output format for results.
#[derive(Debug, Clone, Copy, PartialEq, Eq, clap::ValueEnum)]
pub enum Format {
    /// Bordered text table.
    Table,
    /// RFC 4180 CSV with a header line.
    Csv,
    /// JSON array of objects.
    Json,
}

fn to_io(e: ArrowError) -> io::Error {
    io::Error::other(e)
}

/// The result's batches, or a single empty batch so headers still print.
fn batches_or_empty(result: &QueryResult) -> Vec<RecordBatch> {
    if result.batches.is_empty() {
        vec![RecordBatch::new_empty(result.schema.clone())]
    } else {
        result.batches.clone()
    }
}

/// Write one statement's result. Statements without columns print nothing.
pub fn write_result(out: &mut dyn Write, result: &QueryResult, format: Format) -> io::Result<()> {
    if !result.has_columns() {
        return Ok(());
    }
    match format {
        Format::Table => {
            let options = FormatOptions::default().with_null("NULL");
            let table = pretty_format_batches_with_options(&batches_or_empty(result), &options)
                .map_err(to_io)?;
            writeln!(out, "{table}")
        }
        Format::Csv => {
            let mut writer = CsvWriterBuilder::new()
                .with_header(true)
                .with_null(String::new())
                .build(&mut *out);
            for batch in batches_or_empty(result) {
                writer.write(&batch).map_err(to_io)?;
            }
            Ok(())
        }
        Format::Json => {
            if result.num_rows() == 0 {
                return writeln!(out, "[]");
            }
            let mut writer = JsonWriterBuilder::new()
                .with_explicit_nulls(true)
                .build::<_, JsonArray>(&mut *out);
            for batch in &result.batches {
                writer.write(batch).map_err(to_io)?;
            }
            writer.finish().map_err(to_io)?;
            drop(writer);
            writeln!(out)
        }
    }
}
