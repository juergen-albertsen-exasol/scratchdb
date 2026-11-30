//! Global settings and the statements scratchdb handles itself around them
//! (sql-admin spec "Global settings", memory-management spec; memory-limit
//! design D2): `SET GLOBAL`, `SET memory_limit`, `SHOW memory_limit`,
//! `SHOW ALL`, DataFusion's `datafusion.runtime.memory_limit`, and the
//! read-only bootstrap settings `pg_port` and `flight_port`.

use std::sync::Arc;

use datafusion::arrow::array::{Array, ArrayRef, StringArray};
use datafusion::arrow::compute::cast;
use datafusion::arrow::datatypes::{DataType, Field, Schema};
use datafusion::arrow::record_batch::RecordBatch;
use datafusion::sql::sqlparser::tokenizer::Token;

use crate::client_settings;
use crate::error::{Error, ErrorCategory, Result};
use crate::memory::{MEMORY_LIMIT, format_size, parse_size};
use crate::session::{QueryResult, Session};

/// DataFusion's per-session memory limit, which would replace the shared pool.
const DATAFUSION_MEMORY_LIMIT: &str = "datafusion.runtime.memory_limit";

/// Read-only bootstrap settings: the listener ports (sql-admin spec
/// "Bootstrap settings").
const PG_PORT: &str = "pg_port";
const FLIGHT_PORT: &str = "flight_port";
const BOOTSTRAP: [&str; 2] = [FLIGHT_PORT, PG_PORT];

/// The bootstrap setting `name` stands for, if any.
fn bootstrap_setting(name: &str) -> Option<&'static str> {
    BOOTSTRAP
        .into_iter()
        .find(|setting| setting.eq_ignore_ascii_case(name))
}

fn read_only(name: &str) -> Error {
    let protocol = if name == FLIGHT_PORT { "flight" } else { "pg" };
    binding(format!(
        "{name} is a read-only setting fixed at startup; start scratchdb serve with --listen \
         {protocol}=<port> to change it"
    ))
}

fn bootstrap_value(session: &Session, name: &str) -> Option<String> {
    let bootstrap = session.database().bootstrap();
    let port = if name == FLIGHT_PORT {
        bootstrap.flight_port
    } else {
        bootstrap.pg_port
    };
    port.map(|p| p.to_string())
}

fn is_word(token: &Token, word: &str) -> bool {
    matches!(token, Token::Word(w) if w.quote_style.is_none() && w.value.eq_ignore_ascii_case(word))
}

fn binding(message: String) -> Error {
    Error::new(ErrorCategory::Binding, message)
}

/// A setting name made of words and dots, as DataFusion reads it.
fn name_of(tokens: &[Token]) -> String {
    tokens
        .iter()
        .map(|t| match t {
            Token::Word(w) => w.value.clone(),
            other => other.to_string(),
        })
        .collect()
}

/// Split `<name> (= | TO) <value...>` into name and value tokens.
fn split_assignment(tokens: &[Token]) -> Option<(String, &[Token])> {
    let pos = tokens
        .iter()
        .position(|t| *t == Token::Eq || is_word(t, "TO"))?;
    let name = name_of(&tokens[..pos]);
    (!name.is_empty()).then(|| (name, &tokens[pos + 1..]))
}

/// Handle the statement if it is one of the settings statements scratchdb
/// owns; `None` lets it continue to DataFusion.
pub(crate) async fn intercept(session: &Session, tokens: &[Token]) -> Option<Result<QueryResult>> {
    let (first, rest) = tokens.split_first()?;
    if is_word(first, "SET") {
        return set(session, rest);
    }
    if is_word(first, "SHOW") {
        return show(session, rest).await;
    }
    None
}

fn set(session: &Session, rest: &[Token]) -> Option<Result<QueryResult>> {
    if let Some((global, rest)) = rest.split_first()
        && is_word(global, "GLOBAL")
    {
        return Some(set_global(session, rest));
    }
    let (name, value) = split_assignment(rest)?;
    if let Some(name) = client_settings::canonical(&name) {
        let result = session
            .client_settings()
            .set(name, &value_text(value))
            .map(|()| QueryResult::empty());
        return Some(result);
    }
    if let Some(name) = bootstrap_setting(&name) {
        return Some(Err(read_only(name)));
    }
    if name.eq_ignore_ascii_case(MEMORY_LIMIT) {
        return Some(Err(binding(format!(
            "{MEMORY_LIMIT} is a global setting; change it with SET GLOBAL {MEMORY_LIMIT} = <size>"
        ))));
    }
    if name.eq_ignore_ascii_case(DATAFUSION_MEMORY_LIMIT) {
        return Some(Err(binding(format!(
            "{DATAFUSION_MEMORY_LIMIT} is not supported; scratchdb has one memory limit for all \
             sessions: use SET GLOBAL {MEMORY_LIMIT} = <size>"
        ))));
    }
    None
}

