//! The `FlightSqlService` implementation (flight-sql spec; design D4–D10).

use std::pin::Pin;
use std::sync::{Arc, LazyLock};

use arrow_flight::encode::FlightDataEncoderBuilder;
use arrow_flight::error::FlightError;
use arrow_flight::flight_service_server::FlightService;
use arrow_flight::sql::metadata::{SqlInfoData, SqlInfoDataBuilder};
use arrow_flight::sql::server::{FlightSqlService, PeekableFlightDataStream};
use arrow_flight::sql::{
    ActionBeginSavepointRequest, ActionBeginSavepointResult, ActionBeginTransactionRequest,
    ActionBeginTransactionResult, ActionCancelQueryRequest, ActionCancelQueryResult,
    ActionClosePreparedStatementRequest, ActionCreatePreparedStatementRequest,
    ActionCreatePreparedStatementResult, ActionCreatePreparedSubstraitPlanRequest,
    ActionEndSavepointRequest, ActionEndTransactionRequest, Any, CommandGetCatalogs,
    CommandGetCrossReference, CommandGetDbSchemas, CommandGetExportedKeys, CommandGetImportedKeys,
    CommandGetPrimaryKeys, CommandGetSqlInfo, CommandGetTableTypes, CommandGetTables,
    CommandGetXdbcTypeInfo, CommandPreparedStatementQuery, CommandPreparedStatementUpdate,
    CommandStatementIngest, CommandStatementQuery, CommandStatementSubstraitPlan,
    CommandStatementUpdate, DoPutPreparedStatementResult, ProstMessageExt, SqlInfo,
    SqlSupportedTransaction, TicketStatementQuery,
};
use arrow_flight::{
    Action, FlightDescriptor, FlightEndpoint, FlightInfo, HandshakeRequest, HandshakeResponse,
    IpcMessage, SchemaAsIpc, Ticket,
};
use datafusion::arrow::array::{Array, UInt64Array};
use datafusion::arrow::datatypes::{DataType, Field, Schema, SchemaRef};
use datafusion::arrow::ipc::writer::IpcWriteOptions;
use datafusion::arrow::record_batch::RecordBatch;
use datafusion::common::ScalarValue;
use futures::{Stream, StreamExt, TryStreamExt, stream};
use prost::Message;
use scratchdb_core::{Prepared, QueryResult, StatementKind};
use tonic::{Request, Response, Status, Streaming};

use crate::close_session::{CLOSE_SESSION, CloseSessionRequest, CloseSessionResult};
use crate::errors::{not_found, status, unsupported};
use crate::metadata;
use crate::sessions::{
    AUTHORIZATION, Pending, SessionState, Sessions, bearer_value, decode_id, encode_id,
};
use crate::types::{to_wire, wire_schema};

/// Server information for `GetSqlInfo` (design D9).
static SQL_INFO: LazyLock<Result<SqlInfoData, String>> = LazyLock::new(|| {
    let mut builder = SqlInfoDataBuilder::new();
    builder.append(SqlInfo::FlightSqlServerName, "scratchdb");
    builder.append(SqlInfo::FlightSqlServerVersion, scratchdb_core::VERSION);
    builder.append(
        SqlInfo::FlightSqlServerArrowVersion,
        datafusion::arrow::ARROW_VERSION,
    );
    builder.append(SqlInfo::FlightSqlServerReadOnly, false);
    builder.append(SqlInfo::FlightSqlServerSql, true);
    builder.append(SqlInfo::FlightSqlServerSubstrait, false);
    builder.append(
        SqlInfo::FlightSqlServerTransaction,
        SqlSupportedTransaction::None as i32,
    );
    builder.build().map_err(|e| e.to_string())
});

fn sql_info() -> Result<&'static SqlInfoData, Status> {
    SQL_INFO
        .as_ref()
        .map_err(|e| Status::internal(format!("cannot build server information: {e}")))
}

/// The Flight SQL service of one server: all sessions of one database.
#[derive(Debug)]
pub(crate) struct ScratchFlightSql {
    sessions: Sessions,
}

impl ScratchFlightSql {
    pub(crate) fn new(sessions: Sessions) -> Self {
        Self { sessions }
    }

