//! Leaves a table on disk after appends and a copy-on-write delete, for
//! reading with other Iceberg implementations (interop.sh).
//! Usage: cargo run --example leave_table -- <warehouse dir>

use std::collections::HashMap;
use std::sync::Arc;

use datafusion::arrow::array::{Int64Array, RecordBatch, StringArray};
use iceberg::arrow::schema_to_arrow_schema;
use iceberg::spec::{NestedField, PrimitiveType, Schema, Type};
use iceberg::{Catalog, NamespaceIdent, TableCreation, TableIdent};
use table_format_spike::catalog::FileCatalog;
use table_format_spike::dml::{delete_where, write_data_files};
use table_format_spike::replace_files::replace_files;

#[tokio::main]
async fn main() -> iceberg::Result<()> {
    let dir = std::env::args().nth(1).expect("warehouse dir");
    let catalog = FileCatalog::new(&dir)?;
    let ns = NamespaceIdent::new("s".into());
    catalog.create_namespace(&ns, HashMap::new()).await?;
    let schema = Schema::builder()
        .with_fields(vec![
            NestedField::required(1, "id", Type::Primitive(PrimitiveType::Long)).into(),
            NestedField::optional(2, "name", Type::Primitive(PrimitiveType::String)).into(),
        ])
        .build()?;
    catalog
        .create_table(&ns, TableCreation::builder().name("t".into()).schema(schema).build())
        .await?;
    let ident = TableIdent::new(ns, "t".into());
    for r in [1..101i64, 101..201, 201..301] {
        let table = catalog.load_table(&ident).await?;
        let arrow = Arc::new(schema_to_arrow_schema(table.metadata().current_schema())?);
        let names: Vec<Option<String>> = r.clone().map(|i| (i % 10 != 0).then(|| format!("n{i}"))).collect();
        let batch = RecordBatch::try_new(
            arrow,
            vec![Arc::new(Int64Array::from_iter_values(r)), Arc::new(StringArray::from(names))],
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
