//! Catalog metadata calls (flight-sql spec "Catalog metadata", "Type
//! information", "Keys"; flight-sql-metadata-ingest design D2, D3).
//!
//! Each call's ticket is the command itself; the catalog is read when the
//! ticket is redeemed. The catalog filter is applied here, the `LIKE` patterns
//! by arrow-flight's builders.

use std::sync::{Arc, LazyLock};

use arrow_flight::sql::metadata::{
    GetDbSchemasBuilder, GetTableTypesBuilder, GetTablesBuilder, XdbcTypeInfo, XdbcTypeInfoData,
    XdbcTypeInfoDataBuilder,
};
use arrow_flight::sql::{
    CommandGetCatalogs, CommandGetDbSchemas, CommandGetPrimaryKeys, CommandGetTables,
    CommandGetXdbcTypeInfo, Nullable, Searchable, XdbcDataType, XdbcDatetimeSubcode,
};
use datafusion::arrow::array::{ArrayRef, Int32Builder, StringBuilder};
use datafusion::arrow::datatypes::{DataType, Field, Schema, SchemaRef};
use datafusion::arrow::record_batch::RecordBatch;
use scratchdb_core::{CATALOG, ObjectKind, Session};
use tonic::Status;

use crate::errors::status;
use crate::types::wire_schema;

/// Table types, as `GetTableTypes` lists them (in order).
pub(crate) const TABLE_TYPES: [&str; 3] = ["SYSTEM TABLE", "TABLE", "VIEW"];

fn table_type(kind: ObjectKind) -> &'static str {
    match kind {
        ObjectKind::System => "SYSTEM TABLE",
        ObjectKind::Table => "TABLE",
        ObjectKind::View => "VIEW",
    }
}

fn internal(e: impl std::fmt::Display) -> Status {
    Status::internal(format!("cannot build the metadata result: {e}"))
}

/// Whether a catalog filter matches `scratchdb`: absent, empty or the name.
fn catalog_matches(catalog: Option<&str>) -> bool {
    catalog.is_none_or(|c| c.is_empty() || c == CATALOG)
}

pub(crate) fn catalogs(query: CommandGetCatalogs) -> Result<RecordBatch, Status> {
    let mut builder = query.into_builder();
    builder.append(CATALOG);
    builder.build().map_err(internal)
}

pub(crate) fn schemas_builder(query: &CommandGetDbSchemas) -> GetDbSchemasBuilder {
    GetDbSchemasBuilder::new(None::<String>, query.db_schema_filter_pattern.clone())
}

pub(crate) fn schemas(
    session: &Session,
    query: &CommandGetDbSchemas,
) -> Result<RecordBatch, Status> {
    let mut builder = schemas_builder(query);
    if catalog_matches(query.catalog.as_deref()) {
        for schema in session.schema_names().map_err(|e| status(&e))? {
            builder.append(CATALOG, schema);
        }
    }
    builder.build().map_err(internal)
}

pub(crate) fn tables_builder(query: &CommandGetTables) -> GetTablesBuilder {
    GetTablesBuilder::new(
        None::<String>,
        query.db_schema_filter_pattern.clone(),
        query.table_name_filter_pattern.clone(),
        query.table_types.clone(),
        query.include_schema,
    )
}

pub(crate) async fn tables(
    session: &Session,
    query: &CommandGetTables,
) -> Result<RecordBatch, Status> {
    let mut builder = tables_builder(query);
    if catalog_matches(query.catalog.as_deref()) {
        let objects = session.catalog_objects().await.map_err(|e| status(&e))?;
        let empty = Schema::empty();
        for object in objects {
            let ty = table_type(object.kind);
            if !query.table_types.is_empty() && !query.table_types.iter().any(|t| t == ty) {
                continue;
            }
            let schema = if query.include_schema {
                session
                    .object_schema(&object.schema, &object.name)
                    .await
                    .map_err(|e| status(&e))?
                    .map(|s| wire_schema(&s))
            } else {
                None
            };
            builder
                .append(
                    CATALOG,
                    &object.schema,
                    &object.name,
                    ty,
                    schema.as_deref().unwrap_or(&empty),
                )
                .map_err(internal)?;
        }
    }
    builder.build().map_err(internal)
}

pub(crate) fn table_types_builder() -> GetTableTypesBuilder {
    GetTableTypesBuilder::new()
}

