//! Test server and client: an in-process Flight SQL server on a free port,
//! and a small client over the raw Flight service that keeps gRPC status
//! codes (arrow-flight's `FlightSqlServiceClient` turns them into strings).

#![allow(dead_code)]

use std::net::{Ipv4Addr, SocketAddr};
use std::sync::Arc;

use arrow_flight::decode::FlightRecordBatchStream;
use arrow_flight::encode::FlightDataEncoderBuilder;
use arrow_flight::error::FlightError;
use arrow_flight::flight_service_client::FlightServiceClient;
use arrow_flight::sql::{
    ActionClosePreparedStatementRequest, ActionCreatePreparedStatementRequest,
    ActionCreatePreparedStatementResult, CommandPreparedStatementQuery,
    CommandPreparedStatementUpdate, CommandStatementIngest, CommandStatementQuery,
    CommandStatementUpdate, DoPutUpdateResult, ProstMessageExt, TableDefinitionOptions,
    TableExistsOption, TableNotExistOption,
};
use arrow_flight::{Action, FlightDescriptor, FlightInfo, HandshakeRequest, IpcMessage, Ticket};
use base64::Engine;
use base64::engine::general_purpose::STANDARD as BASE64;
use datafusion::arrow::array::{Array, ArrayRef, AsArray};
use datafusion::arrow::compute::cast;
use datafusion::arrow::datatypes::{DataType, Schema, SchemaRef};
use datafusion::arrow::record_batch::RecordBatch;
use futures::{StreamExt, TryStreamExt, stream};
use prost::Message;
use scratchdb_core::{Bootstrap, Database};
use tokio::sync::oneshot;
use tonic::transport::Channel;
use tonic::{Code, Request, Status};

pub const PASSWORD: &str = "test-pw";

/// `unwrap` for tests, reporting the caller's line (clippy forbids `unwrap`).
pub trait Must<T> {
    fn must(self) -> T;
}

impl<T, E: std::fmt::Display> Must<T> for Result<T, E> {
    #[track_caller]
    fn must(self) -> T {
        match self {
            Ok(v) => v,
            Err(e) => panic!("{e}"),
        }
    }
}

impl<T> Must<T> for Option<T> {
    #[track_caller]
    fn must(self) -> T {
        match self {
            Some(v) => v,
            None => panic!("expected a value"),
        }
    }
}

/// Assert that `result` failed with `code` and a message containing
/// `fragment`.
#[track_caller]
pub fn assert_status<T: std::fmt::Debug>(result: Result<T, Status>, code: Code, fragment: &str) {
    match result {
        Ok(v) => panic!("expected {code:?}, got {v:?}"),
        Err(s) => {
            assert_eq!(s.code(), code, "{}", s.message());
            assert!(
                s.message().contains(fragment),
                "message {:?} does not contain {fragment:?}",
                s.message()
            );
        }
    }
}

/// A running in-process server; stops when dropped.
pub struct Server {
    pub port: u16,
    pub db: Database,
    stop: Option<oneshot::Sender<()>>,
}

impl Server {
    pub async fn start() -> Self {
        let addr = SocketAddr::from((Ipv4Addr::LOCALHOST, 0));
        let listener = scratchdb_flight::bind(addr).await.must();
        let port = listener.local_addr().must().port();
        let db = Database::with_bootstrap(Bootstrap {
            pg_port: None,
            flight_port: Some(port),
        });
        let (stop, stopped) = oneshot::channel::<()>();
        let served = db.clone();
        tokio::spawn(async move {
            let shutdown = async {
                let _ = stopped.await;
            };
            if let Err(e) = scratchdb_flight::serve(listener, served, PASSWORD, shutdown).await {
                panic!("server failed: {e}");
            }
        });
        Self {
            port,
            db,
            stop: Some(stop),
        }
    }

