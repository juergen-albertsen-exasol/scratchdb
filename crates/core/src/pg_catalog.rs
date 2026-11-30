//! The Postgres system catalog `pg_catalog` (pg-catalog spec; design D1–D5).
//!
//! `pg_namespace`, `pg_class` and `pg_attribute` describe scratchdb's own
//! objects and are built here, with OIDs from the database's [`Oids`] and
//! Postgres types from [`crate::types::pg_type`], so they agree with what the
//! Postgres wire protocol reports. Every other table, the Postgres helper
//! functions and the rewrites of Postgres-only syntax come from the
//! `datafusion-pg-catalog` crate. The schema is read-only.

use std::collections::HashMap;
use std::ops::ControlFlow;
use std::sync::{Arc, Mutex, OnceLock, Weak};

use async_trait::async_trait;
use datafusion::arrow::array::{
    ArrayRef, BooleanArray, Float64Array, Int16Array, Int32Array, ListBuilder, RecordBatch,
    StringArray, StringBuilder,
};
use datafusion::arrow::datatypes::{DataType, Field, Schema, SchemaRef};
use datafusion::catalog::{CatalogProvider, SchemaProvider, Session as CatalogSession};
use datafusion::common::{ScalarValue, plan_err};
use datafusion::datasource::{MemTable, TableProvider, TableType};
use datafusion::error::{DataFusionError, Result};
use datafusion::execution::session_state::SessionStateBuilder;
use datafusion::logical_expr::dml::InsertOp;
use datafusion::logical_expr::{
    ColumnarValue, Expr, ScalarFunctionArgs, ScalarUDF, ScalarUDFImpl, Signature,
    TableProviderFilterPushDown, Volatility,
};
use datafusion::physical_plan::ExecutionPlan;
use datafusion::prelude::SessionContext;
use datafusion::sql::sqlparser::ast::{
    Expr as SqlExpr, FunctionArguments, Ident, Query, SelectItem, SetExpr, Statement, VisitMut,
    VisitorMut,
};
use datafusion::sql::sqlparser::dialect::PostgreSqlDialect;
use datafusion::sql::sqlparser::parser::Parser;
use datafusion::sql::sqlparser::tokenizer::Token;
use datafusion_pg_catalog::pg_catalog::catalog_info::CatalogInfo;
use datafusion_pg_catalog::pg_catalog::context::EmptyContextProvider;
use datafusion_pg_catalog::pg_catalog::oid_field::{kind, oid_field};
use datafusion_pg_catalog::pg_catalog::{
    PG_CATALOG_TABLES, PgCatalogSchemaProvider, PgCatalogStaticTables, array_bounds_udf,
    create_current_database_udf, create_current_schema_udf, create_pg_backend_pid_udf,
    create_pg_encoding_to_char_udf, create_pg_get_constraintdef,
    create_pg_get_partition_ancestors_udf, create_pg_get_partkeydef_udf,
    create_pg_get_statisticsobjdef_columns_udf, create_pg_relation_is_publishable_udf,
    create_pg_relation_size_udf, create_pg_stat_get_numscans, create_pg_total_relation_size_udf,
    format_type, generate_series_arg_coercion, has_privilege_udf, oid_type_planner,
    pg_get_expr_udf, quote_ident_udf,
};
use datafusion_pg_catalog::sql::PostgresCompatibilityParser;
use postgres_types::Type as PgType;

use crate::database::{CATALOG, DEFAULT_SCHEMA};
use crate::table::declared_schema;
use crate::types::{pg_type, pg_typmod};

/// Name of the schema.
pub(crate) const PG_CATALOG: &str = "pg_catalog";
/// Postgres's `information_schema`, listed in `pg_namespace` only.
const INFORMATION_SCHEMA: &str = "information_schema";
/// The one user (pg-wire design D5); step 4 makes this the session's user.
pub(crate) const USER: &str = "scratchdb";
/// OID of the bootstrap superuser in Postgres, the owner of every object.
const OWNER_OID: i32 = 10;
/// OID of the `heap` access method, `pg_class.relam` of tables.
const HEAP_AM_OID: i32 = 2;
const PG_CATALOG_OID: u32 = 11;
const PUBLIC_OID: u32 = 2200;
/// Postgres's first OID for user objects.
const FIRST_USER_OID: u32 = 16384;

fn read_only() -> DataFusionError {
    DataFusionError::Plan(format!("{PG_CATALOG} is read-only"))
}

// --- OIDs -------------------------------------------------------------------

#[derive(Debug, Clone, PartialEq, Eq, Hash)]
enum OidKey {
    Namespace(String),
    Relation(String, String),
}

/// OIDs of scratchdb objects, shared by all sessions of a database so they are
/// stable for the lifetime of the process (spec "Stable OIDs"; design D3).
#[derive(Debug)]
pub(crate) struct Oids {
    inner: Mutex<OidMap>,
}

#[derive(Debug)]
struct OidMap {
    by_key: HashMap<OidKey, u32>,
    relations: HashMap<u32, (String, String)>,
    next: u32,
}

