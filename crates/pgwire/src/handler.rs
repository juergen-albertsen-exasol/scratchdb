//! Simple and extended query handlers over one `Session` per connection
//! (pg-wire spec "Simple query protocol", "Extended query protocol",
//! "Command tags"; design D2, D3, D6).

use std::fmt::Debug;
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};

use async_trait::async_trait;
use chrono::{DateTime, NaiveDate, NaiveDateTime, Utc};
use datafusion::arrow::datatypes::DataType;
use datafusion::common::ScalarValue;
use futures::{Sink, stream};
use pgwire::api::portal::{Format, Portal};
use pgwire::api::query::{ExtendedQueryHandler, SimpleQueryHandler};
use pgwire::api::results::{
    DataRowEncoder, DescribePortalResponse, DescribeStatementResponse, FieldInfo, QueryResponse,
    Response, Tag,
};
use pgwire::api::stmt::{QueryParser, StoredStatement};
use pgwire::api::store::PortalStore;
use pgwire::api::{ClientInfo, ClientPortalStore, Type};
use pgwire::error::{ErrorInfo, PgWireError, PgWireResult};
use pgwire::messages::PgWireBackendMessage;
use postgres_types::FromSql;
use scratchdb_core::{Prepared, QueryResult, Session, StatementKind};

use crate::auth::{APPLICATION_NAME, EXTRA_FLOAT_DIGITS};
use crate::errors::{from_core, user_error};
use crate::types::{PgValue, arrow_type, column_values, pg_type};

/// The query handlers of one connection.
pub(crate) struct Backend {
    session: Arc<Session>,
    parser: Arc<Parser>,
}

impl Backend {
    pub(crate) fn new(session: Session) -> Self {
        let session = Arc::new(session);
        Self {
            parser: Arc::new(Parser {
                session: Arc::clone(&session),
                startup_applied: AtomicBool::new(false),
            }),
            session,
        }
    }
}

/// Prepares statements in the connection's session.
pub(crate) struct Parser {
    session: Arc<Session>,
    startup_applied: AtomicBool,
}

impl Parser {
    /// Apply the client's startup `application_name` and
    /// `extra_float_digits` to the session, once, before its first statement.
    async fn apply_startup<C: ClientInfo>(&self, client: &C) -> PgWireResult<()> {
        if self.startup_applied.swap(true, Ordering::SeqCst) {
            return Ok(());
        }
        for name in [APPLICATION_NAME, EXTRA_FLOAT_DIGITS] {
            if let Some(value) = client.metadata().get(name) {
                let sql = format!("SET {name} = '{}'", value.replace('\'', "''"));
                self.session
                    .execute_statement(&sql)
                    .await
                    .map_err(from_core)?;
            }
        }
        Ok(())
    }
}

type Statement = Arc<Prepared>;

fn field_infos(
    result_schema: &datafusion::arrow::datatypes::Schema,
    format: &Format,
) -> Vec<FieldInfo> {
    result_schema
        .fields()
        .iter()
        .enumerate()
        .map(|(i, f)| {
            FieldInfo::new(
                f.name().clone(),
                None,
                None,
                pg_type(f.data_type()),
                format.format_for(i),
            )
        })
        .collect()
}

/// Result columns as sent over the wire: statements whose count travels in
/// the command tag (design D6) send no rows, so they describe no columns.
fn wire_fields(prepared: &Prepared, format: &Format) -> Vec<FieldInfo> {
    match prepared.kind() {
        StatementKind::Insert | StatementKind::CreateTableAs | StatementKind::Copy => vec![],
        _ => field_infos(&prepared.result_schema(), format),
    }
}

/// Parameter types as reported to the client: declared by the client, else
/// implied by the query, else `text`.
fn parameter_types(stmt: &StoredStatement<Statement>) -> Vec<Type> {
    stmt.statement
        .parameter_types()
        .iter()
        .enumerate()
        .map(|(i, inferred)| {
            let declared = stmt
                .parameter_types
                .get(i)
                .cloned()
                .flatten()
                .filter(|t| *t != Type::UNKNOWN);
            declared
                .or_else(|| inferred.as_ref().map(pg_type))
                .unwrap_or(Type::TEXT)
        })
        .collect()
}

