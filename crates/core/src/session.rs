//! The session layer: one `Session` per client connection.

use std::sync::Arc;

use datafusion::arrow::array::{ArrayRef, StringArray};
use datafusion::arrow::datatypes::{DataType, Field, Schema, SchemaRef};
use datafusion::arrow::record_batch::RecordBatch;
use datafusion::catalog::{DynamicFileCatalog, UrlTableFactory};
use datafusion::common::ScalarValue;
use datafusion::execution::SessionStateBuilder;
use datafusion::logical_expr::{ColumnarValue, ScalarUDF, Volatility, create_udf};
use datafusion::prelude::{SessionConfig, SessionContext};
use datafusion::sql::sqlparser::tokenizer::Token;

use crate::error::{Error, ErrorCategory, Result};
use crate::parquet::{ParquetUrlTableFactory, READ_PARQUET, ReadParquet};
use crate::sql::{significant_tokens, split_statements};
use crate::types::{TypeOf, sql_type_name};

/// The result of one statement: a schema and zero or more batches.
/// Statements without output (e.g. `SET`) have a schema with no fields.
#[derive(Debug, Clone)]
pub struct QueryResult {
    /// Column names and types.
    pub schema: SchemaRef,
    /// Result rows, in order.
    pub batches: Vec<RecordBatch>,
}

impl QueryResult {
    /// Total number of rows.
    pub fn num_rows(&self) -> usize {
        self.batches.iter().map(RecordBatch::num_rows).sum()
    }

    /// Whether the statement produced a result set (has at least one column).
    pub fn has_columns(&self) -> bool {
        !self.schema.fields().is_empty()
    }
}

/// A scratchdb session. Settings changed with `SET` apply to this session only.
pub struct Session {
    ctx: SessionContext,
}

impl std::fmt::Debug for Session {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("Session")
            .field("session_id", &self.ctx.session_id())
            .finish()
    }
}

impl Default for Session {
    fn default() -> Self {
        Self::new()
    }
}

impl Session {
    /// Create a session with default settings.
    pub fn new() -> Self {
        let config = SessionConfig::new().with_information_schema(true);
        let base = SessionContext::new_with_config(config);
        let catalog_list = Arc::new(DynamicFileCatalog::new(
            Arc::clone(base.state().catalog_list()),
            Arc::new(ParquetUrlTableFactory) as Arc<dyn UrlTableFactory>,
        ));
        let ctx: SessionContext = SessionStateBuilder::new_from_existing(base.state())
            .with_catalog_list(catalog_list)
            .build()
            .into();
        ctx.register_udtf(READ_PARQUET, Arc::new(ReadParquet));
        ctx.register_udf(version_udf());
        ctx.register_udf(ScalarUDF::from(TypeOf::new()));
        Self { ctx }
    }

    /// Execute all statements in `sql` in order. Stops at the first error.
    pub async fn execute(&self, sql: &str) -> Result<Vec<QueryResult>> {
        let mut results = Vec::new();
        for statement in split_statements(sql)? {
            results.push(self.execute_statement(&statement).await?);
        }
        Ok(results)
    }

    /// Execute a single statement (no `;` splitting).
    pub async fn execute_statement(&self, statement: &str) -> Result<QueryResult> {
        let tokens = significant_tokens(statement)?;
        if let Some(source) = describe_source(&tokens) {
            return self.describe(&source).await;
        }
        let result = self.run_sql(statement).await;
        match (result, set_variable_name(&tokens)) {
            (Err(err), Some(name)) if err.category == ErrorCategory::Binding => Err(Error::new(
                ErrorCategory::Binding,
                format!("unknown setting '{name}': {}", err.message),
            )),
            (result, _) => result,
        }
    }

    async fn run_sql(&self, sql: &str) -> Result<QueryResult> {
        let state = self.ctx.state();
        let dialect = state.config().options().sql_parser.dialect;
        let mut statement = state.sql_to_statement(sql, &dialect)?;
        crate::naming::name_columns(&mut statement, sql);
        let plan = state.statement_to_plan(statement).await?;
        let df = self.ctx.execute_logical_plan(plan).await?;
        let schema = Arc::clone(df.schema().inner());
        let batches = df.collect().await?;
        Ok(QueryResult { schema, batches })
    }