impl Default for Oids {
    fn default() -> Self {
        let by_key = HashMap::from([
            (OidKey::Namespace(PG_CATALOG.into()), PG_CATALOG_OID),
            (OidKey::Namespace(DEFAULT_SCHEMA.into()), PUBLIC_OID),
        ]);
        Self {
            inner: Mutex::new(OidMap {
                by_key,
                relations: HashMap::new(),
                next: FIRST_USER_OID,
            }),
        }
    }
}

impl Oids {
    fn get(&self, key: OidKey) -> u32 {
        let mut map = self.inner.lock().unwrap_or_else(|p| p.into_inner());
        if let Some(oid) = map.by_key.get(&key) {
            return *oid;
        }
        let oid = map.next;
        map.next += 1;
        if let OidKey::Relation(schema, name) = &key {
            map.relations.insert(oid, (schema.clone(), name.clone()));
        }
        map.by_key.insert(key, oid);
        oid
    }

    fn namespace(&self, name: &str) -> u32 {
        self.get(OidKey::Namespace(name.to_string()))
    }

    fn relation(&self, schema: &str, name: &str) -> u32 {
        self.get(OidKey::Relation(schema.to_string(), name.to_string()))
    }

    /// The schema of the relation with this OID, if one was ever assigned.
    fn relation_schema(&self, oid: i64) -> Option<String> {
        let oid = u32::try_from(oid).ok()?;
        let map = self.inner.lock().unwrap_or_else(|p| p.into_inner());
        map.relations.get(&oid).map(|(schema, _)| schema.clone())
    }
}

// --- The schema provider ----------------------------------------------------

type CrateProvider = PgCatalogSchemaProvider<ScratchCatalogInfo, EmptyContextProvider>;

/// Postgres's static catalog data, decoded once per process.
fn static_tables() -> Result<Arc<PgCatalogStaticTables>> {
    static TABLES: OnceLock<std::result::Result<Arc<PgCatalogStaticTables>, String>> =
        OnceLock::new();
    TABLES
        .get_or_init(|| {
            PgCatalogStaticTables::try_new()
                .map(Arc::new)
                .map_err(|e| e.to_string())
        })
        .clone()
        .map_err(DataFusionError::Internal)
}

/// The `pg_catalog` schema of one database (design D2).
#[derive(Debug)]
pub(crate) struct ScratchPgCatalog {
    /// The database catalog; weak because that catalog owns this schema.
    catalog: Weak<dyn CatalogProvider>,
    oids: Arc<Oids>,
    delegate: OnceLock<std::result::Result<Arc<CrateProvider>, String>>,
}

impl ScratchPgCatalog {
    pub(crate) fn new(catalog: Weak<dyn CatalogProvider>, oids: Arc<Oids>) -> Self {
        Self {
            catalog,
            oids,
            delegate: OnceLock::new(),
        }
    }

    fn delegate(&self) -> Result<Arc<CrateProvider>> {
        self.delegate
            .get_or_init(|| {
                let info = ScratchCatalogInfo {
                    catalog: self.catalog.clone(),
                };
                static_tables()
                    .and_then(|tables| {
                        PgCatalogSchemaProvider::try_new(info, tables, EmptyContextProvider)
                    })
                    .map(Arc::new)
                    .map_err(|e| e.to_string())
            })
            .clone()
            .map_err(DataFusionError::Internal)
    }

    fn catalog(&self) -> Result<Arc<dyn CatalogProvider>> {
        self.catalog
            .upgrade()
            .ok_or_else(|| DataFusionError::Internal("database catalog dropped".into()))
    }

    /// Relations of the user schemas, with OIDs and declared columns.
    async fn relations(&self) -> Result<Vec<Relation>> {
        let catalog = self.catalog()?;
        let mut out = Vec::new();
        for schema_name in user_schemas(catalog.as_ref()) {
            let Some(schema) = catalog.schema(&schema_name) else {
                continue;
            };
            let namespace = self.oids.namespace(&schema_name);
            let mut names = schema.table_names();
            names.sort();
            for name in names {
                let Some(provider) = schema.table(&name).await? else {
                    continue;
                };
                out.push(Relation {
                    oid: self.oids.relation(&schema_name, &name),
                    namespace,
                    kind: provider.table_type(),
                    columns: declared_schema(provider.as_ref()),
                    name,
                });
            }
        }
        Ok(out)
    }

    async fn build(&self, name: &str) -> Result<Option<RecordBatch>> {
        Ok(Some(match name {
            "pg_namespace" => self.pg_namespace()?,
            "pg_class" => pg_class(&self.relations().await?)?,
            "pg_attribute" => pg_attribute(&self.relations().await?)?,
            _ => return Ok(None),
        }))
    }

