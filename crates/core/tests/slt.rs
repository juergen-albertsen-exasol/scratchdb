//! SQL logic test runner: executes every `tests/slt/**/*.slt` file against a
//! fresh `Session`, with the repository root as working directory.
//!
//! Run a subset with `cargo test -p scratchdb-core --test slt -- <filter>`,
//! where `<filter>` is a substring of the file path.

use std::path::{Path, PathBuf};

use async_trait::async_trait;
use datafusion::arrow::array::Array;
use datafusion::arrow::datatypes::DataType;
use datafusion::arrow::util::display::{ArrayFormatter, FormatOptions};
use scratchdb_core::{Database, Error, Session};
use sqllogictest::{AsyncDB, DBOutput, DefaultColumnType, Runner};

struct SltSession(Session);

#[async_trait]
impl AsyncDB for SltSession {
    type Error = Error;
    type ColumnType = DefaultColumnType;

    async fn run(&mut self, sql: &str) -> Result<DBOutput<Self::ColumnType>, Self::Error> {
        let mut results = self.0.execute(sql).await?;
        let Some(result) = results.pop() else {
            return Ok(DBOutput::StatementComplete(0));
        };
        if !result.has_columns() {
            return Ok(DBOutput::StatementComplete(0));
        }
        let types = result
            .schema
            .fields()
            .iter()
            .map(|f| column_type(f.data_type()))
            .collect();
        let options = FormatOptions::default().with_null("NULL");
        let mut rows = Vec::new();
        for batch in &result.batches {
            let formatters = batch
                .columns()
                .iter()
                .map(|c| ArrayFormatter::try_new(c.as_ref(), &options))
                .collect::<Result<Vec<_>, _>>()?;
            for row in 0..batch.num_rows() {
                rows.push(
                    formatters
                        .iter()
                        .zip(batch.columns())
                        .map(|(f, col)| {
                            let s = f.value(row).to_string();
                            if s.is_empty() && !col.is_null(row) {
                                "(empty)".to_string()
                            } else {
                                s
                            }
                        })
                        .collect(),
                );
            }
        }
        Ok(DBOutput::Rows { types, rows })
    }

    async fn shutdown(&mut self) {}

    fn engine_name(&self) -> &str {
        "scratchdb"
    }
}

fn column_type(dt: &DataType) -> DefaultColumnType {
    if dt.is_integer() {
        DefaultColumnType::Integer
    } else if dt.is_floating() || matches!(dt, DataType::Decimal128(..) | DataType::Decimal256(..))
    {
        DefaultColumnType::FloatingPoint
    } else if matches!(
        dt,
        DataType::Utf8 | DataType::Utf8View | DataType::LargeUtf8
    ) {
        DefaultColumnType::Text
    } else {
        DefaultColumnType::Any
    }
}

fn collect_files(dir: &Path, out: &mut Vec<PathBuf>) -> std::io::Result<()> {
    for entry in std::fs::read_dir(dir)? {
        let path = entry?.path();
        if path.is_dir() {
            collect_files(&path, out)?;
        } else if path.extension().is_some_and(|e| e == "slt") {
            out.push(path);
        }
    }
    Ok(())
}

fn main() {
    let repo_root = Path::new(env!("CARGO_MANIFEST_DIR")).join("../..");
    if let Err(e) = std::env::set_current_dir(&repo_root) {
        eprintln!("cannot change to repository root: {e}");
        std::process::exit(1);
    }
    // libtest passes flags such as --nocapture; the first free argument filters files.
    let filter = std::env::args().skip(1).find(|a| !a.starts_with('-'));

    let mut files = Vec::new();
    if let Err(e) = collect_files(Path::new("tests/slt"), &mut files) {
        eprintln!("cannot read tests/slt: {e}");
        std::process::exit(1);
    }
    files.sort();
    files.retain(|f| {
        filter
            .as_ref()
            .is_none_or(|p| f.to_string_lossy().contains(p.as_str()))
    });

    let runtime = match tokio::runtime::Runtime::new() {
        Ok(rt) => rt,
        Err(e) => {
            eprintln!("cannot start tokio: {e}");
            std::process::exit(1);
        }
    };
    let mut failures = 0;
    for file in &files {
        let mut runner = Runner::new(|| async { Ok(SltSession(Database::new().session())) });
        match runtime.block_on(runner.run_file_async(file)) {
            Ok(()) => println!("ok      {}", file.display()),
            Err(e) => {
                failures += 1;
                println!("FAILED  {}\n{}\n", file.display(), e.display(true));
            }
        }
    }
    println!("\n{} slt files, {} failed", files.len(), failures);
    if failures > 0 {
        std::process::exit(1);
    }
}