#[async_trait]
impl QueryParser for Parser {
    type Statement = Statement;

    async fn parse_sql<C>(
        &self,
        client: &C,
        sql: &str,
        _types: &[Option<Type>],
    ) -> PgWireResult<Option<Statement>>
    where
        C: ClientInfo + Unpin + Send + Sync,
    {
        self.apply_startup(client).await?;
        let statements = scratchdb_core::sql::split_statements(sql).map_err(from_core)?;
        if statements.is_empty() {
            return Ok(None);
        }
        let prepared = self.session.prepare(sql).await.map_err(from_core)?;
        Ok(Some(Arc::new(prepared)))
    }

    fn get_parameter_types(&self, stmt: &Statement) -> PgWireResult<Vec<Type>> {
        Ok(stmt
            .parameter_types()
            .iter()
            .map(|t| t.as_ref().map(pg_type).unwrap_or(Type::TEXT))
            .collect())
    }

    fn get_result_schema(
        &self,
        stmt: &Statement,
        column_format: Option<&Format>,
    ) -> PgWireResult<Vec<FieldInfo>> {
        Ok(wire_fields(
            stmt,
            column_format.unwrap_or(&Format::UnifiedText),
        ))
    }
}

/// The `count` value of an `INSERT`, `COPY` or `CREATE TABLE AS` result.
fn count_of(result: &QueryResult) -> usize {
    use datafusion::arrow::array::{Array, AsArray};
    use datafusion::arrow::datatypes::UInt64Type;
    result
        .batches
        .iter()
        .filter(|b| b.num_columns() == 1 && b.num_rows() == 1)
        .find_map(|b| {
            let col = b.column(0);
            (*col.data_type() == DataType::UInt64 && col.is_valid(0))
                .then(|| col.as_primitive::<UInt64Type>().value(0))
        })
        .and_then(|n| usize::try_from(n).ok())
        .unwrap_or(0)
}

/// Encode a statement's result as a Postgres response (design D6).
fn respond(kind: &StatementKind, result: QueryResult, format: &Format) -> PgWireResult<Response> {
    let execution = |tag: Tag| Ok(Response::Execution(tag));
    match kind {
        StatementKind::Insert => {
            execution(Tag::new("INSERT").with_oid(0).with_rows(count_of(&result)))
        }
        StatementKind::CreateTableAs => execution(Tag::new("SELECT").with_rows(count_of(&result))),
        StatementKind::Copy => execution(Tag::new("COPY").with_rows(count_of(&result))),
        StatementKind::Begin => execution(Tag::new("BEGIN")),
        StatementKind::Commit => execution(Tag::new("COMMIT")),
        StatementKind::Rollback => execution(Tag::new("ROLLBACK")),
        StatementKind::Other(tag) if !result.has_columns() => execution(Tag::new(tag)),
        _ => rows(result, format),
    }
}

fn rows(result: QueryResult, format: &Format) -> PgWireResult<Response> {
    let fields = Arc::new(field_infos(&result.schema, format));
    let mut encoder = DataRowEncoder::new(Arc::clone(&fields));
    let mut out = Vec::with_capacity(result.num_rows());
    for batch in &result.batches {
        let columns = batch
            .columns()
            .iter()
            .zip(fields.iter())
            .map(|(array, field)| column_values(array, field.datatype()))
            .collect::<Result<Vec<Vec<PgValue>>, _>>()
            .map_err(|e| user_error("XX000", e.to_string()))?;
        for row in 0..batch.num_rows() {
            for column in &columns {
                encoder.encode_field(&column[row])?;
            }
            out.push(Ok(encoder.take_row()));
        }
    }
    Ok(Response::Query(QueryResponse::new(
        fields,
        stream::iter(out),
    )))
}

