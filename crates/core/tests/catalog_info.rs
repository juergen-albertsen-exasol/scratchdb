//! Catalog listing for protocol metadata calls (flight-sql spec "Catalog
//! metadata", "Keys"; flight-sql-metadata-ingest design D1).

use datafusion::arrow::datatypes::DataType;
use scratchdb_core::{CatalogObject, Database, ObjectKind, Session};

async fn run(session: &Session, sql: &str) {
    if let Err(e) = session.execute(sql).await {
        panic!("{sql}: {e}");
    }
}

fn object(schema: &str, name: &str, kind: ObjectKind) -> CatalogObject {
    CatalogObject {
        schema: schema.into(),
        name: name.into(),
        kind,
    }
}

async fn fixture() -> Session {
    let s = Database::new().session();
    run(
        &s,
        "CREATE SCHEMA sales; \
         CREATE TABLE sales.orders (id INTEGER PRIMARY KEY, note VARCHAR NOT NULL, amount DECIMAL(10,2)); \
         CREATE TABLE t (a BIGINT); \
         CREATE VIEW v AS SELECT 1 AS one; \
         CREATE TABLE k (b INTEGER, a INTEGER, PRIMARY KEY (a, b))",
    )
    .await;
    s
}

#[tokio::test]
async fn schema_names_include_system_schemas() {
    let s = fixture().await;
    let names = s.schema_names().unwrap_or_else(|e| panic!("{e}"));
    assert_eq!(
        names,
        ["information_schema", "pg_catalog", "public", "sales"]
    );
}

#[tokio::test]
async fn objects_have_kinds() {
    let s = fixture().await;
    let objects = s.catalog_objects().await.unwrap_or_else(|e| panic!("{e}"));
    let user: Vec<_> = objects
        .iter()
        .filter(|o| o.kind != ObjectKind::System)
        .cloned()
        .collect();
    assert_eq!(
        user,
        [
            object("public", "k", ObjectKind::Table),
            object("public", "t", ObjectKind::Table),
            object("public", "v", ObjectKind::View),
            object("sales", "orders", ObjectKind::Table),
        ]
    );
    assert!(objects.contains(&object("information_schema", "columns", ObjectKind::System)));
    assert!(objects.contains(&object("pg_catalog", "pg_class", ObjectKind::System)));
    assert!(
        objects
            .iter()
            .filter(|o| o.schema == "information_schema" || o.schema == "pg_catalog")
            .all(|o| o.kind == ObjectKind::System)
    );
}

#[tokio::test]
async fn object_schema_is_declared() {
    let s = fixture().await;
    let schema = s
        .object_schema("sales", "orders")
        .await
        .unwrap_or_else(|e| panic!("{e}"))
        .unwrap_or_else(|| panic!("no schema"));
    let fields: Vec<_> = schema
        .fields()
        .iter()
        .map(|f| (f.name().as_str(), f.data_type().clone(), f.is_nullable()))
        .collect();
    assert_eq!(
        fields,
        [
            ("id", DataType::Int32, false),
            ("note", DataType::Utf8View, false),
            ("amount", DataType::Decimal128(10, 2), true),
        ]
    );
    let view = s
        .object_schema("public", "v")
        .await
        .unwrap_or_else(|e| panic!("{e}"));
    assert_eq!(view.map(|v| v.fields().len()), Some(1));
    let missing = s
        .object_schema("public", "nope")
        .await
        .unwrap_or_else(|e| panic!("{e}"));
    assert!(missing.is_none());
}

#[tokio::test]
async fn primary_key_in_key_order() {
    let s = fixture().await;
    let key = |schema: &'static str, name: &'static str| {
        let s = &s;
        async move {
            s.primary_key(schema, name)
                .await
                .unwrap_or_else(|e| panic!("{e}"))
        }
    };
    assert_eq!(key("sales", "orders").await, Some(vec!["id".to_string()]));
    assert_eq!(
        key("public", "k").await,
        Some(vec!["a".to_string(), "b".to_string()])
    );
    assert_eq!(key("public", "t").await, None);
    assert_eq!(key("public", "v").await, None);
    assert_eq!(key("public", "nope").await, None);
}
