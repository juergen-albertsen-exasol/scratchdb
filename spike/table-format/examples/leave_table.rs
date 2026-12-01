//! Leaves a table on disk after appends and a copy-on-write delete, for
//! reading with other Iceberg implementations (interop.sh).
//! Usage: cargo run --example leave_table -- <warehouse dir>

use std::collections::HashMap;
use std::sync::Arc;

use datafusion::arrow::array::{ArrayRef, Int64Array, RecordBatch, StringArray, TimestampMicrosecondArray, TimestampNanosecondArray};
use iceberg::arrow::schema_to_arrow_schema;
use iceberg::spec::{FormatVersion, NestedField, PrimitiveType, Schema, Type};
use iceberg::{Catalog, NamespaceIdent, TableCreation, TableIdent};
use table_format_spike::catalog::FileCatalog;
use table_format_spike::dml::{delete_where, write_data_files};
use table_format_spike::replace_files::replace_files;

#[tokio::main]
async fn main() -> iceberg::Result<()> {
    let dir = std::env::args().nth(1).expect("warehouse dir");
    let catalog = FileCatalog::new(&dir)?;
    // SPIKE_FORMAT=3 writes a v3 table with a nanosecond timestamp column.
    let v3 = std::env::var("SPIKE_FORMAT").as_deref() == Ok("3");
    let ns = NamespaceIdent::new("s".into());
    catalog.create_namespace(&ns, HashMap::new()).await?;
    let schema = Schema::builder()
        .with_fields(vec![
            NestedField::required(1, "id", Type::Primitive(PrimitiveType::Long)).into(),
            NestedField::optional(2, "name", Type::Primitive(PrimitiveType::String)).into(),
            NestedField::optional(3, "ts", Type::Primitive(if v3 { PrimitiveType::TimestampNs } else { PrimitiveType::Timestamp })).into(),
        ])
        .build()?;
    catalog
        .create_table(&ns, TableCreation::builder()
                .name("t".into())
                .schema(schema)
                .format_version(if v3 { FormatVersion::V3 } else { FormatVersion::V2 })
                .build())
        .await?;
    let ident = TableIdent::new(ns, "t".into());
    for r in [1..101i64, 101..201, 201..301] {
        let table = catalog.load_table(&ident).await?;
        let arrow = Arc::new(schema_to_arrow_schema(table.metadata().current_schema())?);
        let names: Vec<Option<String>> = r.clone().map(|i| (i % 10 != 0).then(|| format!("n{i}"))).collect();
        let batch = RecordBatch::try_new(
            arrow,
            vec![
                Arc::new(Int64Array::from_iter_values(r.clone())),
                Arc::new(StringArray::from(names)),
                ts_column(v3, r),
            ],
        )
        .unwrap();
        let files = write_data_files(&table, vec![batch]).await?;
        replace_files(&catalog, &table, &[], files).await?;
    }
    delete_where(&catalog, &ident, "id BETWEEN 150 AND 160").await?;
    let table = catalog.load_table(&ident).await?;
    println!("{}", table.metadata_location().unwrap());
    Ok(())
}

/// 2026-12-01 00:00:00 plus id nanoseconds (v3) or microseconds (v2).
fn ts_column(v3: bool, ids: std::ops::Range<i64>) -> ArrayRef {
    if v3 {
        Arc::new(TimestampNanosecondArray::from_iter_values(ids.map(|i| 1_796_083_200_000_000_000 + i)))
    } else {
        Arc::new(TimestampMicrosecondArray::from_iter_values(ids.map(|i| 1_796_083_200_000_000 + i)))
    }
}