fn error_response(err: PgWireError) -> Response {
    let info: ErrorInfo = err.into();
    Response::Error(Box::new(info))
}

#[async_trait]
impl SimpleQueryHandler for Backend {
    async fn do_query<C>(&self, client: &mut C, query: &str) -> PgWireResult<Vec<Response>>
    where
        C: ClientInfo + ClientPortalStore + Sink<PgWireBackendMessage> + Unpin + Send + Sync,
        C::PortalStore: PortalStore,
        C::Error: Debug,
        PgWireError: From<<C as Sink<PgWireBackendMessage>>::Error>,
    {
        if let Err(e) = self.parser.apply_startup(client).await {
            return Ok(vec![error_response(e)]);
        }
        let statements = match scratchdb_core::sql::split_statements(query) {
            Ok(s) => s,
            Err(e) => return Ok(vec![error_response(from_core(e))]),
        };
        if statements.is_empty() {
            return Ok(vec![Response::EmptyQuery]);
        }
        let mut responses = Vec::with_capacity(statements.len());
        for sql in &statements {
            let outcome = async {
                let kind = StatementKind::of(sql).map_err(from_core)?;
                let result = self
                    .session
                    .execute_statement(sql)
                    .await
                    .map_err(from_core)?;
                respond(&kind, result, &Format::UnifiedText)
            }
            .await;
            match outcome {
                Ok(response) => responses.push(response),
                Err(e) => {
                    // The first error ends the message; earlier results stay.
                    responses.push(error_response(e));
                    break;
                }
            }
        }
        Ok(responses)
    }
}

fn invalid_parameter(index: usize, message: impl std::fmt::Display) -> PgWireError {
    user_error(
        "22P02",
        format!("invalid value for parameter ${}: {message}", index + 1),
    )
}

/// A binary parameter value of Postgres type `ty`.
fn decode_binary(index: usize, ty: &Type, bytes: &[u8]) -> PgWireResult<ScalarValue> {
    fn get<'a, T: FromSql<'a>>(index: usize, ty: &Type, bytes: &'a [u8]) -> PgWireResult<T> {
        T::from_sql(ty, bytes).map_err(|e| invalid_parameter(index, e))
    }
    Ok(match *ty {
        Type::BOOL => ScalarValue::Boolean(Some(get(index, ty, bytes)?)),
        Type::INT2 => ScalarValue::Int16(Some(get(index, ty, bytes)?)),
        Type::INT4 => ScalarValue::Int32(Some(get(index, ty, bytes)?)),
        Type::INT8 => ScalarValue::Int64(Some(get(index, ty, bytes)?)),
        Type::FLOAT4 => ScalarValue::Float32(Some(get(index, ty, bytes)?)),
        Type::FLOAT8 => ScalarValue::Float64(Some(get(index, ty, bytes)?)),
        Type::TEXT | Type::VARCHAR | Type::BPCHAR | Type::NAME | Type::UNKNOWN => {
            ScalarValue::Utf8(Some(get::<String>(index, ty, bytes)?))
        }
        Type::BYTEA => ScalarValue::Binary(Some(get::<Vec<u8>>(index, ty, bytes)?)),
        Type::DATE => {
            let d: NaiveDate = get(index, ty, bytes)?;
            let days = d.signed_duration_since(NaiveDate::default()).num_days();
            ScalarValue::Date32(Some(
                i32::try_from(days).map_err(|e| invalid_parameter(index, e))?,
            ))
        }
        Type::TIMESTAMP => {
            let ts: NaiveDateTime = get(index, ty, bytes)?;
            ScalarValue::TimestampMicrosecond(Some(ts.and_utc().timestamp_micros()), None)
        }
        Type::TIMESTAMPTZ => {
            let ts: DateTime<Utc> = get(index, ty, bytes)?;
            ScalarValue::TimestampMicrosecond(Some(ts.timestamp_micros()), Some("UTC".into()))
        }
        _ => {
            return Err(invalid_parameter(
                index,
                format!("binary format for type {ty} is not supported; send it as text"),
            ));
        }
    })
}

