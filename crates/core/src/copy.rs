//! `COPY <table | (query)> TO '<path>' [[WITH] (options)]` (data-export spec,
//! export-copy design). scratchdb parses the statement and checks the target
//! itself, then runs DataFusion's copy plan into a temporary file that is
//! renamed onto the target, so a failing `COPY` leaves nothing behind.

use std::collections::HashMap;
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::sync::atomic::{AtomicU64, Ordering};

use datafusion::common::config::{CsvOptions, JsonOptions};
use datafusion::datasource::file_format::csv::CsvFormatFactory;
use datafusion::datasource::file_format::format_as_file_type;
use datafusion::datasource::file_format::json::JsonFormatFactory;
use datafusion::datasource::file_format::parquet::ParquetFormatFactory;
use datafusion::logical_expr::{LogicalPlan, LogicalPlanBuilder};
use datafusion::sql::sqlparser::tokenizer::Token;

use crate::error::{Error, ErrorCategory, Result};
use crate::session::{QueryResult, Session};
use crate::sql::tokenize;

const SUPPORTED_OPTIONS: &str = "FORMAT, OVERWRITE, HEADER, DELIMITER";

fn syntax(message: impl Into<String>) -> Error {
    Error::new(ErrorCategory::Syntax, message)
}

fn binding(message: impl Into<String>) -> Error {
    Error::new(ErrorCategory::Binding, message)
}

fn io(message: impl Into<String>) -> Error {
    Error::new(ErrorCategory::Io, message)
}

/// What to copy.
#[derive(Debug, Clone, PartialEq, Eq)]
enum Source {
    /// A table or view name as written (quotes kept).
    Table(String),
    /// The text of the parenthesized query, without the parentheses.
    Query(String),
}

/// One option as written: upper-cased name and optional value token.
#[derive(Debug, Clone, PartialEq)]
struct RawOption {
    name: String,
    value: Option<Token>,
}

#[derive(Debug, Clone, PartialEq)]
struct CopyStatement {
    source: Source,
    target: String,
    options: Vec<RawOption>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Format {
    Parquet,
    Csv,
    Json,
}

impl Format {
    fn parse(name: &str) -> Option<Self> {
        match name.to_ascii_lowercase().as_str() {
            "parquet" => Some(Self::Parquet),
            "csv" => Some(Self::Csv),
            "json" => Some(Self::Json),
            _ => None,
        }
    }

    fn from_extension(ext: &str) -> Option<Self> {
        match ext.to_ascii_lowercase().as_str() {
            "parquet" => Some(Self::Parquet),
            "csv" => Some(Self::Csv),
            "json" | "jsonl" | "ndjson" => Some(Self::Json),
            _ => None,
        }
    }

    fn name(self) -> &'static str {
        match self {
            Self::Parquet => "parquet",
            Self::Csv => "csv",
            Self::Json => "json",
        }
    }
}

/// Validated options.
#[derive(Debug, Clone, PartialEq)]
struct Options {
    format: Option<Format>,
    overwrite: bool,
    header: Option<bool>,
    delimiter: Option<u8>,
}

/// Whether `statement` is a `COPY` statement scratchdb handles.
pub(crate) fn is_copy(tokens: &[Token]) -> bool {
    tokens.first().is_some_and(|t| is_word(t, "COPY"))
}

/// Execute a `COPY` statement.
pub(crate) async fn execute(session: &Session, sql: &str) -> Result<QueryResult> {
    let statement = parse(sql)?;
    let options = validate_options(&statement.options)?;
    if statement.target.ends_with('/') || statement.target.ends_with(std::path::MAIN_SEPARATOR) {
        return Err(binding(format!(
            "COPY writes a single file, not a directory: '{}'",
            statement.target
        )));
    }
    let target = PathBuf::from(&statement.target);
    let format = resolve_format(&statement.target, options.format)?;
    check_csv_options(format, &options)?;
    check_target(&target, options.overwrite)?;

    let query = match &statement.source {
        Source::Table(name) => format!("SELECT * FROM {name}"),
        Source::Query(q) => q.clone(),
    };
    let input = session.plan(&query).await?;
    if matches!(
        input,
        LogicalPlan::Ddl(_)
            | LogicalPlan::Dml(_)
            | LogicalPlan::Copy(_)
            | LogicalPlan::Statement(_)
    ) {
        return Err(binding("the source of COPY must be a query or a table"));
    }

    let temp = temp_path(&target, format)?;
    let result = write(session, input, &temp, format, &options).await;
    let result = result.and_then(|r| {
        if !options.overwrite && target.exists() {
            return Err(io(format!("'{}' already exists", target.display())));
        }
        std::fs::rename(&temp, &target)
            .map_err(|e| io(format!("cannot write '{}': {e}", target.display())))?;
        Ok(r)
    });
    if result.is_err() {
        let _ = std::fs::remove_file(&temp);
    }
    result
}

