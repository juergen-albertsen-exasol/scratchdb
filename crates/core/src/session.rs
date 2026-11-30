//! The session layer: one `Session` per client connection.

use std::sync::Arc;

use datafusion::arrow::array::{ArrayRef, StringArray};
use datafusion::arrow::datatypes::{DataType, Field, Schema, SchemaRef};
use datafusion::arrow::record_batch::RecordBatch;
use datafusion::common::ScalarValue;
use datafusion::logical_expr::{
    ColumnarValue, DdlStatement, LogicalPlan, ScalarUDF, Volatility, create_udf,
};
use datafusion::prelude::{SessionConfig, SessionContext};
use datafusion::sql::parser::Statement as DFStatement;
use datafusion::sql::sqlparser::tokenizer::Token;
use futures::stream::{self, BoxStream, StreamExt, TryStreamExt};

use crate::database::{CATALOG, DEFAULT_SCHEMA, Database};
use crate::error::{Error, ErrorCategory, Result};
use crate::parquet::{READ_PARQUET, ReadParquet};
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
    /// The result of a statement without output: no columns, no rows.
    pub fn empty() -> Self {
        Self {
            schema: Arc::new(Schema::empty()),
            batches: vec![],
        }
    }

    /// Total number of rows.
    pub fn num_rows(&self) -> usize {
        self.batches.iter().map(RecordBatch::num_rows).sum()
    }

    /// Whether the statement produced a result set (has at least one column).
    pub fn has_columns(&self) -> bool {
        !self.schema.fields().is_empty()
    }
}

/// The result of one statement whose batches arrive as the statement
/// produces them (flight-sql design D6). Errors in the stream are already
/// categorized.
pub struct ResultStream {
    /// Column names and types.
    pub schema: SchemaRef,
    /// Result rows, in order; an error ends the stream.
    pub batches: BoxStream<'static, Result<RecordBatch>>,
}

impl std::fmt::Debug for ResultStream {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("ResultStream")
            .field("schema", &self.schema)
            .finish_non_exhaustive()
    }
}

impl ResultStream {
    /// A stream over an already collected result.
    pub fn from_result(result: QueryResult) -> Self {
        Self {
            schema: result.schema,
            batches: stream::iter(result.batches.into_iter().map(Ok)).boxed(),
        }
    }

    /// Collect all batches; fails with the stream's first error.
    pub async fn collect(self) -> Result<QueryResult> {
        let batches = self.batches.try_collect().await?;
        Ok(QueryResult {
            schema: self.schema,
            batches,
        })
    }
}

/// A scratchdb session, opened with [`Database::session`]. Settings changed
/// with `SET` apply to this session only.
pub struct Session {
    ctx: SessionContext,
    db: Database,
    client: crate::client_settings::ClientSettings,
}

impl std::fmt::Debug for Session {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("Session")
            .field("session_id", &self.ctx.session_id())
            .finish()
    }
}

impl Session {
    pub(crate) fn open(db: Database) -> Self {
        let config = SessionConfig::new()
            .with_information_schema(true)
            .with_create_default_catalog_and_schema(false)
            .with_default_catalog_and_schema(CATALOG, DEFAULT_SCHEMA);
        let ctx = SessionContext::new_with_config_rt(config, db.runtime());
        ctx.register_catalog(CATALOG, db.catalog());
        ctx.register_udtf(READ_PARQUET, Arc::new(ReadParquet));
        ctx.register_udtf(
            crate::info_schema::COLUMNS_FUNCTION,
            Arc::new(crate::info_schema::ColumnsFunction {
                catalog: db.catalog(),
            }),
        );
        ctx.register_udtf(
            crate::memory::SCRATCHDB_MEMORY,
            Arc::new(crate::memory::ScratchdbMemory {
                pool: Arc::clone(db.pool()),
            }),
        );
        ctx.register_udf(version_udf());
        ctx.register_udf(ScalarUDF::from(TypeOf::new()));
        crate::pg_catalog::register(&ctx, db.oids());
        Self {
            ctx,
            db,
            client: crate::client_settings::ClientSettings::default(),
        }
    }

    /// Execute all statements in `sql` in order. Stops at the first error.
    pub async fn execute(&self, sql: &str) -> Result<Vec<QueryResult>> {
        let mut results = Vec::new();
        for statement in split_statements(sql)? {
            results.push(self.execute_statement(&statement).await?);
        }
        Ok(results)
    }

    /// Execute a single statement (no `;` splitting) and collect its result.
    pub async fn execute_statement(&self, statement: &str) -> Result<QueryResult> {
        self.execute_stream(statement).await?.collect().await
    }

    /// Execute a single statement (no `;` splitting); the result's batches
    /// arrive as the statement produces them. Statements scratchdb handles
    /// itself (`SET`, `SHOW`, `DESCRIBE`, `COPY`, ...) complete before this
    /// returns.
    pub async fn execute_stream(&self, statement: &str) -> Result<ResultStream> {
        let tokens = significant_tokens(statement)?;
        if let Some(accepted) = crate::statement::check_transaction(&tokens) {
            return accepted.map(|()| ResultStream::from_result(QueryResult::empty()));
        }
        if crate::copy::is_copy(&tokens) {
            return crate::copy::execute(self, statement)
                .await
                .map(ResultStream::from_result);
        }
        if let Some(result) = crate::settings::intercept(self, &tokens).await {
            return result.map(ResultStream::from_result);
        }
        if let Some(source) = describe_source(&tokens) {
            return self.describe(&source).await.map(ResultStream::from_result);
        }
        let result = match self.plan(statement).await {
            Ok(plan) => self.run_planned_stream(plan).await,
            Err(e) => Err(e),
        };
        match (result, set_variable_name(&tokens)) {
            (Err(err), Some(name)) if err.category == ErrorCategory::Binding => Err(Error::new(
                ErrorCategory::Binding,
                format!("unknown setting '{name}': {}", err.message),
            )),
            (result, _) => result,
        }
    }

