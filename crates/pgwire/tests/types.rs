//! pg-wire spec: "Result types".

mod common;

use chrono::{NaiveDate, NaiveDateTime};
use common::{Item, Must, Raw, Server};
use rust_decimal::Decimal;
use tokio_postgres::types::Type;

const SCALARS: &str = "SELECT 1 AS i, CAST(2 AS BIGINT) AS b, 1.5 AS f, \
    CAST(1.25 AS DECIMAL(5,2)) AS d, 'x' AS s, true AS t, DATE '2024-01-02' AS dt, \
    TIMESTAMP '2024-01-02 03:04:05' AS ts";

fn some(values: &[&str]) -> Vec<Option<String>> {
    values.iter().map(|v| Some((*v).to_string())).collect()
}

// Scenario: Scalar types in text format
#[tokio::test]
async fn scalar_types_in_text_format() {
    let server = Server::start().await;
    let mut raw = Raw::connect(server.port).await;
    let items = raw.simple_query(SCALARS).await;
    let oids = [
        Type::INT8,
        Type::INT8,
        Type::FLOAT8,
        Type::NUMERIC,
        Type::VARCHAR,
        Type::BOOL,
        Type::DATE,
        Type::TIMESTAMP,
    ];
    let names = ["i", "b", "f", "d", "s", "t", "dt", "ts"];
    let columns: Vec<(String, u32)> = names
        .iter()
        .zip(oids.iter())
        .map(|(n, t)| ((*n).to_string(), t.oid()))
        .collect();
    assert_eq!(
        items,
        vec![
            Item::Columns(columns),
            Item::Row(some(&[
                "1",
                "2",
                "1.5",
                "1.25",
                "x",
                "t",
                "2024-01-02",
                "2024-01-02 03:04:05"
            ])),
            Item::Tag("SELECT 1".into()),
        ]
    );
}

// Scenario: Binary format round trip
#[tokio::test]
async fn binary_format_round_trip() {
    let server = Server::start().await;
    let client = server.connect().await;
    let row = client.query_one(SCALARS, &[]).await.must();
    assert_eq!(row.get::<_, i64>("i"), 1);
    assert_eq!(row.get::<_, i64>("b"), 2);
    assert_eq!(row.get::<_, f64>("f"), 1.5);
    assert_eq!(row.get::<_, Decimal>("d"), Decimal::new(125, 2));
    assert_eq!(row.get::<_, String>("s"), "x");
    assert!(row.get::<_, bool>("t"));
    assert_eq!(
        row.get::<_, NaiveDate>("dt"),
        NaiveDate::from_ymd_opt(2024, 1, 2).must()
    );
    let ts: NaiveDateTime = row.get("ts");
    assert_eq!(ts.to_string(), "2024-01-02 03:04:05");

    // More binary encodings: small ints, float4, bytea, time, timestamptz,
    // interval, large and negative numerics, unsigned.
    let row = client
        .query_one(
            "SELECT CAST(1 AS TINYINT) AS t8, CAST(7 AS SMALLINT) AS s, CAST(2.5 AS REAL) AS r, \
             CAST('ab' AS BYTEA) AS by, CAST('03:04:05.25' AS TIME) AS tm, \
             arrow_cast(TIMESTAMP '2024-01-02 03:04:05', 'Timestamp(Microsecond, Some(\"UTC\"))') AS tz, \
             INTERVAL '1 month 2 days 3 hours' AS iv, \
             CAST(-12345.6789 AS DECIMAL(12,4)) AS neg, \
             CAST(18446744073709551615 AS BIGINT UNSIGNED) AS u",
            &[],
        )
        .await
        .must();
    assert_eq!(row.get::<_, i16>("t8"), 1);
    assert_eq!(row.get::<_, i16>("s"), 7);
    assert_eq!(row.get::<_, f32>("r"), 2.5);
    assert_eq!(row.get::<_, Vec<u8>>("by"), b"ab".to_vec());
    assert_eq!(
        row.get::<_, chrono::NaiveTime>("tm").to_string(),
        "03:04:05.250"
    );
    assert_eq!(
        row.get::<_, chrono::DateTime<chrono::Utc>>("tz")
            .to_rfc3339(),
        "2024-01-02T03:04:05+00:00"
    );
    assert_eq!(row.get::<_, Decimal>("neg").to_string(), "-12345.6789");
    let iv = row.columns().iter().find(|c| c.name() == "iv");
    assert_eq!(iv.map(|c| c.type_()), Some(&Type::INTERVAL));
    assert_eq!(
        row.get::<_, Decimal>("u").to_string(),
        "18446744073709551615"
    );
}

// Scenario: NULLs
#[tokio::test]
async fn nulls() {
    let server = Server::start().await;
    let client = server.connect().await;
    let sql = "SELECT CAST(NULL AS INTEGER) AS i, CAST(NULL AS VARCHAR) AS s";
    let row = client.query_one(sql, &[]).await.must();
    let types: Vec<&Type> = row.columns().iter().map(|c| c.type_()).collect();
    assert_eq!(types, vec![&Type::INT4, &Type::VARCHAR]);
    assert_eq!(row.get::<_, Option<i32>>(0), None);
    assert_eq!(row.get::<_, Option<String>>(1), None);

    let mut raw = Raw::connect(server.port).await;
    let items = raw.simple_query(sql).await;
    assert!(items.contains(&Item::Row(vec![None, None])), "{items:?}");
}

// Scenario: Arrays
#[tokio::test]
async fn arrays() {
    let server = Server::start().await;
    let mut raw = Raw::connect(server.port).await;
    let items = raw.simple_query("SELECT make_array(1, 2, NULL) AS a").await;
    assert_eq!(
        items,
        vec![
            Item::Columns(vec![("a".into(), Type::INT8_ARRAY.oid())]),
            Item::Row(some(&["{1,2,NULL}"])),
            Item::Tag("SELECT 1".into()),
        ]
    );
    // Binary arrays decode with NULL elements.
    let client = server.connect().await;
    let row = client
        .query_one("SELECT make_array(1, 2, NULL) AS a", &[])
        .await
        .must();
    assert_eq!(
        row.get::<_, Vec<Option<i64>>>(0),
        vec![Some(1), Some(2), None]
    );
    let row = client
        .query_one("SELECT make_array('a b', 'c') AS a", &[])
        .await
        .must();
    assert_eq!(row.get::<_, Vec<String>>(0), vec!["a b", "c"]);
}

// Scenario: Unmapped type falls back to text
#[tokio::test]
async fn unmapped_type_falls_back_to_text() {
    let server = Server::start().await;
    let mut raw = Raw::connect(server.port).await;
    let items = raw.simple_query("SELECT named_struct('x', 1) AS s").await;
    assert_eq!(
        items,
        vec![
            Item::Columns(vec![("s".into(), Type::TEXT.oid())]),
            Item::Row(some(&["{x: 1}"])),
            Item::Tag("SELECT 1".into()),
        ]
    );
    let client = server.connect().await;
    let row = client
        .query_one("SELECT named_struct('x', 1) AS s", &[])
        .await
        .must();
    assert_eq!(row.get::<_, String>(0), "{x: 1}");
}
