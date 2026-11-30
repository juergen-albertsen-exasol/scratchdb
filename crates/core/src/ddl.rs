//! DDL that scratchdb executes itself instead of DataFusion (in-memory-tables
//! design D3): `CREATE TABLE` and `CREATE TABLE ... AS` create a
//! [`ScratchTable`].

use std::sync::Arc;

use datafusion::arrow::array::UInt64Array;
use datafusion::arrow::datatypes::{DataType, Field, Schema};
use datafusion::arrow::record_batch::RecordBatch;
use datafusion::dataframe::DataFrame;
use datafusion::logical_expr::{CreateMemoryTable, LogicalPlan};
use datafusion::prelude::SessionContext;

use crate::error::{Error, ErrorCategory, Result};
use crate::session::QueryResult;
use crate::table::ScratchTable;

fn binding(message: String) -> Error {
    Error::new(ErrorCategory::Binding, message)
}

fn empty_result() -> QueryResult {
    QueryResult {
        schema: Arc::new(Schema::empty()),
        batches: vec![],
    }
}

/// A one-row `count` result, as DataFusion returns for `INSERT`.
pub(crate) fn count_result(count: u64) -> Result<QueryResult> {
    let schema = Arc::new(Schema::new(vec![Field::new(
        "count",
        DataType::UInt64,
        false,
    )]));
    let batch = RecordBatch::try_new(
        Arc::clone(&schema),
        vec![Arc::new(UInt64Array::from(vec![count]))],
    )?;
    Ok(QueryResult {
        schema,
        batches: vec![batch],
    })
}

/// Execute `CREATE [OR REPLACE] TABLE [IF NOT EXISTS] ... [AS query]`.
pub(crate) async fn create_table(
    ctx: &SessionContext,
    cmd: CreateMemoryTable,
) -> Result<QueryResult> {
    let CreateMemoryTable {
        name,
        input,
        if_not_exists,
        or_replace,
        constraints,
        column_defaults,
        temporary,
    } = cmd;
    if temporary {
        return Err(binding("temporary tables are not supported".into()));
    }
    if if_not_exists && or_replace {
        return Err(binding(
            "IF NOT EXISTS and OR REPLACE cannot be combined".into(),
        ));
    }

    let schema_provider = ctx.state().schema_for_ref(name.clone())?;
    let table_name = name.table().to_string();
    let exists = schema_provider.table_exist(&table_name);
    if exists && if_not_exists {
        return Ok(empty_result());
    }
    if exists && !or_replace {
        return Err(binding(format!("table '{name}' already exists")));
    }

    let is_query = !matches!(input.as_ref(), LogicalPlan::EmptyRelation(_));
    let mut schema = input.schema().as_arrow().clone();
    if is_query {
        // Like PostgreSQL, CREATE TABLE AS does not copy NOT NULL constraints.
        schema = Schema::new_with_metadata(
            schema
                .fields()
                .iter()
                .map(|f| f.as_ref().clone().with_nullable(true))
                .collect::<Vec<_>>(),
            schema.metadata().clone(),
        );
    }
    let schema = Arc::new(schema);
    let pool = Arc::clone(&ctx.runtime_env().memory_pool);
    let table = ScratchTable::try_new(
        table_name.clone(),
        schema,
        constraints,
        column_defaults,
        &pool,
    )?;
    let rows = if is_query {
        let stream = DataFrame::new(ctx.state(), Arc::unwrap_or_clone(input))
            .execute_stream()
            .await?;
        table.insert_stream(stream, false).await?
    } else {
        0
    };

    if exists {
        schema_provider.deregister_table(&table_name)?;
    }
    schema_provider.register_table(table_name, Arc::new(table))?;
    if is_query {
        count_result(rows)
    } else {
        Ok(empty_result())
    }
}