    fn pg_namespace(&self) -> Result<RecordBatch> {
        let catalog = self.catalog()?;
        let mut names = vec![PG_CATALOG.to_string(), INFORMATION_SCHEMA.to_string()];
        names.extend(user_schemas(catalog.as_ref()));
        let oids: Vec<i32> = names
            .iter()
            .map(|n| oid_i32(self.oids.namespace(n)))
            .collect();
        let n = names.len();
        let schema = Arc::new(Schema::new(vec![
            oid_field("oid", kind::OID, false),
            Field::new("nspname", DataType::Utf8, false),
            Field::new("nspowner", DataType::Int32, false),
            Field::new("nspacl", DataType::Utf8, true),
            Field::new("options", DataType::Utf8, true),
        ]));
        let columns: Vec<ArrayRef> = vec![
            Arc::new(Int32Array::from(oids)),
            Arc::new(StringArray::from(names)),
            Arc::new(Int32Array::from(vec![OWNER_OID; n])),
            Arc::new(StringArray::from(vec![None::<&str>; n])),
            Arc::new(StringArray::from(vec![None::<&str>; n])),
        ];
        Ok(RecordBatch::try_new(schema, columns)?)
    }
}

/// The database's schemas other than `pg_catalog`, sorted.
fn user_schemas(catalog: &dyn CatalogProvider) -> Vec<String> {
    let mut names: Vec<String> = catalog
        .schema_names()
        .into_iter()
        .filter(|n| n != PG_CATALOG)
        .collect();
    names.sort();
    names
}

fn oid_i32(oid: u32) -> i32 {
    // OIDs are handed out from 16384 upwards and stay far below i32::MAX.
    i32::try_from(oid).unwrap_or(i32::MAX)
}

#[async_trait]
impl SchemaProvider for ScratchPgCatalog {
    fn table_names(&self) -> Vec<String> {
        PG_CATALOG_TABLES.iter().map(ToString::to_string).collect()
    }

    async fn table(&self, name: &str) -> Result<Option<Arc<dyn TableProvider>>> {
        let name = name.to_ascii_lowercase();
        let inner: Arc<dyn TableProvider> = match self.build(&name).await? {
            Some(batch) => Arc::new(MemTable::try_new(batch.schema(), vec![vec![batch]])?),
            None => match self.delegate()?.table(&name).await? {
                Some(table) => table,
                None => return Ok(None),
            },
        };
        Ok(Some(Arc::new(ReadOnlyTable { inner })))
    }

    fn table_exist(&self, name: &str) -> bool {
        PG_CATALOG_TABLES.contains(&name.to_ascii_lowercase().as_str())
    }

    fn register_table(
        &self,
        _name: String,
        _table: Arc<dyn TableProvider>,
    ) -> Result<Option<Arc<dyn TableProvider>>> {
        Err(read_only())
    }

    fn deregister_table(&self, _name: &str) -> Result<Option<Arc<dyn TableProvider>>> {
        Err(read_only())
    }
}

/// A table of `pg_catalog`: readable, never writable.
#[derive(Debug)]
struct ReadOnlyTable {
    inner: Arc<dyn TableProvider>,
}

#[async_trait]
impl TableProvider for ReadOnlyTable {
    fn schema(&self) -> SchemaRef {
        self.inner.schema()
    }

    fn table_type(&self) -> TableType {
        self.inner.table_type()
    }

    async fn scan(
        &self,
        state: &dyn CatalogSession,
        projection: Option<&[usize]>,
        filters: &[Expr],
        limit: Option<usize>,
    ) -> Result<Arc<dyn ExecutionPlan>> {
        self.inner.scan(state, projection, filters, limit).await
    }

    fn supports_filters_pushdown(
        &self,
        filters: &[&Expr],
    ) -> Result<Vec<TableProviderFilterPushDown>> {
        self.inner.supports_filters_pushdown(filters)
    }

    async fn insert_into(
        &self,
        _state: &dyn CatalogSession,
        _input: Arc<dyn ExecutionPlan>,
        _insert_op: InsertOp,
    ) -> Result<Arc<dyn ExecutionPlan>> {
        Err(read_only())
    }
}

// --- pg_class and pg_attribute ----------------------------------------------

#[derive(Debug)]
struct Relation {
    oid: u32,
    namespace: u32,
    name: String,
    kind: TableType,
    columns: SchemaRef,
}

impl Relation {
    fn is_view(&self) -> bool {
        self.kind == TableType::View
    }
}