async fn write(
    session: &Session,
    input: LogicalPlan,
    temp: &Path,
    format: Format,
    options: &Options,
) -> Result<QueryResult> {
    let file_type = match format {
        Format::Parquet => format_as_file_type(Arc::new(ParquetFormatFactory::new())),
        Format::Csv => {
            let csv = CsvOptions {
                has_header: Some(options.header.unwrap_or(true)),
                delimiter: options.delimiter.unwrap_or(b','),
                ..CsvOptions::default()
            };
            format_as_file_type(Arc::new(CsvFormatFactory::new_with_options(csv)))
        }
        Format::Json => format_as_file_type(Arc::new(JsonFormatFactory::new_with_options(
            JsonOptions::default(),
        ))),
    };
    let sink_options = HashMap::from([("single_file_output".to_string(), "true".to_string())]);
    let plan = LogicalPlanBuilder::copy_to(
        input,
        temp.to_string_lossy().into_owned(),
        file_type,
        sink_options,
        vec![],
    )?
    .build()?;
    session.run_plan(plan).await
}

/// A hidden file next to the target, unique within this process.
fn temp_path(target: &Path, format: Format) -> Result<PathBuf> {
    static COUNTER: AtomicU64 = AtomicU64::new(0);
    let target = std::path::absolute(target)
        .map_err(|e| io(format!("cannot resolve '{}': {e}", target.display())))?;
    let name = target
        .file_name()
        .map(|n| n.to_string_lossy().into_owned())
        .unwrap_or_default();
    let n = COUNTER.fetch_add(1, Ordering::Relaxed);
    let temp = format!(
        ".{name}.scratchdb-{}-{n}.{}",
        std::process::id(),
        format.name()
    );
    Ok(target.with_file_name(temp))
}

fn resolve_format(target: &str, format: Option<Format>) -> Result<Format> {
    let ext = Path::new(target)
        .extension()
        .map(|e| e.to_string_lossy().into_owned());
    let by_ext = ext.as_deref().and_then(Format::from_extension);
    match (format, by_ext) {
        (Some(f), Some(e)) if f != e => Err(binding(format!(
            "FORMAT {} contradicts the extension '.{}' of '{target}'",
            f.name(),
            ext.unwrap_or_default()
        ))),
        (Some(f), _) | (None, Some(f)) => Ok(f),
        (None, None) => Err(binding(format!(
            "cannot tell the file format of '{target}' from its extension; \
             use .parquet, .csv or .json, or give the FORMAT option"
        ))),
    }
}

fn check_csv_options(format: Format, options: &Options) -> Result<()> {
    if format == Format::Csv {
        return Ok(());
    }
    for (name, given) in [
        ("HEADER", options.header.is_some()),
        ("DELIMITER", options.delimiter.is_some()),
    ] {
        if given {
            return Err(binding(format!(
                "COPY option {name} applies to CSV only, not {}",
                format.name()
            )));
        }
    }
    Ok(())
}

fn check_target(target: &Path, overwrite: bool) -> Result<()> {
    let parent = match target.parent() {
        Some(p) if !p.as_os_str().is_empty() => p,
        _ => Path::new("."),
    };
    if !parent.is_dir() {
        return Err(io(format!(
            "directory '{}' does not exist",
            parent.display()
        )));
    }
    if target.is_dir() {
        return Err(io(format!(
            "'{}' is a directory; COPY writes a single file",
            target.display()
        )));
    }
    if target.exists() && !overwrite {
        return Err(io(format!(
            "'{}' already exists; add OVERWRITE to replace it",
            target.display()
        )));
    }
    Ok(())
}

