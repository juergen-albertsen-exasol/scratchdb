//! `information_schema.columns` with SQL type names (catalog spec, "Column
//! metadata with SQL type names"; in-memory-tables design D5).
//!
//! DataFusion's `information_schema` is built into name resolution and also
//! serves `SHOW`, so it stays. References to its `columns` view are rewritten
//! to a scratchdb table function that reads the shared catalog.

use std::future::Future;
use std::ops::ControlFlow;
use std::pin::pin;
use std::sync::Arc;
use std::task::{Context, Poll, Waker};

use datafusion::arrow::array::{ArrayRef, StringBuilder, UInt64Builder};
use datafusion::arrow::datatypes::{DataType, Field, Schema};
use datafusion::arrow::record_batch::RecordBatch;
use datafusion::catalog::{CatalogProvider, TableFunctionArgs, TableFunctionImpl, TableProvider};
use datafusion::datasource::MemTable;
use datafusion::error::{DataFusionError, Result};
use datafusion::sql::parser::Statement as DFStatement;
use datafusion::sql::sqlparser::ast::{
    Ident, ObjectName, TableAlias, TableFactor, TableFunctionArgs as SqlFunctionArgs, VisitMut,
    VisitorMut,
};

use crate::database::CATALOG;
use crate::table::declared_schema;
use crate::types::sql_type_name;

/// Name of the table function that implements `information_schema.columns`.
pub(crate) const COLUMNS_FUNCTION: &str = "scratchdb_information_schema_columns";

/// Rewrite `[scratchdb.]information_schema.columns` to the table function.
pub(crate) fn rewrite_columns_view(statement: &mut DFStatement) {
    if let DFStatement::Statement(inner) = statement {
        let _ = inner.visit(&mut ColumnsRewriter);
    }
}

struct ColumnsRewriter;

impl VisitorMut for ColumnsRewriter {
    type Break = ();

    fn pre_visit_table_factor(&mut self, factor: &mut TableFactor) -> ControlFlow<()> {
        if let TableFactor::Table {
            name, alias, args, ..
        } = factor
            && args.is_none()
            && is_columns_view(name)
        {
            *name = ObjectName::from(vec![Ident::new(COLUMNS_FUNCTION)]);
            *args = Some(SqlFunctionArgs {
                args: vec![],
                settings: None,
            });
            if alias.is_none() {
                *alias = Some(TableAlias {
                    explicit: true,
                    name: Ident::new("columns"),
                    columns: vec![],
                    at: None,
                });
            }
        }
        ControlFlow::Continue(())
    }
}

fn is_columns_view(name: &ObjectName) -> bool {
    let parts: Option<Vec<String>> = name
        .0
        .iter()
        .map(|p| {
            p.as_ident().map(|i| {
                if i.quote_style.is_some() {
                    i.value.clone()
                } else {
                    i.value.to_lowercase()
                }
            })
        })
        .collect();
    match parts.as_deref() {
        Some([schema, table]) => schema == "information_schema" && table == "columns",
        Some([catalog, schema, table]) => {
            catalog == CATALOG && schema == "information_schema" && table == "columns"
        }
        _ => false,
    }
}

/// The table function behind `information_schema.columns`.
#[derive(Debug)]
pub(crate) struct ColumnsFunction {
    pub(crate) catalog: Arc<dyn CatalogProvider>,
}