fn pg_class(relations: &[Relation]) -> Result<RecordBatch> {
    let n = relations.len();
    let oid = |f: fn(&Relation) -> u32| -> ArrayRef {
        Arc::new(Int32Array::from_iter_values(
            relations.iter().map(|r| oid_i32(f(r))),
        ))
    };
    let int = |v: i32| -> ArrayRef { Arc::new(Int32Array::from(vec![v; n])) };
    let flag = |v: bool| -> ArrayRef { Arc::new(BooleanArray::from(vec![v; n])) };
    let text = |v: &str| -> ArrayRef { Arc::new(StringArray::from(vec![v; n])) };
    let schema = Arc::new(Schema::new(vec![
        oid_field("oid", kind::OID, false),
        Field::new("relname", DataType::Utf8, false),
        oid_field("relnamespace", kind::REGNAMESPACE, false),
        oid_field("reltype", kind::REGTYPE, false),
        oid_field("reloftype", kind::REGTYPE, true),
        Field::new("relowner", DataType::Int32, false),
        Field::new("relam", DataType::Int32, false),
        Field::new("relfilenode", DataType::Int32, false),
        Field::new("reltablespace", DataType::Int32, false),
        Field::new("relpages", DataType::Int32, false),
        Field::new("reltuples", DataType::Float64, false),
        Field::new("relallvisible", DataType::Int32, false),
        oid_field("reltoastrelid", kind::REGCLASS, false),
        Field::new("relhasindex", DataType::Boolean, false),
        Field::new("relisshared", DataType::Boolean, false),
        Field::new("relpersistence", DataType::Utf8, false),
        Field::new("relkind", DataType::Utf8, false),
        Field::new("relnatts", DataType::Int16, false),
        Field::new("relchecks", DataType::Int16, false),
        Field::new("relhasrules", DataType::Boolean, false),
        Field::new("relhastriggers", DataType::Boolean, false),
        Field::new("relhassubclass", DataType::Boolean, false),
        Field::new("relrowsecurity", DataType::Boolean, false),
        Field::new("relforcerowsecurity", DataType::Boolean, false),
        Field::new("relispopulated", DataType::Boolean, false),
        Field::new("relreplident", DataType::Utf8, false),
        Field::new("relispartition", DataType::Boolean, false),
        oid_field("relrewrite", kind::REGCLASS, true),
        Field::new("relfrozenxid", DataType::Int32, false),
        Field::new("relminmxid", DataType::Int32, false),
        Field::new("relpartbound", DataType::Utf8, true),
    ]));
    let columns: Vec<ArrayRef> = vec![
        oid(|r| r.oid),
        Arc::new(StringArray::from_iter_values(
            relations.iter().map(|r| r.name.as_str()),
        )),
        oid(|r| r.namespace),
        int(0),
        Arc::new(Int32Array::from(vec![Some(0); n])),
        int(OWNER_OID),
        Arc::new(Int32Array::from_iter_values(
            relations
                .iter()
                .map(|r| if r.is_view() { 0 } else { HEAP_AM_OID }),
        )),
        Arc::new(Int32Array::from_iter_values(
            relations
                .iter()
                .map(|r| if r.is_view() { 0 } else { oid_i32(r.oid) }),
        )),
        int(0),
        int(0),
        Arc::new(Float64Array::from(vec![-1.0; n])),
        int(0),
        int(0),
        flag(false),
        flag(false),
        text("p"),
        Arc::new(StringArray::from_iter_values(
            relations
                .iter()
                .map(|r| if r.is_view() { "v" } else { "r" }),
        )),
        Arc::new(Int16Array::from_iter_values(relations.iter().map(|r| {
            i16::try_from(r.columns.fields().len()).unwrap_or(i16::MAX)
        }))),
        Arc::new(Int16Array::from(vec![0; n])),
        flag(false),
        flag(false),
        flag(false),
        flag(false),
        flag(false),
        flag(true),
        Arc::new(StringArray::from_iter_values(
            relations
                .iter()
                .map(|r| if r.is_view() { "n" } else { "d" }),
        )),
        flag(false),
        Arc::new(Int32Array::from(vec![None::<i32>; n])),
        int(0),
        int(0),
        Arc::new(StringArray::from(vec![None::<&str>; n])),
    ];
    Ok(RecordBatch::try_new(schema, columns)?)
}

/// Storage properties of a Postgres type: (attlen, attbyval, attalign,
/// attstorage), as in `pg_type`.
fn storage(ty: &PgType) -> (i16, bool, &'static str, &'static str) {
    match *ty {
        PgType::BOOL => (1, true, "c", "p"),
        PgType::INT2 => (2, true, "s", "p"),
        PgType::INT4 | PgType::FLOAT4 | PgType::DATE => (4, true, "i", "p"),
        PgType::INT8 | PgType::FLOAT8 | PgType::TIME | PgType::TIMESTAMP | PgType::TIMESTAMPTZ => {
            (8, true, "d", "p")
        }
        PgType::INTERVAL => (16, false, "d", "p"),
        PgType::NUMERIC => (-1, false, "i", "m"),
        _ => (-1, false, "i", "x"),
    }
}