    fn session<T>(&self, request: &Request<T>) -> Result<Arc<SessionState>, Status> {
        self.sessions.session(request.metadata())
    }

    /// Prepare `sql` and make it redeemable by a ticket (design D5): queries
    /// run at `DoGet`, everything else runs now.
    async fn flight_info(
        &self,
        state: &SessionState,
        prepared: Prepared,
        params: Vec<ScalarValue>,
        descriptor: FlightDescriptor,
    ) -> Result<FlightInfo, Status> {
        let (pending, schema, total) = if *prepared.kind() == StatementKind::Query {
            let schema = wire_schema(&prepared.result_schema());
            (
                Pending::Query {
                    prepared: Box::new(prepared),
                    params,
                },
                schema,
                -1,
            )
        } else {
            let result = state
                .session
                .execute_prepared(&prepared, &params)
                .await
                .map_err(|e| status(&e))?;
            let schema = wire_schema(&result.schema);
            let rows = i64::try_from(result.num_rows()).unwrap_or(i64::MAX);
            (Pending::Done(result), schema, rows)
        };
        let id = state.add_ticket(pending, Arc::clone(&schema));
        let ticket = TicketStatementQuery {
            statement_handle: encode_id(id).into(),
        };
        let endpoint =
            FlightEndpoint::new().with_ticket(Ticket::new(ticket.as_any().encode_to_vec()));
        FlightInfo::new()
            .try_with_schema(&schema)
            .map_err(|e| Status::internal(format!("cannot encode the result schema: {e}")))
            .map(|info| {
                info.with_endpoint(endpoint)
                    .with_descriptor(descriptor)
                    .with_total_records(total)
                    .with_ordered(true)
            })
    }

    /// Prepare one statement; `?` parameters are numbered `$1`, `$2`, ...
    /// (design D12).
    async fn prepare(&self, state: &SessionState, sql: &str) -> Result<Prepared, Status> {
        let sql = scratchdb_core::sql::number_placeholders(sql).map_err(|e| status(&e))?;
        state.session.prepare(&sql).await.map_err(|e| status(&e))
    }

    /// Run a statement that returns no rows; its record count (design D5).
    async fn update(
        &self,
        state: &SessionState,
        prepared: &Prepared,
        params: &[ScalarValue],
    ) -> Result<i64, Status> {
        let result = state
            .session
            .execute_prepared(prepared, params)
            .await
            .map_err(|e| status(&e))?;
        Ok(record_count(prepared.kind(), &result))
    }
}

/// `FlightInfo` for a metadata command: its result schema and one endpoint
/// whose ticket is the command itself (flight-sql-metadata-ingest design D2).
fn metadata_info(
    command: &impl ProstMessageExt,
    schema: &Schema,
    descriptor: FlightDescriptor,
) -> Result<Response<FlightInfo>, Status> {
    let endpoint = FlightEndpoint::new().with_ticket(Ticket::new(command.as_any().encode_to_vec()));
    let info = FlightInfo::new()
        .try_with_schema(schema)
        .map_err(|e| Status::internal(format!("cannot encode a schema: {e}")))?
        .with_endpoint(endpoint)
        .with_descriptor(descriptor);
    Ok(Response::new(info))
}

/// A `DoGet` reply carrying one batch.
fn reply(batch: RecordBatch) -> Result<Response<DoGetStream>, Status> {
    Ok(Response::new(encode(
        batch.schema(),
        stream::iter([Ok(batch)]),
    )))
}

/// `count` of INSERT, CREATE TABLE AS and COPY; 0 for other statements.
fn record_count(kind: &StatementKind, result: &QueryResult) -> i64 {
    if !matches!(
        kind,
        StatementKind::Insert | StatementKind::CreateTableAs | StatementKind::Copy
    ) {
        return 0;
    }
    let total: u64 = result
        .batches
        .iter()
        .filter(|b| b.num_columns() > 0)
        .filter_map(|b| b.column(0).as_any().downcast_ref::<UInt64Array>())
        .flat_map(|a| a.iter().flatten())
        .sum();
    i64::try_from(total).unwrap_or(i64::MAX)
}

