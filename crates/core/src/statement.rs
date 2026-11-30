//! Statement classification from leading tokens: what kind of result a
//! statement produces (used for Postgres command tags, pg-wire design D6),
//! and the transaction statements scratchdb accepts as no-ops
//! (query-execution spec "Transaction statements", pg-wire design D9).

use datafusion::sql::sqlparser::tokenizer::Token;

use crate::error::{Error, ErrorCategory, Result};

/// What a statement is, as far as clients need to know before running it.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum StatementKind {
    /// Returns rows: `SELECT`, `WITH`, `VALUES`, `SHOW`, `DESCRIBE`, `EXPLAIN`, `TABLE`.
    Query,
    /// `INSERT`; the result is one `count` row.
    Insert,
    /// `CREATE TABLE ... AS`; the result is one `count` row.
    CreateTableAs,
    /// `COPY ... TO`; the result is one `count` row.
    Copy,
    /// `BEGIN` / `START TRANSACTION`.
    Begin,
    /// `COMMIT` / `END`.
    Commit,
    /// `ROLLBACK`.
    Rollback,
    /// Any other statement, with its leading keywords (e.g. `CREATE TABLE`,
    /// `DROP VIEW`, `SET`).
    Other(String),
}

impl StatementKind {
    /// Classify one statement's SQL text (see [`classify`]).
    pub fn of(sql: &str) -> Result<Self> {
        Ok(classify(&crate::sql::significant_tokens(sql)?))
    }
}

fn word(token: &Token) -> Option<String> {
    match token {
        Token::Word(w) if w.quote_style.is_none() => Some(w.value.to_ascii_uppercase()),
        _ => None,
    }
}

/// Words that may sit between `CREATE`/`DROP` and the object keyword.
const MODIFIERS: &[&str] = &[
    "OR",
    "REPLACE",
    "TEMP",
    "TEMPORARY",
    "EXTERNAL",
    "UNBOUNDED",
    "UNIQUE",
    "RECURSIVE",
    "MATERIALIZED",
];

/// Classify a statement by its significant (non-whitespace) tokens.
pub fn classify(tokens: &[Token]) -> StatementKind {
    let Some(first) = tokens.first() else {
        return StatementKind::Other(String::new());
    };
    if *first == Token::LParen {
        return StatementKind::Query;
    }
    let Some(first) = word(first) else {
        return StatementKind::Other(first.to_string());
    };
    match first.as_str() {
        "SELECT" | "WITH" | "VALUES" | "SHOW" | "DESCRIBE" | "DESC" | "EXPLAIN" | "TABLE" => {
            StatementKind::Query
        }
        "INSERT" => StatementKind::Insert,
        "COPY" => StatementKind::Copy,
        "BEGIN" | "START" => StatementKind::Begin,
        "COMMIT" | "END" => StatementKind::Commit,
        "ROLLBACK" => StatementKind::Rollback,
        "CREATE" | "DROP" => {
            let object = tokens[1..]
                .iter()
                .filter_map(word)
                .find(|w| !MODIFIERS.contains(&w.as_str()));
            let object = match object.as_deref() {
                Some("EXTERNAL") | None => "TABLE".to_string(),
                Some(o) => o.to_string(),
            };
            if first == "CREATE" && object == "TABLE" && has_top_level_as(tokens) {
                StatementKind::CreateTableAs
            } else {
                StatementKind::Other(format!("{first} {object}"))
            }
        }
        _ => StatementKind::Other(first),
    }
}

/// Whether `AS` followed by a query appears outside parentheses
/// (`CREATE TABLE t AS SELECT ...`, but not `STORED AS PARQUET`).
fn has_top_level_as(tokens: &[Token]) -> bool {
    let mut depth = 0usize;
    for (i, token) in tokens.iter().enumerate() {
        match token {
            Token::LParen => depth += 1,
            Token::RParen => depth = depth.saturating_sub(1),
            t if depth == 0 && word(t).as_deref() == Some("AS") => {
                let query_follows = match tokens.get(i + 1) {
                    Some(Token::LParen) => true,
                    Some(next) => matches!(
                        word(next).as_deref(),
                        Some("SELECT" | "WITH" | "VALUES" | "TABLE")
                    ),
                    None => false,
                };
                if query_follows {
                    return true;
                }
            }
            _ => {}
        }
    }
    false
}