fn pg_attribute(relations: &[Relation]) -> Result<RecordBatch> {
    let mut attrelid = Vec::new();
    let mut attname = Vec::new();
    let mut atttypid = Vec::new();
    let mut attlen = Vec::new();
    let mut attnum = Vec::new();
    let mut attndims = Vec::new();
    let mut atttypmod = Vec::new();
    let mut attbyval = Vec::new();
    let mut attalign = Vec::new();
    let mut attstorage = Vec::new();
    let mut attnotnull = Vec::new();
    for relation in relations {
        for (i, field) in relation.columns.fields().iter().enumerate() {
            let ty = pg_type(field.data_type());
            let (len, byval, align, store) = storage(&ty);
            attrelid.push(oid_i32(relation.oid));
            attname.push(field.name().clone());
            atttypid.push(oid_i32(ty.oid()));
            attlen.push(len);
            attnum.push(i16::try_from(i + 1).unwrap_or(i16::MAX));
            attndims.push(i32::from(matches!(
                ty.kind(),
                postgres_types::Kind::Array(_)
            )));
            atttypmod.push(pg_typmod(field.data_type()));
            attbyval.push(byval);
            attalign.push(align);
            attstorage.push(store);
            attnotnull.push(!field.is_nullable());
        }
    }
    let n = attrelid.len();
    let int = |v: i32| -> ArrayRef { Arc::new(Int32Array::from(vec![v; n])) };
    let flag = |v: bool| -> ArrayRef { Arc::new(BooleanArray::from(vec![v; n])) };
    let text = |v: &str| -> ArrayRef { Arc::new(StringArray::from(vec![v; n])) };
    let null_text = || -> ArrayRef { Arc::new(StringArray::from(vec![None::<&str>; n])) };
    let schema = Arc::new(Schema::new(vec![
        oid_field("attrelid", kind::REGCLASS, false),
        Field::new("attname", DataType::Utf8, false),
        oid_field("atttypid", kind::REGTYPE, false),
        Field::new("attstattarget", DataType::Int32, false),
        Field::new("attlen", DataType::Int16, false),
        Field::new("attnum", DataType::Int16, false),
        Field::new("attndims", DataType::Int32, false),
        Field::new("attcacheoff", DataType::Int32, false),
        Field::new("atttypmod", DataType::Int32, false),
        Field::new("attbyval", DataType::Boolean, false),
        Field::new("attalign", DataType::Utf8, false),
        Field::new("attstorage", DataType::Utf8, false),
        Field::new("attcompression", DataType::Utf8, true),
        Field::new("attnotnull", DataType::Boolean, false),
        Field::new("atthasdef", DataType::Boolean, false),
        Field::new("atthasmissing", DataType::Boolean, false),
        Field::new("attidentity", DataType::Utf8, false),
        Field::new("attgenerated", DataType::Utf8, false),
        Field::new("attisdropped", DataType::Boolean, false),
        Field::new("attislocal", DataType::Boolean, false),
        Field::new("attinhcount", DataType::Int32, false),
        Field::new("attcollation", DataType::Int32, false),
        Field::new("attacl", DataType::Utf8, true),
        Field::new("attoptions", DataType::Utf8, true),
        Field::new("attfdwoptions", DataType::Utf8, true),
        Field::new("attmissingval", DataType::Utf8, true),
    ]));
    let columns: Vec<ArrayRef> = vec![
        Arc::new(Int32Array::from(attrelid)),
        Arc::new(StringArray::from(attname)),
        Arc::new(Int32Array::from(atttypid)),
        int(-1),
        Arc::new(Int16Array::from(attlen)),
        Arc::new(Int16Array::from(attnum)),
        Arc::new(Int32Array::from(attndims)),
        int(-1),
        Arc::new(Int32Array::from(atttypmod)),
        Arc::new(BooleanArray::from(attbyval)),
        Arc::new(StringArray::from(attalign)),
        Arc::new(StringArray::from(attstorage)),
        null_text(),
        Arc::new(BooleanArray::from(attnotnull)),
        flag(false),
        flag(false),
        text(""),
        text(""),
        flag(false),
        flag(true),
        int(0),
        int(0),
        null_text(),
        null_text(),
        null_text(),
        null_text(),
    ];
    Ok(RecordBatch::try_new(schema, columns)?)
}

// --- CatalogInfo for the crate's other dynamic tables -------------------------

/// The database catalog as the crate sees it, for `pg_tables`, `pg_views` and
/// `pg_database`: one catalog, user schemas only, declared column types.
#[derive(Debug, Clone)]
pub(crate) struct ScratchCatalogInfo {
    catalog: Weak<dyn CatalogProvider>,
}

impl ScratchCatalogInfo {
    fn schema(&self, catalog: &str, schema: &str) -> Option<Arc<dyn SchemaProvider>> {
        if catalog != CATALOG || schema == PG_CATALOG {
            return None;
        }
        self.catalog.upgrade()?.schema(schema)
    }
}

#[async_trait]
impl CatalogInfo for ScratchCatalogInfo {
    async fn catalog_names(&self) -> Result<Vec<String>> {
        Ok(vec![CATALOG.to_string()])
    }

    async fn schema_names(&self, catalog_name: &str) -> Result<Option<Vec<String>>> {
        if catalog_name != CATALOG {
            return Ok(None);
        }
        Ok(self.catalog.upgrade().map(|c| user_schemas(c.as_ref())))
    }

    async fn table_names(
        &self,
        catalog_name: &str,
        schema_name: &str,
    ) -> Result<Option<Vec<String>>> {
        Ok(self
            .schema(catalog_name, schema_name)
            .map(|s| s.table_names()))
    }