    /// `DESCRIBE <source>`: one row per column of `SELECT * FROM <source>`.
    async fn describe(&self, source: &str) -> Result<QueryResult> {
        let df = self.ctx.sql(&format!("SELECT * FROM {source}")).await?;
        let fields = df.schema().fields();
        let names: StringArray = fields.iter().map(|f| Some(f.name().clone())).collect();
        let types: StringArray = fields
            .iter()
            .map(|f| Some(sql_type_name(f.data_type())))
            .collect();
        let nullable: StringArray = fields
            .iter()
            .map(|f| Some(if f.is_nullable() { "YES" } else { "NO" }))
            .collect();
        let schema = Arc::new(Schema::new(vec![
            Field::new("column_name", DataType::Utf8, false),
            Field::new("data_type", DataType::Utf8, false),
            Field::new("is_nullable", DataType::Utf8, false),
        ]));
        let columns: Vec<ArrayRef> = vec![Arc::new(names), Arc::new(types), Arc::new(nullable)];
        let batch = RecordBatch::try_new(Arc::clone(&schema), columns)?;
        Ok(QueryResult {
            schema,
            batches: vec![batch],
        })
    }
}

fn is_word(token: &Token, word: &str) -> bool {
    matches!(token, Token::Word(w) if w.quote_style.is_none() && w.value.eq_ignore_ascii_case(word))
}

/// Recognize `DESCRIBE '<path>'`, `DESCRIBE read_parquet(...)` and
/// `DESCRIBE [schema.]name`, and return the `FROM` source to describe.
/// scratchdb handles these itself so `data_type` uses SQL type names.
fn describe_source(tokens: &[Token]) -> Option<String> {
    let (first, rest) = tokens.split_first()?;
    if !(is_word(first, "DESCRIBE") || is_word(first, "DESC")) {
        return None;
    }
    match rest {
        [Token::SingleQuotedString(path)] => Some(format!("'{}'", path.replace('\'', "''"))),
        [name, Token::LParen, ..] if is_word(name, READ_PARQUET) => Some(
            rest.iter()
                .map(ToString::to_string)
                .collect::<Vec<_>>()
                .join(" "),
        ),
        names if is_qualified_name(names) => Some(
            names
                .iter()
                .map(ToString::to_string)
                .collect::<Vec<_>>()
                .concat(),
        ),
        _ => None,
    }
}

/// `a`, `a.b` or `a.b.c`, where each part is an identifier (quoted or not).
fn is_qualified_name(tokens: &[Token]) -> bool {
    !tokens.is_empty()
        && tokens.len() % 2 == 1
        && tokens.iter().enumerate().all(|(i, t)| {
            if i % 2 == 0 {
                matches!(t, Token::Word(_))
            } else {
                *t == Token::Period
            }
        })
}

/// For `SET <name> = <value>` / `SET <name> TO <value>`, the setting name.
fn set_variable_name(tokens: &[Token]) -> Option<String> {
    let (first, rest) = tokens.split_first()?;
    if !is_word(first, "SET") {
        return None;
    }
    let name: String = rest
        .iter()
        .take_while(|t| **t != Token::Eq && !is_word(t, "TO"))
        .map(|t| match t {
            Token::Word(w) => w.value.clone(),
            other => other.to_string(),
        })
        .collect();
    (!name.is_empty()).then_some(name)
}

fn version_udf() -> ScalarUDF {
    let version = format!(
        "scratchdb {} (DataFusion {})",
        crate::VERSION,
        datafusion::DATAFUSION_VERSION
    );
    create_udf(
        "version",
        vec![],
        DataType::Utf8,
        Volatility::Immutable,
        Arc::new(move |_args: &[ColumnarValue]| {
            Ok(ColumnarValue::Scalar(ScalarValue::Utf8(Some(
                version.clone(),
            ))))
        }),
    )
}