    /// A client that has not authenticated.
    pub async fn client(&self) -> Client {
        let channel = Channel::from_shared(format!("http://127.0.0.1:{}", self.port))
            .must()
            .connect()
            .await
            .must();
        Client {
            inner: FlightServiceClient::new(channel),
            authorization: None,
        }
    }

    /// A client authenticated as `scratchdb`.
    pub async fn login(&self) -> Client {
        let mut client = self.client().await;
        client.handshake("scratchdb", PASSWORD).await.must();
        client
    }
}

impl Drop for Server {
    fn drop(&mut self) {
        if let Some(stop) = self.stop.take() {
            let _ = stop.send(());
        }
    }
}

/// A Flight SQL client that returns gRPC status codes.
pub struct Client {
    pub inner: FlightServiceClient<Channel>,
    /// Value of the `authorization` header sent with every call.
    pub authorization: Option<String>,
}

fn to_status(e: FlightError) -> Status {
    Status::from(e)
}

impl Client {
    fn request<T>(&self, message: T) -> Request<T> {
        let mut request = Request::new(message);
        if let Some(value) = &self.authorization
            && let Ok(value) = value.parse()
        {
            request.metadata_mut().insert("authorization", value);
        }
        request
    }

    /// Handshake with Basic credentials; on success, later calls carry the
    /// returned bearer header. Returns the header value.
    pub async fn handshake(&mut self, user: &str, password: &str) -> Result<String, Status> {
        let mut request = Request::new(stream::iter([HandshakeRequest::default()]));
        let basic = format!("Basic {}", BASE64.encode(format!("{user}:{password}")));
        request
            .metadata_mut()
            .insert("authorization", basic.parse().must());
        let response = self.inner.handshake(request).await?;
        let bearer = response
            .metadata()
            .get("authorization")
            .and_then(|v| v.to_str().ok())
            .map(str::to_string)
            .ok_or_else(|| Status::internal("no authorization header in the response"))?;
        let _: Vec<_> = response.into_inner().try_collect().await?;
        self.authorization = Some(bearer.clone());
        Ok(bearer)
    }

    pub async fn flight_info(&mut self, cmd: impl ProstMessageExt) -> Result<FlightInfo, Status> {
        let descriptor = FlightDescriptor::new_cmd(cmd.as_any().encode_to_vec());
        let request = self.request(descriptor);
        Ok(self.inner.get_flight_info(request).await?.into_inner())
    }

    /// Redeem the first ticket of `info`, collecting all batches.
    pub async fn fetch(&mut self, info: &FlightInfo) -> Result<Vec<RecordBatch>, Status> {
        let ticket = first_ticket(info)?;
        let (batches, error) = self.do_get(ticket).await?;
        match error {
            Some(e) => Err(e),
            None => Ok(batches),
        }
    }

    /// Redeem `ticket`: the batches received, and the error that ended the
    /// stream, if any.
    pub async fn do_get(
        &mut self,
        ticket: Ticket,
    ) -> Result<(Vec<RecordBatch>, Option<Status>), Status> {
        let request = self.request(ticket);
        let stream = self.inner.do_get(request).await?.into_inner();
        let mut batches =
            FlightRecordBatchStream::new_from_flight_data(stream.map_err(FlightError::from));
        let mut out = Vec::new();
        while let Some(item) = batches.next().await {
            match item {
                Ok(b) => out.push(b),
                Err(e) => return Ok((out, Some(to_status(e)))),
            }
        }
        Ok((out, None))
    }

    pub async fn query(&mut self, sql: &str) -> Result<Vec<RecordBatch>, Status> {
        let info = self
            .flight_info(CommandStatementQuery {
                query: sql.to_string(),
                transaction_id: None,
            })
            .await?;
        self.fetch(&info).await
    }

    pub async fn update(&mut self, sql: &str) -> Result<i64, Status> {
        let cmd = CommandStatementUpdate {
            query: sql.to_string(),
            transaction_id: None,
        };
        self.put(cmd, None).await
    }