    async fn table_schema(
        &self,
        catalog_name: &str,
        schema_name: &str,
        table_name: &str,
    ) -> Result<Option<SchemaRef>> {
        let Some(schema) = self.schema(catalog_name, schema_name) else {
            return Ok(None);
        };
        Ok(schema
            .table(table_name)
            .await?
            .map(|t| declared_schema(t.as_ref())))
    }

    async fn table_type(
        &self,
        catalog_name: &str,
        schema_name: &str,
        table_name: &str,
    ) -> Result<Option<TableType>> {
        let Some(schema) = self.schema(catalog_name, schema_name) else {
            return Ok(None);
        };
        schema.table_type(table_name).await
    }
}

// --- Functions ----------------------------------------------------------------

/// Register the Postgres functions and planner extensions (design D5).
pub(crate) fn register(ctx: &SessionContext, oids: &Arc<Oids>) {
    ctx.register_udf(create_current_database_udf(CATALOG));
    ctx.register_udf(create_current_schema_udf());
    ctx.register_udf(ScalarUDF::from(CurrentSchemas::new()));
    for name in [
        "has_table_privilege",
        "has_schema_privilege",
        "has_database_privilege",
        "has_any_column_privilege",
    ] {
        ctx.register_udf(has_privilege_udf::create_has_privilege_udf(name));
    }
    ctx.register_udf(format_type::create_format_type_udf());
    ctx.register_udf(pg_get_expr_udf::create_pg_get_expr_udf());
    ctx.register_udf(create_pg_get_partkeydef_udf());
    ctx.register_udf(create_pg_relation_is_publishable_udf());
    ctx.register_udf(create_pg_get_statisticsobjdef_columns_udf());
    ctx.register_udf(create_pg_encoding_to_char_udf());
    ctx.register_udf(create_pg_backend_pid_udf());
    ctx.register_udf(create_pg_get_constraintdef());
    ctx.register_udf(create_pg_get_partition_ancestors_udf());
    ctx.register_udf(create_pg_relation_size_udf());
    ctx.register_udf(create_pg_total_relation_size_udf());
    ctx.register_udf(create_pg_stat_get_numscans());
    ctx.register_udf(quote_ident_udf::create_quote_ident_udf());
    ctx.register_udf(quote_ident_udf::create_parse_ident_udf());
    ctx.register_udf(array_bounds_udf::create_array_upper_udf());
    ctx.register_udf(array_bounds_udf::create_array_lower_udf());
    // The static data is compiled in; if it cannot be decoded, the catalog
    // tables report the error when queried.
    if let Ok(tables) = static_tables() {
        ctx.register_udtf("pg_get_keywords", tables.pg_get_keywords.clone());
    }
    ctx.register_udf(ScalarUDF::from(UserName::new("session_user")));
    ctx.register_udf(ScalarUDF::from(UserName::new("current_user")));
    ctx.register_udf(ScalarUDF::from(GetUserById::new()));
    ctx.register_udf(ScalarUDF::from(TableIsVisible::new(Arc::clone(oids))));

    let state = ctx.state_ref();
    let existing = state.read().clone();
    let with_planner = SessionStateBuilder::new_from_existing(existing)
        .with_type_planner(Arc::new(oid_type_planner::PgOidTypePlanner))
        .build();
    *state.write() = with_planner;
    generate_series_arg_coercion::CoerceIntArgsToBigInt::widen(ctx);
}

/// `session_user()` / `current_user()`: the one user.
#[derive(Debug, PartialEq, Eq, Hash)]
struct UserName {
    name: &'static str,
    signature: Signature,
}

impl UserName {
    fn new(name: &'static str) -> Self {
        Self {
            name,
            signature: Signature::nullary(Volatility::Stable),
        }
    }
}

impl ScalarUDFImpl for UserName {
    fn name(&self) -> &str {
        self.name
    }
    fn signature(&self) -> &Signature {
        &self.signature
    }
    fn return_type(&self, _: &[DataType]) -> Result<DataType> {
        Ok(DataType::Utf8)
    }
    fn invoke_with_args(&self, _args: ScalarFunctionArgs) -> Result<ColumnarValue> {
        Ok(ColumnarValue::Scalar(ScalarValue::Utf8(Some(USER.into()))))
    }
}

/// `current_schemas(include_implicit)`: the search path, `public` only, with
/// the implicitly searched `pg_catalog` first when the argument is true.
#[derive(Debug, PartialEq, Eq, Hash)]
struct CurrentSchemas {
    signature: Signature,
}

impl CurrentSchemas {
    fn new() -> Self {
        Self {
            signature: Signature::exact(vec![DataType::Boolean], Volatility::Stable),
        }
    }
}

