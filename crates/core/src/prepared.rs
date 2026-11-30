//! Prepared statements: parameter types and result columns before execution,
//! then execution with parameter values (pg-wire design D2). Interfaces that
//! need types up front (the Postgres extended query protocol) use these; the
//! others run SQL text with [`Session::execute_statement`].

use std::sync::Arc;

use datafusion::arrow::datatypes::{DataType, Field, Schema, SchemaRef};
use datafusion::common::{ParamValues, ScalarValue};
use datafusion::logical_expr::LogicalPlan;
use datafusion::sql::sqlparser::tokenizer::Token;

use crate::error::{Error, ErrorCategory, Result};
use crate::session::{QueryResult, ResultStream, Session};
use crate::sql::{significant_tokens, split_statements};
use crate::statement::{StatementKind, classify};

/// A statement prepared with [`Session::prepare`].
#[derive(Debug, Clone)]
pub struct Prepared {
    sql: String,
    kind: StatementKind,
    schema: SchemaRef,
    parameter_types: Vec<Option<DataType>>,
    /// The plan for statements DataFusion plans; `None` for statements
    /// scratchdb handles itself, which run from their text.
    plan: Option<LogicalPlan>,
}

impl Prepared {
    /// Type of each parameter `$1`, `$2`, …; `None` when the statement does
    /// not imply one.
    pub fn parameter_types(&self) -> &[Option<DataType>] {
        &self.parameter_types
    }

    /// Result columns; empty for statements that return none.
    pub fn result_schema(&self) -> SchemaRef {
        Arc::clone(&self.schema)
    }

    /// Kind of statement.
    pub fn kind(&self) -> &StatementKind {
        &self.kind
    }

    /// The statement's SQL text.
    pub fn sql(&self) -> &str {
        &self.sql
    }
}

fn syntax(message: impl Into<String>) -> Error {
    Error::new(ErrorCategory::Syntax, message)
}

fn utf8_fields(names: &[&str]) -> SchemaRef {
    Arc::new(Schema::new(
        names
            .iter()
            .map(|n| Field::new(*n, DataType::Utf8, true))
            .collect::<Vec<_>>(),
    ))
}

fn count_schema() -> SchemaRef {
    Arc::new(Schema::new(vec![Field::new(
        "count",
        DataType::UInt64,
        false,
    )]))
}

fn is_word(token: &Token, word: &str) -> bool {
    matches!(token, Token::Word(w) if w.quote_style.is_none() && w.value.eq_ignore_ascii_case(word))
}

/// `SHOW` forms that DataFusion plans as queries with their own columns.
const PLANNED_SHOW: &[&str] = &["TABLES", "COLUMNS", "FUNCTIONS"];

impl Session {
    /// Prepare one statement: determine its parameter types and result
    /// columns without running it.
    pub async fn prepare(&self, statement: &str) -> Result<Prepared> {
        let statements = split_statements(statement)?;
        let [sql] = statements.as_slice() else {
            return Err(syntax(format!(
                "a prepared statement must contain exactly one statement, found {}",
                statements.len()
            )));
        };
        let tokens = significant_tokens(sql)?;
        let kind = classify(&tokens);
        let fixed = |schema: SchemaRef| -> Result<Prepared> {
            if tokens.iter().any(|t| matches!(t, Token::Placeholder(_))) {
                return Err(syntax(
                    "parameters ($1, $2, ...) are allowed only in queries and INSERT",
                ));
            }
            Ok(Prepared {
                sql: sql.clone(),
                kind: kind.clone(),
                schema,
                parameter_types: vec![],
                plan: None,
            })
        };
        let first = tokens.first();
        if let Some(accepted) = crate::statement::check_transaction(&tokens) {
            accepted?;
            return fixed(Arc::new(Schema::empty()));
        }
        if crate::copy::is_copy(&tokens) {
            return fixed(count_schema());
        }
        if first.is_some_and(|t| is_word(t, "SET")) {
            return fixed(Arc::new(Schema::empty()));
        }
        if first.is_some_and(|t| is_word(t, "SHOW"))
            && !tokens
                .get(1)
                .is_some_and(|t| PLANNED_SHOW.iter().any(|w| is_word(t, w)))
        {
            return fixed(utf8_fields(&["name", "value"]));
        }
        if first.is_some_and(|t| is_word(t, "DESCRIBE") || is_word(t, "DESC")) {
            return fixed(utf8_fields(&["column_name", "data_type", "is_nullable"]));
        }

        let plan = self.plan(sql).await?;
        // DDL plans carry the created object's schema, but their result has
        // no columns (or a `count` for CREATE TABLE AS).
        let schema = match (&kind, &plan) {
            (StatementKind::CreateTableAs, _) => count_schema(),
            (_, LogicalPlan::Ddl(_)) => Arc::new(Schema::empty()),
            _ => Arc::clone(plan.schema().inner()),
        };
        let parameter_types = parameter_types(&plan)?;
        Ok(Prepared {
            sql: sql.clone(),
            kind,
            schema,
            parameter_types,
            plan: Some(plan),
        })
    }

    /// Execute a prepared statement with one value per parameter. Values are
    /// converted to the parameter types; a value that cannot be converted
    /// fails with category `type`.
    pub async fn execute_prepared(
        &self,
        prepared: &Prepared,
        params: &[ScalarValue],
    ) -> Result<QueryResult> {
        self.execute_prepared_stream(prepared, params)
            .await?
            .collect()
            .await
    }

    /// [`Session::execute_prepared`], with the result's batches arriving as
    /// the statement produces them.
    pub async fn execute_prepared_stream(
        &self,
        prepared: &Prepared,
        params: &[ScalarValue],
    ) -> Result<ResultStream> {
        if params.len() != prepared.parameter_types.len() {
            return Err(Error::new(
                ErrorCategory::Binding,
                format!(
                    "statement has {} parameters, but {} values were given",
                    prepared.parameter_types.len(),
                    params.len()
                ),
            ));
        }
        let Some(plan) = &prepared.plan else {
            return self.execute_stream(&prepared.sql).await;
        };
        if params.is_empty() {
            return self.run_planned_stream(plan.clone()).await;
        }
        let values = params
            .iter()
            .zip(&prepared.parameter_types)
            .enumerate()
            .map(|(i, (value, ty))| match ty {
                Some(ty) if value.data_type() != *ty => value.cast_to(ty).map_err(|e| {
                    Error::new(
                        ErrorCategory::Type,
                        format!("invalid value {value} for parameter ${}: {e}", i + 1),
                    )
                }),
                _ => Ok(value.clone()),
            })
            .collect::<Result<Vec<_>>>()?;
        let plan = plan.clone().with_param_values(ParamValues::from(values))?;
        self.run_planned_stream(plan).await
    }
}

/// Parameter types by position, from DataFusion's `$n` placeholders.
fn parameter_types(plan: &LogicalPlan) -> Result<Vec<Option<DataType>>> {
    let types = plan.get_parameter_types()?;
    let mut out = Vec::new();
    for (name, ty) in types {
        let index = name
            .strip_prefix('$')
            .and_then(|n| n.parse::<usize>().ok())
            .filter(|n| *n >= 1)
            .ok_or_else(|| syntax(format!("invalid parameter {name}: use $1, $2, ...")))?;
        if out.len() < index {
            out.resize(index, None);
        }
        out[index - 1] = ty;
    }
    Ok(out)
}