/// Parameter values of a portal, as the session expects them (design D7).
fn decode_parameters(portal: &Portal<Statement>) -> PgWireResult<Vec<ScalarValue>> {
    let types = parameter_types(&portal.statement);
    let inferred = portal.statement.statement.parameter_types();
    let mut values = Vec::with_capacity(portal.parameters.len());
    for (i, bytes) in portal.parameters.iter().enumerate() {
        let ty = types.get(i).cloned().unwrap_or(Type::TEXT);
        // The type to read the value as when the query implies none.
        let target = inferred
            .get(i)
            .cloned()
            .flatten()
            .or_else(|| arrow_type(&ty))
            .unwrap_or(DataType::Utf8);
        let value = match bytes {
            None => ScalarValue::try_from(&target).map_err(|e| invalid_parameter(i, e))?,
            Some(b) if portal.parameter_format.is_binary(i) => decode_binary(i, &ty, b)?,
            Some(b) => {
                let text = std::str::from_utf8(b).map_err(|e| invalid_parameter(i, e))?;
                let value = ScalarValue::Utf8(Some(text.to_string()));
                // Implied types are cast by the session; others here.
                if inferred.get(i).cloned().flatten().is_none() && target != DataType::Utf8 {
                    value
                        .cast_to(&target)
                        .map_err(|e| invalid_parameter(i, e))?
                } else {
                    value
                }
            }
        };
        values.push(value);
    }
    Ok(values)
}

#[async_trait]
impl ExtendedQueryHandler for Backend {
    type Statement = Statement;
    type QueryParser = Parser;

    fn query_parser(&self) -> Arc<Self::QueryParser> {
        Arc::clone(&self.parser)
    }

    async fn do_describe_statement<C>(
        &self,
        _client: &mut C,
        target: &StoredStatement<Self::Statement>,
    ) -> PgWireResult<DescribeStatementResponse>
    where
        C: ClientInfo + ClientPortalStore + Sink<PgWireBackendMessage> + Unpin + Send + Sync,
        C::PortalStore: PortalStore<Statement = Self::Statement>,
        C::Error: Debug,
        PgWireError: From<<C as Sink<PgWireBackendMessage>>::Error>,
    {
        Ok(DescribeStatementResponse::new(
            parameter_types(target),
            wire_fields(&target.statement, &Format::UnifiedText),
        ))
    }

    async fn do_describe_portal<C>(
        &self,
        _client: &mut C,
        target: &Portal<Self::Statement>,
    ) -> PgWireResult<DescribePortalResponse>
    where
        C: ClientInfo + ClientPortalStore + Sink<PgWireBackendMessage> + Unpin + Send + Sync,
        C::PortalStore: PortalStore<Statement = Self::Statement>,
        C::Error: Debug,
        PgWireError: From<<C as Sink<PgWireBackendMessage>>::Error>,
    {
        Ok(DescribePortalResponse::new(wire_fields(
            &target.statement.statement,
            &target.result_column_format,
        )))
    }

    async fn do_query<C>(
        &self,
        _client: &mut C,
        portal: &Portal<Self::Statement>,
        _max_rows: usize,
    ) -> PgWireResult<Response>
    where
        C: ClientInfo + ClientPortalStore + Sink<PgWireBackendMessage> + Unpin + Send + Sync,
        C::PortalStore: PortalStore<Statement = Self::Statement>,
        C::Error: Debug,
        PgWireError: From<<C as Sink<PgWireBackendMessage>>::Error>,
    {
        let prepared = &portal.statement.statement;
        let params = decode_parameters(portal)?;
        let result = self
            .session
            .execute_prepared(prepared, &params)
            .await
            .map_err(from_core)?;
        respond(prepared.kind(), result, &portal.result_column_format)
    }
}