/// If the statement is a transaction statement, check that it is one of the
/// accepted plain forms. `Some(Ok(()))`: accepted as a no-op; `Some(Err)`:
/// a transaction statement scratchdb rejects; `None`: not a transaction
/// statement.
pub(crate) fn check_transaction(tokens: &[Token]) -> Option<Result<()>> {
    let words: Vec<Option<String>> = tokens.iter().map(word).collect();
    let first = words.first()?.as_deref()?;
    let rest: Vec<Option<&str>> = words[1..].iter().map(Option::as_deref).collect();
    let plain = |optional: &[&str]| match rest.as_slice() {
        [] => true,
        [Some(w)] => optional.contains(w),
        _ => false,
    };
    let accepted = match first {
        "BEGIN" | "COMMIT" | "END" | "ROLLBACK" => {
            if first == "ROLLBACK" && rest.contains(&Some("SAVEPOINT")) {
                return Some(Err(savepoints()));
            }
            plain(&["TRANSACTION", "WORK"])
        }
        "START" => match rest.as_slice() {
            [Some("TRANSACTION"), ..] => rest.len() == 1,
            _ => return None,
        },
        "SAVEPOINT" | "RELEASE" => return Some(Err(savepoints())),
        _ => return None,
    };
    Some(if accepted {
        Ok(())
    } else {
        Err(Error::new(
            ErrorCategory::Binding,
            "transaction options are not supported: scratchdb has no multi-statement \
             transactions; every statement commits on its own",
        ))
    })
}

fn savepoints() -> Error {
    Error::new(
        ErrorCategory::Binding,
        "savepoints are not supported: scratchdb has no multi-statement transactions; every \
         statement commits on its own",
    )
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::sql::significant_tokens;

    fn kind(sql: &str) -> StatementKind {
        classify(&significant_tokens(sql).unwrap_or_default())
    }

    fn other(tag: &str) -> StatementKind {
        StatementKind::Other(tag.to_string())
    }

    #[test]
    fn classifies_statements() {
        assert_eq!(kind("SELECT 1"), StatementKind::Query);
        assert_eq!(
            kind("with t as (select 1) select * from t"),
            StatementKind::Query
        );
        assert_eq!(kind("(SELECT 1)"), StatementKind::Query);
        assert_eq!(kind("VALUES (1)"), StatementKind::Query);
        assert_eq!(kind("SHOW ALL"), StatementKind::Query);
        assert_eq!(kind("DESCRIBE t"), StatementKind::Query);
        assert_eq!(kind("EXPLAIN SELECT 1"), StatementKind::Query);
        assert_eq!(kind("INSERT INTO t VALUES (1)"), StatementKind::Insert);
        assert_eq!(kind("COPY t TO 'x.csv'"), StatementKind::Copy);
        assert_eq!(kind("CREATE TABLE t (id INTEGER)"), other("CREATE TABLE"));
        assert_eq!(
            kind("CREATE TABLE t AS SELECT 1"),
            StatementKind::CreateTableAs
        );
        assert_eq!(
            kind("CREATE OR REPLACE TABLE t AS (SELECT 1)"),
            StatementKind::CreateTableAs
        );
        assert_eq!(
            kind("CREATE TABLE t (id INTEGER DEFAULT 1)"),
            other("CREATE TABLE")
        );
        assert_eq!(kind("CREATE VIEW v AS SELECT 1"), other("CREATE VIEW"));
        assert_eq!(
            kind("CREATE OR REPLACE VIEW v AS SELECT 1"),
            other("CREATE VIEW")
        );
        assert_eq!(kind("CREATE SCHEMA s"), other("CREATE SCHEMA"));
        assert_eq!(
            kind("CREATE EXTERNAL TABLE t STORED AS PARQUET LOCATION 'x'"),
            other("CREATE TABLE")
        );
        assert_eq!(kind("DROP TABLE IF EXISTS t"), other("DROP TABLE"));
        assert_eq!(kind("drop view v"), other("DROP VIEW"));
        assert_eq!(kind("SET x = 1"), other("SET"));
        assert_eq!(kind("SET GLOBAL memory_limit = '1GiB'"), other("SET"));
        assert_eq!(kind("BEGIN"), StatementKind::Begin);
        assert_eq!(kind("START TRANSACTION"), StatementKind::Begin);
        assert_eq!(kind("COMMIT"), StatementKind::Commit);
        assert_eq!(kind("END"), StatementKind::Commit);
        assert_eq!(kind("ROLLBACK"), StatementKind::Rollback);
    }

    fn tx(sql: &str) -> Option<bool> {
        check_transaction(&significant_tokens(sql).unwrap_or_default()).map(|r| r.is_ok())
    }

    #[test]
    fn transaction_statements() {
        for ok in [
            "BEGIN",
            "begin work",
            "BEGIN TRANSACTION",
            "START TRANSACTION",
            "COMMIT",
            "COMMIT WORK",
            "END",
            "END TRANSACTION",
            "ROLLBACK",
            "ROLLBACK TRANSACTION",
        ] {
            assert_eq!(tx(ok), Some(true), "{ok}");
        }
        for rejected in [
            "BEGIN ISOLATION LEVEL SERIALIZABLE",
            "START TRANSACTION READ ONLY",
            "SAVEPOINT s",
            "RELEASE SAVEPOINT s",
            "ROLLBACK TO SAVEPOINT s",
            "ROLLBACK TO s",
            "COMMIT AND CHAIN",
        ] {
            assert_eq!(tx(rejected), Some(false), "{rejected}");
        }
        for not_tx in ["SELECT 1", "START", "\"BEGIN\""] {
            assert_eq!(tx(not_tx), None, "{not_tx}");
        }
    }
}