fn rejects_rows(prepared: &Prepared) -> Result<(), Status> {
    if *prepared.kind() == StatementKind::Query {
        return Err(Status::invalid_argument(
            "the statement returns rows; execute it as a query",
        ));
    }
    Ok(())
}

/// Read parameter rows from a `DoPut` stream: one `Vec<ScalarValue>` per row.
async fn parameter_rows(
    request: Request<PeekableFlightDataStream>,
    expected: usize,
) -> Result<Vec<Vec<ScalarValue>>, Status> {
    // A statement without parameters arrives as one message that carries only
    // the descriptor; it has no IPC data to decode.
    let stream = request
        .into_inner()
        .try_filter(|data| futures::future::ready(!data.data_header.is_empty()))
        .map_err(FlightError::from);
    let batches: Vec<RecordBatch> =
        arrow_flight::decode::FlightRecordBatchStream::new_from_flight_data(stream)
            .try_collect()
            .await
            .map_err(|e| Status::invalid_argument(format!("cannot read parameters: {e}")))?;
    let mut rows = Vec::new();
    for batch in batches {
        if batch.num_rows() > 0 && batch.num_columns() != expected {
            return Err(Status::invalid_argument(format!(
                "the statement has {expected} parameter(s), but {} parameter column(s) were \
                 given",
                batch.num_columns()
            )));
        }
        for row in 0..batch.num_rows() {
            let values = batch
                .columns()
                .iter()
                .map(|column| ScalarValue::try_from_array(column, row))
                .collect::<Result<Vec<_>, _>>()
                .map_err(|e| Status::invalid_argument(format!("cannot read parameters: {e}")))?;
            rows.push(values);
        }
    }
    Ok(rows)
}

fn handle(bytes: &[u8]) -> Result<u64, Status> {
    decode_id(bytes).ok_or_else(|| not_found("prepared statement"))
}

/// The parameter schema of a prepared statement: `$1`, `$2`, ... with the
/// implied type, else `Utf8`.
fn parameter_schema(prepared: &Prepared) -> Schema {
    Schema::new(
        prepared
            .parameter_types()
            .iter()
            .enumerate()
            .map(|(i, ty)| {
                let ty = ty.clone().unwrap_or(DataType::Utf8);
                Field::new(format!("${}", i + 1), ty, true)
            })
            .collect::<Vec<_>>(),
    )
}

fn schema_bytes(schema: &Schema) -> Result<bytes::Bytes, Status> {
    let IpcMessage(bytes) = SchemaAsIpc::new(schema, &IpcWriteOptions::default())
        .try_into()
        .map_err(|e: datafusion::arrow::error::ArrowError| {
            Status::internal(format!("cannot encode a schema: {e}"))
        })?;
    Ok(bytes)
}

type DoGetStream = <ScratchFlightSql as FlightService>::DoGetStream;

/// Encode a stream of batches announced with `schema`.
fn encode(
    schema: SchemaRef,
    batches: impl Stream<Item = Result<RecordBatch, FlightError>> + Send + 'static,
) -> DoGetStream {
    let wire = Arc::clone(&schema);
    let batches = batches.map(move |b| b.and_then(|b| Ok(to_wire(&b, &wire)?)));
    Box::pin(
        FlightDataEncoderBuilder::new()
            .with_schema(schema)
            .build(batches)
            .map_err(Status::from),
    )
}

#[tonic::async_trait]
impl FlightSqlService for ScratchFlightSql {
    type FlightService = ScratchFlightSql;

    async fn do_handshake(
        &self,
        request: Request<Streaming<HandshakeRequest>>,
    ) -> Result<
        Response<Pin<Box<dyn Stream<Item = Result<HandshakeResponse, Status>> + Send>>>,
        Status,
    > {
        let token = self.sessions.login(request.metadata())?;
        let reply = HandshakeResponse {
            protocol_version: 0,
            payload: token.clone().into(),
        };
        let output: Pin<Box<dyn Stream<Item = Result<HandshakeResponse, Status>> + Send>> =
            Box::pin(stream::iter([Ok(reply)]));
        let mut response = Response::new(output);
        let value = bearer_value(&token)
            .parse()
            .map_err(|_| Status::internal("cannot encode the session token"))?;
        response.metadata_mut().insert(AUTHORIZATION, value);
        Ok(response)
    }