fn validate_options(raw: &[RawOption]) -> Result<Options> {
    let mut options = Options {
        format: None,
        overwrite: false,
        header: None,
        delimiter: None,
    };
    let mut seen: Vec<&str> = Vec::new();
    for opt in raw {
        if seen.contains(&opt.name.as_str()) {
            return Err(binding(format!(
                "COPY option {} is given more than once",
                opt.name
            )));
        }
        seen.push(&opt.name);
        match opt.name.as_str() {
            "FORMAT" => {
                let value = match &opt.value {
                    Some(Token::Word(w)) => w.value.clone(),
                    Some(Token::SingleQuotedString(s)) => s.clone(),
                    Some(other) => {
                        return Err(binding(format!(
                            "invalid value {other} for COPY option FORMAT"
                        )));
                    }
                    None => return Err(binding("COPY option FORMAT needs a value")),
                };
                options.format = Some(Format::parse(&value).ok_or_else(|| {
                    binding(format!(
                        "unknown COPY format '{value}'; supported formats: parquet, csv, json"
                    ))
                })?);
            }
            "OVERWRITE" => options.overwrite = boolean(opt)?,
            "HEADER" => options.header = Some(boolean(opt)?),
            "DELIMITER" => {
                let delimiter = match &opt.value {
                    Some(Token::SingleQuotedString(s)) if s.len() == 1 && s.is_ascii() => {
                        s.as_bytes()[0]
                    }
                    _ => {
                        return Err(binding(
                            "COPY option DELIMITER needs a single ASCII character in quotes, e.g. DELIMITER ';'",
                        ));
                    }
                };
                options.delimiter = Some(delimiter);
            }
            other => {
                return Err(binding(format!(
                    "unknown COPY option {other}; supported options: {SUPPORTED_OPTIONS}"
                )));
            }
        }
    }
    Ok(options)
}

fn boolean(opt: &RawOption) -> Result<bool> {
    let text = match &opt.value {
        None => return Ok(true),
        Some(Token::Word(w)) => w.value.clone(),
        Some(Token::SingleQuotedString(s)) => s.clone(),
        Some(other) => other.to_string(),
    };
    match text.to_ascii_lowercase().as_str() {
        "true" => Ok(true),
        "false" => Ok(false),
        _ => Err(binding(format!(
            "invalid value '{text}' for COPY option {}: expected true or false",
            opt.name
        ))),
    }
}

fn is_word(token: &Token, word: &str) -> bool {
    matches!(token, Token::Word(w) if w.quote_style.is_none() && w.value.eq_ignore_ascii_case(word))
}

fn describe(token: Option<&Token>) -> String {
    token.map_or_else(|| "end of statement".to_string(), |t| format!("'{t}'"))
}