impl ScalarUDFImpl for CurrentSchemas {
    fn name(&self) -> &str {
        "current_schemas"
    }
    fn signature(&self) -> &Signature {
        &self.signature
    }
    fn return_type(&self, _: &[DataType]) -> Result<DataType> {
        Ok(DataType::List(Arc::new(Field::new_list_field(
            DataType::Utf8,
            true,
        ))))
    }
    fn invoke_with_args(&self, args: ScalarFunctionArgs) -> Result<ColumnarValue> {
        let [arg] = args.args.as_slice() else {
            return plan_err!("current_schemas expects one argument");
        };
        let is_scalar = matches!(arg, ColumnarValue::Scalar(_));
        let array = arg.to_array(args.number_rows)?;
        let flags = array
            .as_any()
            .downcast_ref::<BooleanArray>()
            .ok_or_else(|| DataFusionError::Internal("current_schemas: not a boolean".into()))?;
        let mut builder = ListBuilder::new(StringBuilder::new());
        for flag in flags {
            match flag {
                None => builder.append_null(),
                Some(implicit) => {
                    if implicit {
                        builder.values().append_value(PG_CATALOG);
                    }
                    builder.values().append_value(DEFAULT_SCHEMA);
                    builder.append(true);
                }
            }
        }
        let out: ArrayRef = Arc::new(builder.finish());
        if is_scalar {
            Ok(ColumnarValue::Scalar(ScalarValue::try_from_array(&out, 0)?))
        } else {
            Ok(ColumnarValue::Array(out))
        }
    }
}

/// Apply `f` to an OID argument (any integer type, or NULL), row by row.
fn map_oid<T>(
    args: ScalarFunctionArgs,
    f: impl Fn(i64) -> Option<T>,
    build: impl FnOnce(Vec<Option<T>>) -> ArrayRef,
) -> Result<ColumnarValue> {
    let [arg] = args.args.as_slice() else {
        return plan_err!("expected one argument");
    };
    let is_scalar = matches!(arg, ColumnarValue::Scalar(_));
    let array = arg.to_array(args.number_rows)?;
    let array = datafusion::arrow::compute::cast(&array, &DataType::Int64)?;
    let values = array
        .as_any()
        .downcast_ref::<datafusion::arrow::array::Int64Array>()
        .ok_or_else(|| DataFusionError::Internal("OID argument is not Int64".into()))?;
    let out = build(values.iter().map(|v| v.and_then(&f)).collect());
    if is_scalar {
        Ok(ColumnarValue::Scalar(ScalarValue::try_from_array(&out, 0)?))
    } else {
        Ok(ColumnarValue::Array(out))
    }
}

fn oid_signature() -> Signature {
    Signature::uniform(
        1,
        vec![
            DataType::Int64,
            DataType::Int32,
            DataType::UInt32,
            DataType::Int16,
            DataType::Null,
        ],
        Volatility::Stable,
    )
}

/// `pg_get_userbyid(oid)`: the user's name, as Postgres formats unknown OIDs.
#[derive(Debug, PartialEq, Eq, Hash)]
struct GetUserById {
    signature: Signature,
}

impl GetUserById {
    fn new() -> Self {
        Self {
            signature: oid_signature(),
        }
    }
}

impl ScalarUDFImpl for GetUserById {
    fn name(&self) -> &str {
        "pg_get_userbyid"
    }
    fn signature(&self) -> &Signature {
        &self.signature
    }
    fn return_type(&self, _: &[DataType]) -> Result<DataType> {
        Ok(DataType::Utf8)
    }
    fn invoke_with_args(&self, args: ScalarFunctionArgs) -> Result<ColumnarValue> {
        map_oid(
            args,
            |oid| {
                Some(if oid == i64::from(OWNER_OID) {
                    USER.to_string()
                } else {
                    format!("unknown (OID={oid})")
                })
            },
            |v| Arc::new(StringArray::from(v)),
        )
    }
}

/// `pg_table_is_visible(oid)`: whether the relation resolves unqualified,
/// i.e. lives in `public` (spec "Session and catalog functions").
#[derive(Debug)]
struct TableIsVisible {
    oids: Arc<Oids>,
    signature: Signature,
}

impl TableIsVisible {
    fn new(oids: Arc<Oids>) -> Self {
        Self {
            oids,
            signature: oid_signature(),
        }
    }
}

impl PartialEq for TableIsVisible {
    fn eq(&self, other: &Self) -> bool {
        Arc::ptr_eq(&self.oids, &other.oids)
    }
}

impl Eq for TableIsVisible {}

impl std::hash::Hash for TableIsVisible {
    fn hash<H: std::hash::Hasher>(&self, state: &mut H) {
        Arc::as_ptr(&self.oids).hash(state);
    }
}

impl ScalarUDFImpl for TableIsVisible {
    fn name(&self) -> &str {
        "pg_table_is_visible"
    }
    fn signature(&self) -> &Signature {
        &self.signature
    }
    fn return_type(&self, _: &[DataType]) -> Result<DataType> {
        Ok(DataType::Boolean)
    }
    fn invoke_with_args(&self, args: ScalarFunctionArgs) -> Result<ColumnarValue> {
        map_oid(
            args,
            |oid| self.oids.relation_schema(oid).map(|s| s == DEFAULT_SCHEMA),
            |v| Arc::new(BooleanArray::from(v)),
        )
    }
}