    // Statements (spec "Statement queries", "Statement updates").

    async fn get_flight_info_statement(
        &self,
        query: CommandStatementQuery,
        request: Request<FlightDescriptor>,
    ) -> Result<Response<FlightInfo>, Status> {
        let state = self.session(&request)?;
        let prepared = self.prepare(&state, &query.query).await?;
        if !prepared.parameter_types().is_empty() {
            return Err(Status::invalid_argument(
                "the statement has parameters; use a prepared statement to bind them",
            ));
        }
        let info = self
            .flight_info(&state, prepared, vec![], request.into_inner())
            .await?;
        Ok(Response::new(info))
    }

    async fn do_get_statement(
        &self,
        ticket: TicketStatementQuery,
        request: Request<Ticket>,
    ) -> Result<Response<DoGetStream>, Status> {
        let state = self.session(&request)?;
        let id = decode_id(&ticket.statement_handle).ok_or_else(|| not_found("ticket"))?;
        let (pending, schema) = state.take_ticket(id).ok_or_else(|| not_found("ticket"))?;
        let stream = match pending {
            Pending::Done(result) => {
                encode(schema, stream::iter(result.batches.into_iter().map(Ok)))
            }
            Pending::Query { prepared, params } => {
                let result = state
                    .session
                    .execute_prepared_stream(&prepared, &params)
                    .await
                    .map_err(|e| status(&e))?;
                let batches = result
                    .batches
                    .map(|b| b.map_err(|e| FlightError::Tonic(Box::new(status(&e)))));
                encode(schema, batches)
            }
        };
        Ok(Response::new(stream))
    }

    async fn do_put_statement_update(
        &self,
        command: CommandStatementUpdate,
        request: Request<PeekableFlightDataStream>,
    ) -> Result<i64, Status> {
        let state = self.session(&request)?;
        let prepared = self.prepare(&state, &command.query).await?;
        rejects_rows(&prepared)?;
        if !prepared.parameter_types().is_empty() {
            return Err(Status::invalid_argument(
                "the statement has parameters; use a prepared statement to bind them",
            ));
        }
        self.update(&state, &prepared, &[]).await
    }

    // Prepared statements (spec "Prepared statements").

    async fn do_action_create_prepared_statement(
        &self,
        query: ActionCreatePreparedStatementRequest,
        request: Request<Action>,
    ) -> Result<ActionCreatePreparedStatementResult, Status> {
        let state = self.session(&request)?;
        let prepared = self.prepare(&state, &query.query).await?;
        let dataset_schema = schema_bytes(&wire_schema(&prepared.result_schema()))?;
        let parameter_schema = schema_bytes(&parameter_schema(&prepared))?;
        let id = state.add_prepared(prepared);
        Ok(ActionCreatePreparedStatementResult {
            prepared_statement_handle: encode_id(id).into(),
            dataset_schema,
            parameter_schema,
        })
    }

    async fn do_action_close_prepared_statement(
        &self,
        query: ActionClosePreparedStatementRequest,
        request: Request<Action>,
    ) -> Result<(), Status> {
        let state = self.session(&request)?;
        let id = handle(&query.prepared_statement_handle)?;
        if state.close_prepared(id) {
            Ok(())
        } else {
            Err(not_found("prepared statement"))
        }
    }

    async fn do_put_prepared_statement_query(
        &self,
        query: CommandPreparedStatementQuery,
        request: Request<PeekableFlightDataStream>,
    ) -> Result<DoPutPreparedStatementResult, Status> {
        let state = self.session(&request)?;
        let id = handle(&query.prepared_statement_handle)?;
        let (prepared, _) = state
            .prepared(id)
            .ok_or_else(|| not_found("prepared statement"))?;
        let expected = prepared.parameter_types().len();
        let mut rows = parameter_rows(request, expected).await?;
        if rows.len() != 1 {
            return Err(Status::invalid_argument(format!(
                "a query takes exactly one row of parameter values, but {} were given",
                rows.len()
            )));
        }
        let values = rows.remove(0);
        if !state.bind(id, values) {
            return Err(not_found("prepared statement"));
        }
        Ok(DoPutPreparedStatementResult {
            prepared_statement_handle: Some(query.prepared_statement_handle),
        })
    }