pub(crate) fn table_types() -> Result<RecordBatch, Status> {
    let mut builder = table_types_builder();
    for ty in TABLE_TYPES {
        builder.append(ty);
    }
    builder.build().map_err(internal)
}

fn xdbc(
    name: &str,
    data_type: XdbcDataType,
    column_size: Option<i32>,
    subcode: Option<XdbcDatetimeSubcode>,
) -> XdbcTypeInfo {
    use XdbcDataType as X;
    let numeric = matches!(
        data_type,
        X::XdbcTinyint
            | X::XdbcSmallint
            | X::XdbcInteger
            | X::XdbcBigint
            | X::XdbcReal
            | X::XdbcDouble
            | X::XdbcDecimal
    );
    let (prefix, suffix) = match data_type {
        X::XdbcVarchar => (Some("'".to_string()), Some("'".to_string())),
        X::XdbcDate => (Some("DATE '".to_string()), Some("'".to_string())),
        X::XdbcTime => (Some("TIME '".to_string()), Some("'".to_string())),
        X::XdbcTimestamp => (Some("TIMESTAMP '".to_string()), Some("'".to_string())),
        _ => (None, None),
    };
    let decimal = data_type == X::XdbcDecimal;
    XdbcTypeInfo {
        type_name: name.to_string(),
        data_type,
        column_size,
        literal_prefix: prefix,
        literal_suffix: suffix,
        create_params: decimal.then(|| vec!["precision".to_string(), "scale".to_string()]),
        nullable: Nullable::NullabilityNullable,
        case_sensitive: data_type == X::XdbcVarchar,
        searchable: if data_type == X::XdbcVarbinary {
            Searchable::None
        } else {
            Searchable::Full
        },
        unsigned_attribute: numeric.then_some(false),
        fixed_prec_scale: decimal,
        auto_increment: Some(false),
        local_type_name: Some(name.to_string()),
        minimum_scale: decimal.then_some(0),
        maximum_scale: decimal.then_some(38),
        sql_data_type: data_type,
        datetime_subcode: subcode,
        num_prec_radix: match data_type {
            X::XdbcReal | X::XdbcDouble => Some(2),
            _ if numeric => Some(10),
            _ => None,
        },
        interval_precision: None,
    }
}

/// The types of `GetXdbcTypeInfo` (design D3), built once.
static XDBC_TYPES: LazyLock<Result<XdbcTypeInfoData, String>> = LazyLock::new(|| {
    use XdbcDataType as X;
    use XdbcDatetimeSubcode as S;
    let mut builder = XdbcTypeInfoDataBuilder::new();
    for info in [
        xdbc("BOOLEAN", X::XdbcBit, None, None),
        xdbc("TINYINT", X::XdbcTinyint, Some(3), None),
        xdbc("SMALLINT", X::XdbcSmallint, Some(5), None),
        xdbc("INTEGER", X::XdbcInteger, Some(10), None),
        xdbc("BIGINT", X::XdbcBigint, Some(19), None),
        xdbc("REAL", X::XdbcReal, Some(24), None),
        xdbc("DOUBLE", X::XdbcDouble, Some(53), None),
        xdbc("DECIMAL", X::XdbcDecimal, Some(38), None),
        xdbc("VARCHAR", X::XdbcVarchar, None, None),
        xdbc("BYTEA", X::XdbcVarbinary, None, None),
        xdbc("DATE", X::XdbcDate, Some(10), Some(S::XdbcSubcodeYear)),
        xdbc("TIME", X::XdbcTime, Some(18), Some(S::XdbcSubcodeTime)),
        xdbc(
            "TIMESTAMP",
            X::XdbcTimestamp,
            Some(29),
            Some(S::XdbcSubcodeTimestamp),
        ),
        xdbc(
            "TIMESTAMP WITH TIME ZONE",
            X::XdbcTimestamp,
            Some(35),
            Some(S::XdbcSubcodeTimestampWithTimezone),
        ),
        xdbc("INTERVAL", X::XdbcInterval, None, None),
    ] {
        builder.append(info);
    }
    builder.build().map_err(|e| e.to_string())
});

pub(crate) fn xdbc_types() -> Result<&'static XdbcTypeInfoData, Status> {
    XDBC_TYPES.as_ref().map_err(internal)
}