    /// `DoPut` with `cmd` and optional parameter batches; the record count
    /// of a `DoPutUpdateResult`, or 0 when the result carries none.
    async fn put(
        &mut self,
        cmd: impl ProstMessageExt,
        batch: Option<RecordBatch>,
    ) -> Result<i64, Status> {
        let descriptor = FlightDescriptor::new_cmd(cmd.as_any().encode_to_vec());
        let data: Vec<_> = match batch {
            Some(batch) => FlightDataEncoderBuilder::new()
                .with_flight_descriptor(Some(descriptor))
                .with_schema(batch.schema())
                .build(stream::iter([Ok(batch)]))
                .try_collect()
                .await
                .map_err(to_status)?,
            None => vec![arrow_flight::FlightData {
                flight_descriptor: Some(descriptor),
                ..Default::default()
            }],
        };
        let request = self.request(stream::iter(data));
        let mut results = self.inner.do_put(request).await?.into_inner();
        let mut count = 0;
        while let Some(result) = results.message().await? {
            if let Ok(update) = DoPutUpdateResult::decode(&*result.app_metadata) {
                count = update.record_count;
            }
        }
        Ok(count)
    }

    /// Run a metadata command: `GetFlightInfo`, then redeem its ticket.
    pub async fn metadata(
        &mut self,
        cmd: impl ProstMessageExt,
    ) -> Result<Vec<RecordBatch>, Status> {
        let info = self.flight_info(cmd).await?;
        self.fetch(&info).await
    }

    /// `DoPut` with an ingest command: the schema message, then `batches`.
    pub async fn ingest(
        &mut self,
        cmd: CommandStatementIngest,
        schema: SchemaRef,
        batches: Vec<RecordBatch>,
    ) -> Result<i64, Status> {
        let descriptor = FlightDescriptor::new_cmd(cmd.as_any().encode_to_vec());
        let data: Vec<_> = FlightDataEncoderBuilder::new()
            .with_flight_descriptor(Some(descriptor))
            .with_schema(schema)
            .build(stream::iter(batches.into_iter().map(Ok)))
            .try_collect()
            .await
            .map_err(to_status)?;
        let request = self.request(stream::iter(data));
        let mut results = self.inner.do_put(request).await?.into_inner();
        let mut count = 0;
        while let Some(result) = results.message().await? {
            if let Ok(update) = DoPutUpdateResult::decode(&*result.app_metadata) {
                count = update.record_count;
            }
        }
        Ok(count)
    }

    pub async fn action(&mut self, kind: &str, body: Vec<u8>) -> Result<Vec<Vec<u8>>, Status> {
        let request = self.request(Action {
            r#type: kind.to_string(),
            body: body.into(),
        });
        let results: Vec<_> = self
            .inner
            .do_action(request)
            .await?
            .into_inner()
            .try_collect()
            .await?;
        Ok(results.into_iter().map(|r| r.body.to_vec()).collect())
    }

    pub async fn prepare(&mut self, sql: &str) -> Result<Prepared, Status> {
        let request = ActionCreatePreparedStatementRequest {
            query: sql.to_string(),
            transaction_id: None,
        };
        let bodies = self
            .action("CreatePreparedStatement", request.as_any().encode_to_vec())
            .await?;
        let body = bodies
            .first()
            .ok_or_else(|| Status::internal("no result"))?;
        let any =
            arrow_flight::sql::Any::decode(&**body).map_err(|e| Status::internal(e.to_string()))?;
        let result: ActionCreatePreparedStatementResult = any
            .unpack()
            .map_err(|e| Status::internal(e.to_string()))?
            .ok_or_else(|| Status::internal("unexpected result"))?;
        let schema = |bytes: &[u8]| -> Result<Schema, Status> {
            if bytes.is_empty() {
                return Ok(Schema::empty());
            }
            Schema::try_from(IpcMessage(bytes.to_vec().into()))
                .map_err(|e| Status::internal(e.to_string()))
        };
        Ok(Prepared {
            handle: result.prepared_statement_handle.to_vec(),
            dataset_schema: schema(&result.dataset_schema)?,
            parameter_schema: schema(&result.parameter_schema)?,
        })
    }