    async fn get_flight_info_prepared_statement(
        &self,
        query: CommandPreparedStatementQuery,
        request: Request<FlightDescriptor>,
    ) -> Result<Response<FlightInfo>, Status> {
        let state = self.session(&request)?;
        let id = handle(&query.prepared_statement_handle)?;
        let (prepared, bound) = state
            .prepared(id)
            .ok_or_else(|| not_found("prepared statement"))?;
        let params = match bound {
            Some(values) => values,
            None if prepared.parameter_types().is_empty() => vec![],
            None => {
                return Err(Status::invalid_argument(
                    "the prepared statement has parameters, but no parameter values were bound",
                ));
            }
        };
        let info = self
            .flight_info(&state, prepared, params, request.into_inner())
            .await?;
        Ok(Response::new(info))
    }

    async fn do_put_prepared_statement_update(
        &self,
        query: CommandPreparedStatementUpdate,
        request: Request<PeekableFlightDataStream>,
    ) -> Result<i64, Status> {
        let state = self.session(&request)?;
        let id = handle(&query.prepared_statement_handle)?;
        let (prepared, _) = state
            .prepared(id)
            .ok_or_else(|| not_found("prepared statement"))?;
        rejects_rows(&prepared)?;
        let expected = prepared.parameter_types().len();
        let rows = parameter_rows(request, expected).await?;
        if expected == 0 && rows.is_empty() {
            return self.update(&state, &prepared, &[]).await;
        }
        if rows.is_empty() {
            return Err(Status::invalid_argument(
                "the prepared statement has parameters, but no parameter values were given",
            ));
        }
        let mut total = 0i64;
        for values in rows {
            total = total.saturating_add(self.update(&state, &prepared, &values).await?);
        }
        Ok(total)
    }

    // Server information (spec "Server information").

    async fn get_flight_info_sql_info(
        &self,
        query: CommandGetSqlInfo,
        request: Request<FlightDescriptor>,
    ) -> Result<Response<FlightInfo>, Status> {
        self.session(&request)?;
        let info = sql_info()?;
        let schema = query.clone().into_builder(info).schema();
        let endpoint =
            FlightEndpoint::new().with_ticket(Ticket::new(query.as_any().encode_to_vec()));
        let flight_info = FlightInfo::new()
            .try_with_schema(&schema)
            .map_err(|e| Status::internal(format!("cannot encode a schema: {e}")))?
            .with_endpoint(endpoint)
            .with_descriptor(request.into_inner());
        Ok(Response::new(flight_info))
    }

    async fn do_get_sql_info(
        &self,
        query: CommandGetSqlInfo,
        request: Request<Ticket>,
    ) -> Result<Response<DoGetStream>, Status> {
        self.session(&request)?;
        let info = sql_info()?;
        let builder = query.into_builder(info);
        let schema = builder.schema();
        let batch = builder
            .build()
            .map_err(|e| Status::internal(format!("cannot build server information: {e}")))?;
        Ok(Response::new(encode(schema, stream::iter([Ok(batch)]))))
    }

    // Sessions: CloseSession is a plain Flight action (design D4).

    async fn do_action_fallback(
        &self,
        request: Request<Action>,
    ) -> Result<Response<<Self as FlightService>::DoActionStream>, Status> {
        let kind = request.get_ref().r#type.clone();
        if kind == CLOSE_SESSION {
            CloseSessionRequest::decode(&*request.get_ref().body).map_err(|e| {
                Status::invalid_argument(format!("cannot read CloseSessionRequest: {e}"))
            })?;
            self.sessions.close(request.metadata())?;
            let body = CloseSessionResult::closed().encode_to_vec();
            let output = stream::iter([Ok(arrow_flight::Result { body: body.into() })]);
            return Ok(Response::new(Box::pin(output)));
        }
        self.session(&request)?;
        Err(unsupported(&kind))
    }

    async fn do_put_fallback(
        &self,
        request: Request<PeekableFlightDataStream>,
        message: Any,
    ) -> Result<Response<<Self as FlightService>::DoPutStream>, Status> {
        self.session(&request)?;
        Err(unsupported(&message.type_url))
    }