pub(crate) fn xdbc_type_info(query: CommandGetXdbcTypeInfo) -> Result<RecordBatch, Status> {
    query.into_builder(xdbc_types()?).build().map_err(internal)
}

/// Result schema of `GetPrimaryKeys` (FlightSql.proto).
pub(crate) static PRIMARY_KEYS_SCHEMA: LazyLock<SchemaRef> = LazyLock::new(|| {
    Arc::new(Schema::new(vec![
        Field::new("catalog_name", DataType::Utf8, true),
        Field::new("db_schema_name", DataType::Utf8, true),
        Field::new("table_name", DataType::Utf8, false),
        Field::new("column_name", DataType::Utf8, false),
        Field::new("key_name", DataType::Utf8, true),
        Field::new("key_sequence", DataType::Int32, false),
    ]))
});

/// Result schema of `GetExportedKeys`, `GetImportedKeys` and
/// `GetCrossReference` (FlightSql.proto).
pub(crate) static FOREIGN_KEYS_SCHEMA: LazyLock<SchemaRef> = LazyLock::new(|| {
    Arc::new(Schema::new(vec![
        Field::new("pk_catalog_name", DataType::Utf8, true),
        Field::new("pk_db_schema_name", DataType::Utf8, true),
        Field::new("pk_table_name", DataType::Utf8, false),
        Field::new("pk_column_name", DataType::Utf8, false),
        Field::new("fk_catalog_name", DataType::Utf8, true),
        Field::new("fk_db_schema_name", DataType::Utf8, true),
        Field::new("fk_table_name", DataType::Utf8, false),
        Field::new("fk_column_name", DataType::Utf8, false),
        Field::new("key_sequence", DataType::Int32, false),
        Field::new("fk_key_name", DataType::Utf8, true),
        Field::new("pk_key_name", DataType::Utf8, true),
        Field::new("update_rule", DataType::UInt8, false),
        Field::new("delete_rule", DataType::UInt8, false),
    ]))
});

pub(crate) async fn primary_keys(
    session: &Session,
    query: &CommandGetPrimaryKeys,
) -> Result<RecordBatch, Status> {
    let mut catalogs = StringBuilder::new();
    let mut schemas = StringBuilder::new();
    let mut tables = StringBuilder::new();
    let mut columns = StringBuilder::new();
    let mut names = StringBuilder::new();
    let mut sequences = Int32Builder::new();
    if catalog_matches(query.catalog.as_deref()) {
        let candidates = match &query.db_schema {
            Some(schema) => vec![schema.clone()],
            None => session.schema_names().map_err(|e| status(&e))?,
        };
        for schema in candidates {
            let key = session
                .primary_key(&schema, &query.table)
                .await
                .map_err(|e| status(&e))?;
            for (i, column) in key.into_iter().flatten().enumerate() {
                catalogs.append_value(CATALOG);
                schemas.append_value(&schema);
                tables.append_value(&query.table);
                columns.append_value(column);
                names.append_null();
                sequences.append_value(i32::try_from(i + 1).unwrap_or(i32::MAX));
            }
        }
    }
    let arrays: Vec<ArrayRef> = vec![
        Arc::new(catalogs.finish()),
        Arc::new(schemas.finish()),
        Arc::new(tables.finish()),
        Arc::new(columns.finish()),
        Arc::new(names.finish()),
        Arc::new(sequences.finish()),
    ];
    RecordBatch::try_new(Arc::clone(&PRIMARY_KEYS_SCHEMA), arrays).map_err(internal)
}

pub(crate) fn no_foreign_keys() -> RecordBatch {
    RecordBatch::new_empty(Arc::clone(&FOREIGN_KEYS_SCHEMA))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn catalog_filter() {
        assert!(catalog_matches(None));
        assert!(catalog_matches(Some("")));
        assert!(catalog_matches(Some("scratchdb")));
        assert!(!catalog_matches(Some("other")));
        assert!(!catalog_matches(Some("SCRATCHDB")));
    }

    #[test]
    fn xdbc_types_build() {
        let data = xdbc_types().unwrap_or_else(|e| panic!("{e}"));
        let batch = data.record_batch(None).unwrap_or_else(|e| panic!("{e}"));
        assert_eq!(batch.num_rows(), 15);
    }
}