/// Parse a `COPY` statement. All tokens are kept so the query text keeps its
/// original spelling (result column names are derived from it).
fn parse(sql: &str) -> Result<CopyStatement> {
    let tokens = tokenize(sql)?;
    let sig: Vec<usize> = tokens
        .iter()
        .enumerate()
        .filter(|(_, t)| !matches!(t, Token::Whitespace(_)))
        .map(|(i, _)| i)
        .collect();
    let at = |k: usize| sig.get(k).map(|&i| &tokens[i]);
    let mut k = 1; // after COPY

    let source = if at(k) == Some(&Token::LParen) {
        let mut depth = 0usize;
        let mut close = None;
        for (j, &i) in sig.iter().enumerate().skip(k) {
            match tokens[i] {
                Token::LParen => depth += 1,
                Token::RParen => {
                    depth -= 1;
                    if depth == 0 {
                        close = Some(j);
                        break;
                    }
                }
                _ => {}
            }
        }
        let close = close.ok_or_else(|| syntax("unclosed '(' in COPY source"))?;
        let text: String = tokens[sig[k] + 1..sig[close]]
            .iter()
            .map(ToString::to_string)
            .collect();
        if text.trim().is_empty() {
            return Err(syntax("expected a query between the parentheses of COPY"));
        }
        k = close + 1;
        Source::Query(text.trim().to_string())
    } else {
        let mut name = String::new();
        loop {
            match at(k) {
                Some(t @ Token::Word(_)) if !(name.is_empty() && is_word(t, "TO")) => {
                    name.push_str(&t.to_string());
                    k += 1;
                }
                other => {
                    return Err(syntax(format!(
                        "expected a table name or a parenthesized query after COPY, found {}",
                        describe(other)
                    )));
                }
            }
            if at(k) != Some(&Token::Period) {
                break;
            }
            name.push('.');
            k += 1;
        }
        Source::Table(name)
    };

    if !at(k).is_some_and(|t| is_word(t, "TO")) {
        return Err(syntax(format!(
            "expected TO after the COPY source, found {}",
            describe(at(k))
        )));
    }
    k += 1;
    let target = match at(k) {
        Some(Token::SingleQuotedString(s)) => s.clone(),
        other => {
            return Err(syntax(format!(
                "expected a quoted file path after TO, found {}",
                describe(other)
            )));
        }
    };
    k += 1;

    let mut options = Vec::new();
    if at(k).is_some_and(|t| is_word(t, "WITH")) {
        k += 1;
        if at(k) != Some(&Token::LParen) {
            return Err(syntax(format!(
                "expected '(' after WITH, found {}",
                describe(at(k))
            )));
        }
    }
    if at(k) == Some(&Token::LParen) {
        k += 1;
        loop {
            let name = match at(k) {
                Some(Token::Word(w)) => w.value.to_ascii_uppercase(),
                other => {
                    return Err(syntax(format!(
                        "expected a COPY option name, found {}",
                        describe(other)
                    )));
                }
            };
            k += 1;
            let value = match at(k) {
                Some(Token::Comma | Token::RParen) | None => None,
                Some(t) => {
                    k += 1;
                    Some(t.clone())
                }
            };
            options.push(RawOption { name, value });
            match at(k) {
                Some(Token::Comma) => k += 1,
                Some(Token::RParen) => {
                    k += 1;
                    break;
                }
                other => {
                    return Err(syntax(format!(
                        "expected ',' or ')' in COPY options, found {}",
                        describe(other)
                    )));
                }
            }
        }
    }
    if let Some(t) = at(k) {
        return Err(syntax(format!(
            "unexpected '{t}' after the COPY target; options go in parentheses, e.g. (FORMAT csv, OVERWRITE)"
        )));
    }
    Ok(CopyStatement {
        source,
        target,
        options,
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    fn parsed(sql: &str) -> CopyStatement {
        parse(sql).unwrap_or_else(|e| panic!("{sql}: {e}"))
    }

    fn syntax_error(sql: &str) {
        match parse(sql) {
            Err(e) => assert_eq!(e.category, ErrorCategory::Syntax, "{sql}: {e}"),
            Ok(s) => panic!("{sql}: expected a syntax error, got {s:?}"),
        }
    }

    #[test]
    fn query_source_keeps_original_text() {
        let s = parsed("COPY ( SELECT id + 1, upper(name) FROM t WHERE (a) > 1 ) TO 'x.csv'");
        assert_eq!(
            s.source,
            Source::Query("SELECT id + 1, upper(name) FROM t WHERE (a) > 1".into())
        );
        assert_eq!(s.target, "x.csv");
        assert!(s.options.is_empty());
    }

    #[test]
    fn table_sources() {
        assert_eq!(parsed("COPY t TO 'x'").source, Source::Table("t".into()));
        assert_eq!(
            parsed("copy s.t to 'x'").source,
            Source::Table("s.t".into())
        );
        assert_eq!(
            parsed(r#"COPY "My Schema"."T" TO 'x'"#).source,
            Source::Table(r#""My Schema"."T""#.into())
        );
    }

    #[test]
    fn options_with_and_without_with() {
        let a = parsed("COPY t TO 'x' (format csv, OVERWRITE, header false, DELIMITER ';')");
        let b = parsed("COPY t TO 'x' WITH (format csv, OVERWRITE, header false, DELIMITER ';')");
        assert_eq!(a, b);
        let names: Vec<_> = a.options.iter().map(|o| o.name.as_str()).collect();
        assert_eq!(names, ["FORMAT", "OVERWRITE", "HEADER", "DELIMITER"]);
        assert_eq!(a.options[1].value, None);
    }

    #[test]
    fn syntax_errors() {
        syntax_error("COPY t TO");
        syntax_error("COPY TO 'x'");
        syntax_error("COPY t 'x'");
        syntax_error("COPY () TO 'x'");
        syntax_error("COPY (SELECT 1 TO 'x'");
        syntax_error("COPY t TO 'x' STORED AS CSV");
        syntax_error("COPY t TO 'x' PARTITIONED BY (a)");
        syntax_error("COPY t TO 'x' OPTIONS ('format.has_header' 'false')");
        syntax_error("COPY t TO 'x' (FORMAT csv");
        syntax_error("COPY t TO 'x' (FORMAT csv extra)");
        syntax_error("COPY t TO 'x' ()");
        syntax_error("COPY t TO 'x' WITH FORMAT csv");
        syntax_error("COPY s. TO 'x'");
    }

    fn opts(sql: &str) -> Result<Options> {
        validate_options(&parsed(sql).options)
    }

    fn binding_error(sql: &str, fragment: &str) {
        match opts(sql) {
            Err(e) => {
                assert_eq!(e.category, ErrorCategory::Binding, "{sql}: {e}");
                assert!(e.message.contains(fragment), "{sql}: {e}");
            }
            Ok(o) => panic!("{sql}: expected an error, got {o:?}"),
        }
    }

    #[test]
    fn option_values() {
        let o = opts("COPY t TO 'x' (FORMAT 'JSON', OVERWRITE TRUE, HEADER, DELIMITER '|')")
            .unwrap_or_else(|e| panic!("{e}"));
        assert_eq!(o.format, Some(Format::Json));
        assert!(o.overwrite);
        assert_eq!(o.header, Some(true));
        assert_eq!(o.delimiter, Some(b'|'));
        let o = opts("COPY t TO 'x' (OVERWRITE false)").unwrap_or_else(|e| panic!("{e}"));
        assert!(!o.overwrite);
    }

    #[test]
    fn option_errors() {
        binding_error("COPY t TO 'x' (COMPRESSION zstd)", SUPPORTED_OPTIONS);
        binding_error("COPY t TO 'x' (HEADER, HEADER false)", "HEADER");
        binding_error("COPY t TO 'x' (HEADER maybe)", "maybe");
        binding_error("COPY t TO 'x' (FORMAT xml)", "xml");
        binding_error("COPY t TO 'x' (FORMAT)", "FORMAT");
        binding_error("COPY t TO 'x' (DELIMITER ';;')", "DELIMITER");
        binding_error("COPY t TO 'x' (DELIMITER '')", "DELIMITER");
        binding_error("COPY t TO 'x' (DELIMITER '§')", "DELIMITER");
        binding_error("COPY t TO 'x' (DELIMITER x)", "DELIMITER");
    }

    #[test]
    fn formats() {
        let f = |t: &str, o: Option<Format>| resolve_format(t, o).map_err(|e| e.message);
        assert_eq!(f("a.PARQUET", None), Ok(Format::Parquet));
        assert_eq!(f("a.ndjson", None), Ok(Format::Json));
        assert_eq!(f("a.jsonl", None), Ok(Format::Json));
        assert_eq!(f("a.txt", Some(Format::Csv)), Ok(Format::Csv));
        assert_eq!(f("a.csv", Some(Format::Csv)), Ok(Format::Csv));
        assert!(f("a.csv", Some(Format::Parquet)).is_err_and(|m| m.contains(".csv")));
        assert!(f("noext", None).is_err_and(|m| m.contains("FORMAT")));
        assert!(f("a.txt", None).is_err_and(|m| m.contains("FORMAT")));
    }
}