    // Catalog metadata (spec "Catalog metadata", "Type information", "Keys";
    // flight-sql-metadata-ingest design D2, D3). The ticket is the command.

    async fn get_flight_info_catalogs(
        &self,
        query: CommandGetCatalogs,
        request: Request<FlightDescriptor>,
    ) -> Result<Response<FlightInfo>, Status> {
        self.session(&request)?;
        let schema = query.into_builder().schema();
        metadata_info(&query, &schema, request.into_inner())
    }

    async fn do_get_catalogs(
        &self,
        query: CommandGetCatalogs,
        request: Request<Ticket>,
    ) -> Result<Response<DoGetStream>, Status> {
        self.session(&request)?;
        reply(metadata::catalogs(query)?)
    }

    async fn get_flight_info_schemas(
        &self,
        query: CommandGetDbSchemas,
        request: Request<FlightDescriptor>,
    ) -> Result<Response<FlightInfo>, Status> {
        self.session(&request)?;
        let schema = metadata::schemas_builder(&query).schema();
        metadata_info(&query, &schema, request.into_inner())
    }

    async fn do_get_schemas(
        &self,
        query: CommandGetDbSchemas,
        request: Request<Ticket>,
    ) -> Result<Response<DoGetStream>, Status> {
        let state = self.session(&request)?;
        reply(metadata::schemas(&state.session, &query)?)
    }

    async fn get_flight_info_tables(
        &self,
        query: CommandGetTables,
        request: Request<FlightDescriptor>,
    ) -> Result<Response<FlightInfo>, Status> {
        self.session(&request)?;
        let schema = metadata::tables_builder(&query).schema();
        metadata_info(&query, &schema, request.into_inner())
    }

    async fn do_get_tables(
        &self,
        query: CommandGetTables,
        request: Request<Ticket>,
    ) -> Result<Response<DoGetStream>, Status> {
        let state = self.session(&request)?;
        reply(metadata::tables(&state.session, &query).await?)
    }

    async fn get_flight_info_table_types(
        &self,
        query: CommandGetTableTypes,
        request: Request<FlightDescriptor>,
    ) -> Result<Response<FlightInfo>, Status> {
        self.session(&request)?;
        let schema = metadata::table_types_builder().schema();
        metadata_info(&query, &schema, request.into_inner())
    }

    async fn do_get_table_types(
        &self,
        _query: CommandGetTableTypes,
        request: Request<Ticket>,
    ) -> Result<Response<DoGetStream>, Status> {
        self.session(&request)?;
        reply(metadata::table_types()?)
    }

    async fn get_flight_info_xdbc_type_info(
        &self,
        query: CommandGetXdbcTypeInfo,
        request: Request<FlightDescriptor>,
    ) -> Result<Response<FlightInfo>, Status> {
        self.session(&request)?;
        let schema = query.into_builder(metadata::xdbc_types()?).schema();
        metadata_info(&query, &schema, request.into_inner())
    }

    async fn do_get_xdbc_type_info(
        &self,
        query: CommandGetXdbcTypeInfo,
        request: Request<Ticket>,
    ) -> Result<Response<DoGetStream>, Status> {
        self.session(&request)?;
        reply(metadata::xdbc_type_info(query)?)
    }

    async fn get_flight_info_primary_keys(
        &self,
        query: CommandGetPrimaryKeys,
        request: Request<FlightDescriptor>,
    ) -> Result<Response<FlightInfo>, Status> {
        self.session(&request)?;
        metadata_info(&query, &metadata::PRIMARY_KEYS_SCHEMA, request.into_inner())
    }

    async fn do_get_primary_keys(
        &self,
        query: CommandGetPrimaryKeys,
        request: Request<Ticket>,
    ) -> Result<Response<DoGetStream>, Status> {
        let state = self.session(&request)?;
        reply(metadata::primary_keys(&state.session, &query).await?)
    }

    async fn get_flight_info_exported_keys(
        &self,
        query: CommandGetExportedKeys,
        request: Request<FlightDescriptor>,
    ) -> Result<Response<FlightInfo>, Status> {
        self.session(&request)?;
        metadata_info(&query, &metadata::FOREIGN_KEYS_SCHEMA, request.into_inner())
    }