    /// Bind one batch of parameter values to a prepared statement.
    pub async fn bind(&mut self, handle: &[u8], batch: RecordBatch) -> Result<(), Status> {
        let cmd = CommandPreparedStatementQuery {
            prepared_statement_handle: handle.to_vec().into(),
        };
        self.put(cmd, Some(batch)).await.map(|_| ())
    }

    pub async fn execute_prepared(&mut self, handle: &[u8]) -> Result<Vec<RecordBatch>, Status> {
        let cmd = CommandPreparedStatementQuery {
            prepared_statement_handle: handle.to_vec().into(),
        };
        let info = self.flight_info(cmd).await?;
        self.fetch(&info).await
    }

    pub async fn execute_prepared_update(
        &mut self,
        handle: &[u8],
        batch: Option<RecordBatch>,
    ) -> Result<i64, Status> {
        let cmd = CommandPreparedStatementUpdate {
            prepared_statement_handle: handle.to_vec().into(),
        };
        self.put(cmd, batch).await
    }

    pub async fn close_prepared(&mut self, handle: &[u8]) -> Result<(), Status> {
        let request = ActionClosePreparedStatementRequest {
            prepared_statement_handle: handle.to_vec().into(),
        };
        self.action("ClosePreparedStatement", request.as_any().encode_to_vec())
            .await
            .map(|_| ())
    }
}

/// A prepared statement as the server described it.
#[derive(Debug)]
pub struct Prepared {
    pub handle: Vec<u8>,
    pub dataset_schema: Schema,
    pub parameter_schema: Schema,
}

/// An ingest command for `table` in an ADBC mode (`create`, `append`,
/// `replace`, `create_append`).
pub fn ingest_command(table: &str, mode: &str) -> CommandStatementIngest {
    let (missing, exists) = match mode {
        "create" => (TableNotExistOption::Create, TableExistsOption::Fail),
        "append" => (TableNotExistOption::Fail, TableExistsOption::Append),
        "replace" => (TableNotExistOption::Create, TableExistsOption::Replace),
        "create_append" => (TableNotExistOption::Create, TableExistsOption::Append),
        other => panic!("unknown mode {other}"),
    };
    CommandStatementIngest {
        table_definition_options: Some(TableDefinitionOptions {
            if_not_exist: missing as i32,
            if_exists: exists as i32,
        }),
        table: table.to_string(),
        schema: None,
        catalog: None,
        temporary: false,
        transaction_id: None,
        options: Default::default(),
    }
}

pub fn first_ticket(info: &FlightInfo) -> Result<Ticket, Status> {
    info.endpoint
        .first()
        .and_then(|e| e.ticket.clone())
        .ok_or_else(|| Status::internal("no ticket"))
}

/// All values of column `col` as text (`NULL` for nulls), across batches.
pub fn column(batches: &[RecordBatch], col: usize) -> Vec<String> {
    let mut out = Vec::new();
    for batch in batches {
        let array: ArrayRef = cast(batch.column(col), &DataType::Utf8).must();
        let strings = array.as_string::<i32>();
        for i in 0..strings.len() {
            out.push(if strings.is_null(i) {
                "NULL".to_string()
            } else {
                strings.value(i).to_string()
            });
        }
    }
    out
}

pub fn rows(batches: &[RecordBatch]) -> usize {
    batches.iter().map(RecordBatch::num_rows).sum()
}

/// A one-column parameter batch.
pub fn params(columns: Vec<(&str, ArrayRef)>) -> RecordBatch {
    RecordBatch::try_from_iter(columns).must()
}

pub fn arc<A: Array + 'static>(array: A) -> ArrayRef {
    Arc::new(array)
}
