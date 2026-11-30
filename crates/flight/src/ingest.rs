//! `DoPut` with `CommandStatementIngest` (flight-sql spec "Bulk ingest";
//! flight-sql-metadata-ingest design D7): protocol checks and stream decoding
//! here, the load itself in `Session::ingest`.

use arrow_flight::decode::{DecodedPayload, FlightDataDecoder};
use arrow_flight::error::FlightError;
use arrow_flight::sql::server::PeekableFlightDataStream;
use arrow_flight::sql::{CommandStatementIngest, TableExistsOption, TableNotExistOption};
use datafusion::arrow::datatypes::SchemaRef;
use futures::{StreamExt, TryStreamExt, stream};
use scratchdb_core::{CATALOG, Error, ErrorCategory, IfExists, IfMissing, IngestTarget, Session};
use tonic::{Request, Status};

use crate::errors::{status, unsupported_because};

fn binding(message: String) -> Status {
    status(&Error::new(ErrorCategory::Binding, message))
}

fn read_error(e: FlightError) -> Error {
    Error::new(
        ErrorCategory::Io,
        format!("cannot read the ingest stream: {e}"),
    )
}

/// The modes chosen by the table definition options.
fn modes(command: &CommandStatementIngest) -> Result<(IfMissing, IfExists), Status> {
    let options = command.table_definition_options.as_ref().ok_or_else(|| {
        Status::invalid_argument("the ingest command has no table definition options")
    })?;
    let if_missing = match TableNotExistOption::try_from(options.if_not_exist) {
        Ok(TableNotExistOption::Create) => IfMissing::Create,
        Ok(TableNotExistOption::Fail) => IfMissing::Fail,
        _ => {
            return Err(Status::invalid_argument(
                "the ingest option for a missing table is unspecified or unknown",
            ));
        }
    };
    let if_exists = match TableExistsOption::try_from(options.if_exists) {
        Ok(TableExistsOption::Fail) => IfExists::Fail,
        Ok(TableExistsOption::Append) => IfExists::Append,
        Ok(TableExistsOption::Replace) => IfExists::Replace,
        _ => {
            return Err(Status::invalid_argument(
                "the ingest option for an existing table is unspecified or unknown",
            ));
        }
    };
    Ok((if_missing, if_exists))
}

/// Run an ingest command in `session`; the number of rows loaded.
pub(crate) async fn ingest(
    session: &Session,
    command: CommandStatementIngest,
    request: Request<PeekableFlightDataStream>,
) -> Result<i64, Status> {
    let (if_missing, if_exists) = modes(&command)?;
    if let Some(catalog) = command.catalog.as_deref()
        && !catalog.is_empty()
        && catalog != CATALOG
    {
        return Err(binding(format!(
            "catalog '{catalog}' does not exist; the only catalog is '{CATALOG}'"
        )));
    }
    if command.temporary {
        return Err(unsupported_because("temporary tables are not supported"));
    }
    if command.transaction_id.is_some() {
        return Err(unsupported_because("transactions are not supported"));
    }

    // The stream: the schema message first (possibly after a message that
    // carries only the descriptor), then the batches.
    let data = request
        .into_inner()
        .try_filter(|data| futures::future::ready(!data.data_header.is_empty()))
        .map_err(FlightError::from);
    let mut decoder = FlightDataDecoder::new(data);
    let mut schema: Option<SchemaRef> = None;
    let mut first = None;
    while let Some(item) = decoder.next().await {
        match item.map_err(|e| status(&read_error(e)))?.payload {
            DecodedPayload::Schema(s) => {
                schema = Some(s);
                break;
            }
            DecodedPayload::RecordBatch(b) => {
                schema = Some(b.schema());
                first = Some(b);
                break;
            }
            DecodedPayload::None => {}
        }
    }
    let schema =
        schema.ok_or_else(|| Status::invalid_argument("the ingest stream has no schema"))?;
    let rest = decoder.filter_map(|item| {
        futures::future::ready(match item {
            Ok(data) => match data.payload {
                DecodedPayload::RecordBatch(b) => Some(Ok(b)),
                _ => None,
            },
            Err(e) => Some(Err(read_error(e))),
        })
    });
    let batches = stream::iter(first.map(Ok)).chain(rest);

    let target = IngestTarget {
        schema: command.schema.filter(|s| !s.is_empty()),
        table: command.table,
    };
    let rows = session
        .ingest(target, if_missing, if_exists, schema, batches)
        .await
        .map_err(|e| status(&e))?;
    Ok(i64::try_from(rows).unwrap_or(i64::MAX))
}