    async fn do_get_exported_keys(
        &self,
        _query: CommandGetExportedKeys,
        request: Request<Ticket>,
    ) -> Result<Response<DoGetStream>, Status> {
        self.session(&request)?;
        reply(metadata::no_foreign_keys())
    }

    async fn get_flight_info_imported_keys(
        &self,
        query: CommandGetImportedKeys,
        request: Request<FlightDescriptor>,
    ) -> Result<Response<FlightInfo>, Status> {
        self.session(&request)?;
        metadata_info(&query, &metadata::FOREIGN_KEYS_SCHEMA, request.into_inner())
    }

    async fn do_get_imported_keys(
        &self,
        _query: CommandGetImportedKeys,
        request: Request<Ticket>,
    ) -> Result<Response<DoGetStream>, Status> {
        self.session(&request)?;
        reply(metadata::no_foreign_keys())
    }

    async fn get_flight_info_cross_reference(
        &self,
        query: CommandGetCrossReference,
        request: Request<FlightDescriptor>,
    ) -> Result<Response<FlightInfo>, Status> {
        self.session(&request)?;
        metadata_info(&query, &metadata::FOREIGN_KEYS_SCHEMA, request.into_inner())
    }

    async fn do_get_cross_reference(
        &self,
        _query: CommandGetCrossReference,
        request: Request<Ticket>,
    ) -> Result<Response<DoGetStream>, Status> {
        self.session(&request)?;
        reply(metadata::no_foreign_keys())
    }

    // Unsupported calls (spec "Unsupported commands", design D10).

    async fn get_flight_info_substrait_plan(
        &self,
        _query: CommandStatementSubstraitPlan,
        request: Request<FlightDescriptor>,
    ) -> Result<Response<FlightInfo>, Status> {
        self.session(&request)?;
        Err(unsupported("Substrait plans"))
    }

    async fn do_put_substrait_plan(
        &self,
        _query: CommandStatementSubstraitPlan,
        request: Request<PeekableFlightDataStream>,
    ) -> Result<i64, Status> {
        self.session(&request)?;
        Err(unsupported("Substrait plans"))
    }

    async fn do_action_create_prepared_substrait_plan(
        &self,
        _query: ActionCreatePreparedSubstraitPlanRequest,
        request: Request<Action>,
    ) -> Result<ActionCreatePreparedStatementResult, Status> {
        self.session(&request)?;
        Err(unsupported("Substrait plans"))
    }

    // Bulk ingest (spec "Bulk ingest"; flight-sql-metadata-ingest design D7).

    async fn do_put_statement_ingest(
        &self,
        command: CommandStatementIngest,
        request: Request<PeekableFlightDataStream>,
    ) -> Result<i64, Status> {
        let state = self.session(&request)?;
        crate::ingest::ingest(&state.session, command, request).await
    }

    // Unsupported calls, continued.

    async fn do_action_begin_transaction(
        &self,
        _query: ActionBeginTransactionRequest,
        request: Request<Action>,
    ) -> Result<ActionBeginTransactionResult, Status> {
        self.session(&request)?;
        Err(unsupported("BeginTransaction"))
    }

    async fn do_action_end_transaction(
        &self,
        _query: ActionEndTransactionRequest,
        request: Request<Action>,
    ) -> Result<(), Status> {
        self.session(&request)?;
        Err(unsupported("EndTransaction"))
    }

    async fn do_action_begin_savepoint(
        &self,
        _query: ActionBeginSavepointRequest,
        request: Request<Action>,
    ) -> Result<ActionBeginSavepointResult, Status> {
        self.session(&request)?;
        Err(unsupported("BeginSavepoint"))
    }

    async fn do_action_end_savepoint(
        &self,
        _query: ActionEndSavepointRequest,
        request: Request<Action>,
    ) -> Result<(), Status> {
        self.session(&request)?;
        Err(unsupported("EndSavepoint"))
    }

    async fn do_action_cancel_query(
        &self,
        _query: ActionCancelQueryRequest,
        request: Request<Action>,
    ) -> Result<ActionCancelQueryResult, Status> {
        self.session(&request)?;
        Err(unsupported("CancelQuery"))
    }

    async fn register_sql_info(&self, _id: i32, _result: &SqlInfo) {}
}
