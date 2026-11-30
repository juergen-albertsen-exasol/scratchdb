//! Developer tasks for scratchdb. Run with `cargo xtask <task>`.

use std::fs::{self, File};
use std::path::{Path, PathBuf};
use std::sync::Arc;

use datafusion::arrow::array::{ArrayRef, Int32Array, StringArray};
use datafusion::arrow::datatypes::{DataType, Field, Schema, SchemaRef};
use datafusion::arrow::record_batch::RecordBatch;
use datafusion::parquet::arrow::ArrowWriter;

type Result<T> = std::result::Result<T, Box<dyn std::error::Error>>;

fn main() -> Result<()> {
    let task = std::env::args().nth(1);
    match task.as_deref() {
        Some("gen-testdata") => gen_testdata(&repo_root().join("testdata")),
        _ => {
            eprintln!(
                "usage: cargo xtask <task>\n\ntasks:\n  gen-testdata  regenerate Parquet fixtures in testdata/"
            );
            std::process::exit(2);
        }
    }
}

fn repo_root() -> PathBuf {
    // xtask/ lives directly under the repository root.
    Path::new(env!("CARGO_MANIFEST_DIR"))
        .parent()
        .map(Path::to_path_buf)
        .unwrap_or_else(|| PathBuf::from("."))
}

fn people_schema() -> SchemaRef {
    Arc::new(Schema::new(vec![
        Field::new("id", DataType::Int32, false),
        Field::new("name", DataType::Utf8, true),
        Field::new("age", DataType::Int32, true),
    ]))
}

fn sales_schema() -> SchemaRef {
    Arc::new(Schema::new(vec![
        Field::new("region", DataType::Utf8, true),
        Field::new("amount", DataType::Int32, true),
    ]))
}

fn write_parquet(path: &Path, schema: SchemaRef, columns: Vec<ArrayRef>) -> Result<()> {
    if let Some(dir) = path.parent() {
        fs::create_dir_all(dir)?;
    }
    let batch = RecordBatch::try_new(schema.clone(), columns)?;
    let mut writer = ArrowWriter::try_new(File::create(path)?, schema, None)?;
    if batch.num_rows() > 0 {
        writer.write(&batch)?;
    }
    writer.close()?;
    println!("wrote {}", path.display());
    Ok(())
}

fn gen_testdata(dir: &Path) -> Result<()> {
    write_parquet(
        &dir.join("people.parquet"),
        people_schema(),
        vec![
            Arc::new(Int32Array::from(vec![1, 2, 3])),
            Arc::new(StringArray::from(vec!["alice", "bob", "carol"])),
            Arc::new(Int32Array::from(vec![Some(34), None, Some(27)])),
        ],
    )?;
    write_parquet(
        &dir.join("empty.parquet"),
        people_schema(),
        vec![
            Arc::new(Int32Array::from(Vec::<i32>::new())),
            Arc::new(StringArray::from(Vec::<&str>::new())),
            Arc::new(Int32Array::from(Vec::<i32>::new())),
        ],
    )?;
    write_parquet(
        &dir.join("sales/part-0.parquet"),
        sales_schema(),
        vec![
            Arc::new(StringArray::from(vec!["eu", "us"])),
            Arc::new(Int32Array::from(vec![10, 20])),
        ],
    )?;
    write_parquet(
        &dir.join("sales/part-1.parquet"),
        sales_schema(),
        vec![
            Arc::new(StringArray::from(vec!["eu"])),
            Arc::new(Int32Array::from(vec![5])),
        ],
    )?;
    let not_parquet = dir.join("not_parquet.parquet");
    fs::write(&not_parquet, "this is plain text, not a Parquet file\n")?;
    println!("wrote {}", not_parquet.display());
    Ok(())
}