// --- Catalog statements -------------------------------------------------------

/// Words that mark a statement as a Postgres catalog statement (design D4).
const MARKERS: &[&str] = &[
    PG_CATALOG,
    "current_user",
    "session_user",
    "regclass",
    "regtype",
    "regnamespace",
    "regproc",
];

/// Whether `tokens` (significant tokens of one statement) mention the
/// Postgres catalog, so the statement is parsed as Postgres SQL.
pub(crate) fn is_catalog_statement(tokens: &[Token]) -> bool {
    tokens.iter().any(|t| match t {
        Token::Word(w) if w.quote_style.is_none() => {
            let word = w.value.to_ascii_lowercase();
            MARKERS.contains(&word.as_str()) || PG_CATALOG_TABLES.contains(&word.as_str())
        }
        _ => false,
    })
}

/// Parse one catalog statement as Postgres SQL with the crate's rewrites.
pub(crate) fn parse(sql: &str) -> std::result::Result<Vec<Statement>, String> {
    static PARSER: OnceLock<PostgresCompatibilityParser> = OnceLock::new();
    let sql = name_user_keywords(sql).unwrap_or_else(|| sql.to_string());
    PARSER
        .get_or_init(PostgresCompatibilityParser::new)
        .parse(&sql)
        .map_err(|e| e.to_string())
}

/// SQL functions written without parentheses, which Postgres names after
/// themselves in a result. The crate rewrites `current_user` to
/// `session_user()`, so without an alias both would be named alike.
const USER_KEYWORDS: &[&str] = &["current_user", "session_user", "current_catalog", "user"];

/// `sql` with unaliased `current_user` & co. in select lists aliased to their
/// own name, as Postgres names them; `None` if nothing changed or `sql` does
/// not parse as Postgres SQL (the crate's parser then reports it).
fn name_user_keywords(sql: &str) -> Option<String> {
    let mut statements = Parser::parse_sql(&PostgreSqlDialect {}, sql).ok()?;
    let mut namer = UserKeywordNamer { changed: false };
    for statement in &mut statements {
        let _ = statement.visit(&mut namer);
    }
    namer.changed.then(|| {
        statements
            .iter()
            .map(ToString::to_string)
            .collect::<Vec<_>>()
            .join("; ")
    })
}

struct UserKeywordNamer {
    changed: bool,
}

impl VisitorMut for UserKeywordNamer {
    type Break = ();

    fn pre_visit_query(&mut self, query: &mut Query) -> ControlFlow<()> {
        if let SetExpr::Select(select) = query.body.as_mut() {
            for item in &mut select.projection {
                let SelectItem::UnnamedExpr(SqlExpr::Function(function)) = item else {
                    continue;
                };
                let name = function.name.to_string().to_ascii_lowercase();
                if matches!(function.args, FunctionArguments::None)
                    && USER_KEYWORDS.contains(&name.as_str())
                {
                    let expr = SqlExpr::Function(function.clone());
                    *item = SelectItem::ExprWithAlias {
                        expr,
                        alias: Ident::new(name),
                    };
                    self.changed = true;
                }
            }
        }
        ControlFlow::Continue(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::sql::significant_tokens;

    fn catalog(sql: &str) -> bool {
        is_catalog_statement(&significant_tokens(sql).unwrap_or_default())
    }

    #[test]
    fn detects_catalog_statements() {
        assert!(catalog("SELECT * FROM pg_catalog.pg_class"));
        assert!(catalog("SELECT relname FROM pg_class"));
        assert!(catalog("SELECT relname FROM PG_CLASS"));
        assert!(catalog("SELECT current_user"));
        assert!(catalog("SELECT 't'::regclass"));
        assert!(catalog(
            "SELECT 1 FROM t WHERE x OPERATOR(pg_catalog.~) 'a'"
        ));
    }

    #[test]
    fn leaves_other_statements_alone() {
        assert!(!catalog("SELECT a + 1 FROM pg_stats_daily"));
        assert!(!catalog("SELECT 1 AS \"pg_class\""));
        assert!(!catalog("SELECT 'pg_catalog'"));
        assert!(!catalog("SELECT upper('a'), count(*) FROM t"));
        assert!(!catalog("CREATE TABLE t (a INTEGER)"));
    }

    #[test]
    fn oids_are_stable_and_distinct() {
        let oids = Oids::default();
        assert_eq!(oids.namespace(PG_CATALOG), 11);
        assert_eq!(oids.namespace("public"), 2200);
        let t = oids.relation("public", "t");
        let s = oids.namespace("s");
        assert!(t >= FIRST_USER_OID);
        assert_ne!(t, s);
        assert_eq!(oids.relation("public", "t"), t);
        assert_eq!(oids.relation_schema(i64::from(t)), Some("public".into()));
        assert_eq!(oids.relation_schema(1), None);
        assert_eq!(oids.relation_schema(-1), None);
    }
}