    /// Parse and plan one statement with scratchdb's AST rewrites
    /// (result column names, `information_schema.columns`).
    ///
    /// Statements that mention the Postgres catalog are parsed as Postgres SQL
    /// with the rewrites of `datafusion-pg-catalog` and keep DataFusion's
    /// column names (pg-catalog spec "Postgres syntax in catalog statements",
    /// design D4).
    pub(crate) async fn plan(&self, sql: &str) -> Result<LogicalPlan> {
        let state = self.ctx.state();
        let mut statement = if crate::pg_catalog::is_catalog_statement(&significant_tokens(sql)?) {
            let mut statements =
                crate::pg_catalog::parse(sql).map_err(|e| Error::new(ErrorCategory::Syntax, e))?;
            if statements.len() != 1 {
                return Err(Error::new(
                    ErrorCategory::Syntax,
                    format!("expected one statement, found {}", statements.len()),
                ));
            }
            DFStatement::Statement(Box::new(statements.remove(0)))
        } else {
            let dialect = state.config().options().sql_parser.dialect;
            let mut statement = state.sql_to_statement(sql, &dialect)?;
            crate::naming::name_columns(&mut statement, sql);
            statement
        };
        crate::info_schema::rewrite_columns_view(&mut statement);
        Ok(state.statement_to_plan(statement).await?)
    }

    /// Execute a logical plan and collect its result.
    pub(crate) async fn run_plan(&self, plan: LogicalPlan) -> Result<QueryResult> {
        let df = self.ctx.execute_logical_plan(plan).await?;
        let schema = Arc::clone(df.schema().inner());
        let batches = df.collect().await?;
        Ok(QueryResult { schema, batches })
    }

    /// The database this session belongs to.
    pub(crate) fn database(&self) -> &Database {
        &self.db
    }

    /// The Postgres client settings (`application_name`, `extra_float_digits`).
    pub(crate) fn client_settings(&self) -> &crate::client_settings::ClientSettings {
        &self.client
    }

    /// The DataFusion context.
    pub(crate) fn context(&self) -> &SessionContext {
        &self.ctx
    }

    /// Run `sql` through the normal pipeline, without scratchdb's statement
    /// interception (used to extend DataFusion's own results).
    pub(crate) async fn run_datafusion(&self, sql: &str) -> Result<QueryResult> {
        self.run_sql(sql).await
    }

    async fn run_sql(&self, sql: &str) -> Result<QueryResult> {
        let plan = self.plan(sql).await?;
        self.run_planned(plan).await
    }

    /// Run a plan from [`Session::plan`], with scratchdb's `CREATE TABLE`
    /// handling, and collect its result.
    pub(crate) async fn run_planned(&self, plan: LogicalPlan) -> Result<QueryResult> {
        self.run_planned_stream(plan).await?.collect().await
    }

    /// Run a plan from [`Session::plan`], with scratchdb's `CREATE TABLE`
    /// handling, streaming its result.
    pub(crate) async fn run_planned_stream(&self, plan: LogicalPlan) -> Result<ResultStream> {
        if let LogicalPlan::Ddl(DdlStatement::CreateMemoryTable(cmd)) = plan {
            return crate::ddl::create_table(&self.ctx, cmd)
                .await
                .map(ResultStream::from_result);
        }
        // DataFusion reports missing or conflicting catalog objects in DDL as
        // execution errors; to users they are name-resolution (binding) errors.
        let is_ddl = matches!(plan, LogicalPlan::Ddl(_));
        let as_binding_if_ddl = |e: datafusion::error::DataFusionError| {
            let err = Error::from(e);
            if is_ddl && err.category == ErrorCategory::Execution {
                Error::new(ErrorCategory::Binding, err.message)
            } else {
                err
            }
        };
        let df = self
            .ctx
            .execute_logical_plan(plan)
            .await
            .map_err(as_binding_if_ddl)?;
        let schema = Arc::clone(df.schema().inner());
        let batches = df
            .execute_stream()
            .await?
            .map(|batch| batch.map_err(Error::from))
            .boxed();
        Ok(ResultStream { schema, batches })
    }

    /// `DESCRIBE <source>`: one row per column of `SELECT * FROM <source>`.
    async fn describe(&self, source: &str) -> Result<QueryResult> {
        let df = self.ctx.sql(&format!("SELECT * FROM {source}")).await?;
        let mut fields: Vec<_> = df.schema().fields().iter().cloned().collect();
        // A table name: report nullability as declared (NOT NULL columns).
        let is_name = !source.starts_with('\'') && !source.contains('(');
        if is_name && let Ok(provider) = self.ctx.table_provider(source).await {
            let declared = crate::table::declared_schema(provider.as_ref());
            if declared.fields().len() == fields.len() {
                fields = declared.fields().iter().cloned().collect();
            }
        }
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