fn set_global(session: &Session, rest: &[Token]) -> Result<QueryResult> {
    let Some((name, value)) = split_assignment(rest) else {
        return Err(Error::new(
            ErrorCategory::Syntax,
            "expected SET GLOBAL <name> = <value>",
        ));
    };
    if let Some(name) = bootstrap_setting(&name) {
        return Err(read_only(name));
    }
    if !name.eq_ignore_ascii_case(MEMORY_LIMIT) {
        return Err(if is_session_setting(session, &name) {
            binding(format!(
                "'{name}' is not a global setting; use SET {name} = <value> to change it for \
                 this session"
            ))
        } else {
            binding(format!("unknown setting '{name}'"))
        });
    }
    let pool = session.database().pool();
    let total = pool.total_memory();
    let bytes = match value {
        [Token::SingleQuotedString(s)] => parse_size(s, &format!("'{s}'"), total)?,
        [Token::Number(n, _)] => parse_size(n, n, total)?,
        other => {
            let display = other
                .iter()
                .map(ToString::to_string)
                .collect::<Vec<_>>()
                .join(" ");
            return Err(Error::new(
                ErrorCategory::Type,
                format!(
                    "invalid {MEMORY_LIMIT} {display}: expected a size such as '4GiB', '512MB' \
                     or '80%'"
                ),
            ));
        }
    };
    pool.set_limit(bytes)?;
    Ok(QueryResult {
        schema: Arc::new(Schema::empty()),
        batches: vec![],
    })
}

/// A setting value as text: a quoted string's contents, or the tokens as
/// written (`3`, `-15`, `on`).
fn value_text(tokens: &[Token]) -> String {
    match tokens {
        [Token::SingleQuotedString(s)] => s.clone(),
        other => other
            .iter()
            .map(|t| match t {
                Token::Word(w) => w.value.clone(),
                t => t.to_string(),
            })
            .collect(),
    }
}

/// Whether `name` is a session setting (DataFusion's or a client setting).
fn is_session_setting(session: &Session, name: &str) -> bool {
    if client_settings::canonical(name).is_some() {
        return true;
    }
    let state = session.context().state();
    state
        .config_options()
        .entries()
        .iter()
        .chain(state.runtime_env().config_entries().iter())
        .any(|e| e.key.eq_ignore_ascii_case(name))
}

async fn show(session: &Session, rest: &[Token]) -> Option<Result<QueryResult>> {
    if let [all] = rest
        && is_word(all, "ALL")
    {
        return Some(show_all(session).await);
    }
    let name = name_of(rest);
    if let Some(name) = client_settings::canonical(&name) {
        let value = session.client_settings().get(name);
        return Some(name_value_rows(vec![(name.to_string(), value)]));
    }
    if let Some(name) = bootstrap_setting(&name) {
        return Some(name_value_rows(vec![(
            name.to_string(),
            bootstrap_value(session, name),
        )]));
    }
    if name.eq_ignore_ascii_case(MEMORY_LIMIT) {
        let value = format_size(session.database().pool().limit());
        return Some(name_value_rows(vec![(
            MEMORY_LIMIT.to_string(),
            Some(value),
        )]));
    }
    if name.eq_ignore_ascii_case(DATAFUSION_MEMORY_LIMIT) {
        return Some(Err(binding(format!(
            "{DATAFUSION_MEMORY_LIMIT} is not supported; use SHOW {MEMORY_LIMIT}"
        ))));
    }
    None
}

/// DataFusion's `SHOW ALL`, without its memory limit and with scratchdb's.
async fn show_all(session: &Session) -> Result<QueryResult> {
    let result = session.run_datafusion("SHOW ALL").await?;
    let mut rows = Vec::new();
    for batch in &result.batches {
        let names = utf8(batch.column(0))?;
        let values = utf8(batch.column(1))?;
        let names = string_array(&names)?;
        let values = string_array(&values)?;
        for i in 0..batch.num_rows() {
            let name = names.value(i).to_string();
            if name == DATAFUSION_MEMORY_LIMIT {
                continue;
            }
            let value = (!values.is_null(i)).then(|| values.value(i).to_string());
            rows.push((name, value));
        }
    }
    rows.push((
        MEMORY_LIMIT.to_string(),
        Some(format_size(session.database().pool().limit())),
    ));
    for name in BOOTSTRAP {
        rows.push((name.to_string(), bootstrap_value(session, name)));
    }
    for name in client_settings::NAMES {
        rows.push((name.to_string(), session.client_settings().get(name)));
    }
    rows.sort_by(|a, b| a.0.cmp(&b.0));
    name_value_rows(rows)
}

fn utf8(array: &ArrayRef) -> Result<ArrayRef> {
    Ok(cast(array, &DataType::Utf8)?)
}

fn string_array(array: &ArrayRef) -> Result<&StringArray> {
    array.as_any().downcast_ref::<StringArray>().ok_or_else(|| {
        Error::new(
            ErrorCategory::Internal,
            "SHOW ALL returned a non-text column",
        )
    })
}

/// A result with columns `name` and `value`, as DataFusion's `SHOW`.
fn name_value_rows(rows: Vec<(String, Option<String>)>) -> Result<QueryResult> {
    let schema = Arc::new(Schema::new(vec![
        Field::new("name", DataType::Utf8, false),
        Field::new("value", DataType::Utf8, true),
    ]));
    let names: StringArray = rows.iter().map(|(n, _)| Some(n.as_str())).collect();
    let values: StringArray = rows.iter().map(|(_, v)| v.as_deref()).collect();
    let batch = RecordBatch::try_new(
        Arc::clone(&schema),
        vec![Arc::new(names) as ArrayRef, Arc::new(values)],
    )?;
    Ok(QueryResult {
        schema,
        batches: vec![batch],
    })
}