impl TableFunctionImpl for ColumnsFunction {
    fn call_with_args(&self, _args: TableFunctionArgs) -> Result<Arc<dyn TableProvider>> {
        let schema = Arc::new(Schema::new(vec![
            Field::new("table_catalog", DataType::Utf8, false),
            Field::new("table_schema", DataType::Utf8, false),
            Field::new("table_name", DataType::Utf8, false),
            Field::new("column_name", DataType::Utf8, false),
            Field::new("ordinal_position", DataType::UInt64, false),
            Field::new("column_default", DataType::Utf8, true),
            Field::new("is_nullable", DataType::Utf8, false),
            Field::new("data_type", DataType::Utf8, false),
        ]));
        let mut catalogs = StringBuilder::new();
        let mut schemas = StringBuilder::new();
        let mut tables = StringBuilder::new();
        let mut columns = StringBuilder::new();
        let mut positions = UInt64Builder::new();
        let mut defaults = StringBuilder::new();
        let mut nullables = StringBuilder::new();
        let mut types = StringBuilder::new();

        // `pg_catalog` is left out: its tables are built asynchronously, and
        // Postgres clients read its columns from `pg_attribute` (pg-catalog
        // spec "The pg_catalog schema", design D2).
        let mut schema_names: Vec<String> = self
            .catalog
            .schema_names()
            .into_iter()
            .filter(|name| name != crate::pg_catalog::PG_CATALOG)
            .collect();
        schema_names.sort();
        for schema_name in schema_names {
            let Some(schema_provider) = self.catalog.schema(&schema_name) else {
                continue;
            };
            let mut table_names = schema_provider.table_names();
            table_names.sort();
            for table_name in table_names {
                let Some(table) = now(schema_provider.table(&table_name))? else {
                    continue;
                };
                let declared = declared_schema(table.as_ref());
                for (i, field) in declared.fields().iter().enumerate() {
                    catalogs.append_value(CATALOG);
                    schemas.append_value(&schema_name);
                    tables.append_value(&table_name);
                    columns.append_value(field.name());
                    positions.append_value(i as u64 + 1);
                    defaults.append_option(
                        table
                            .get_column_default(field.name())
                            .map(ToString::to_string),
                    );
                    nullables.append_value(if field.is_nullable() { "YES" } else { "NO" });
                    types.append_value(sql_type_name(field.data_type()));
                }
            }
        }
        let arrays: Vec<ArrayRef> = vec![
            Arc::new(catalogs.finish()),
            Arc::new(schemas.finish()),
            Arc::new(tables.finish()),
            Arc::new(columns.finish()),
            Arc::new(positions.finish()),
            Arc::new(defaults.finish()),
            Arc::new(nullables.finish()),
            Arc::new(types.finish()),
        ];
        let batch = RecordBatch::try_new(Arc::clone(&schema), arrays)?;
        Ok(Arc::new(MemTable::try_new(schema, vec![vec![batch]])?))
    }
}

/// Resolve a future that completes without waiting, as catalog lookups on
/// in-memory schemas do. Table functions are synchronous, so they cannot await.
fn now<T>(future: impl Future<Output = Result<T>>) -> Result<T> {
    let mut future = pin!(future);
    match future
        .as_mut()
        .poll(&mut Context::from_waker(Waker::noop()))
    {
        Poll::Ready(result) => result,
        Poll::Pending => Err(DataFusionError::Internal(
            "catalog lookup did not complete immediately".into(),
        )),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use datafusion::sql::parser::DFParser;

    fn rewritten(sql: &str) -> String {
        let mut statements = DFParser::parse_sql(sql).unwrap_or_else(|e| panic!("{e}"));
        let mut statement = statements.pop_front().unwrap_or_else(|| panic!("empty"));
        rewrite_columns_view(&mut statement);
        statement.to_string()
    }

    #[test]
    fn rewrites_qualified_references() {
        for sql in [
            "SELECT * FROM information_schema.columns",
            "SELECT * FROM INFORMATION_SCHEMA.COLUMNS",
            "SELECT * FROM scratchdb.information_schema.columns",
        ] {
            assert!(
                rewritten(sql).contains("scratchdb_information_schema_columns() AS columns"),
                "{sql} -> {}",
                rewritten(sql)
            );
        }
    }

    #[test]
    fn keeps_explicit_alias_and_other_tables() {
        assert!(
            rewritten("SELECT c.column_name FROM information_schema.columns c").contains("() c")
        );
        assert_eq!(
            rewritten("SELECT * FROM information_schema.tables"),
            "SELECT * FROM information_schema.tables"
        );
        assert_eq!(rewritten("SELECT * FROM columns"), "SELECT * FROM columns");
    }
}
