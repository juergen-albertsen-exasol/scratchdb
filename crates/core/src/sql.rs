//! SQL text utilities shared by the session and the CLI: splitting input into
//! statements and deciding whether input is complete.

use datafusion::sql::sqlparser::dialect::GenericDialect;
use datafusion::sql::sqlparser::tokenizer::{Token, Tokenizer};

use crate::error::{Error, ErrorCategory, Result};

pub(crate) fn tokenize(sql: &str) -> Result<Vec<Token>> {
    Tokenizer::new(&GenericDialect {}, sql)
        .tokenize()
        .map_err(|e| Error::new(ErrorCategory::Syntax, e.to_string()))
}

fn is_trivia(token: &Token) -> bool {
    matches!(token, Token::Whitespace(_))
}

/// Split SQL text into statements at top-level `;`. Semicolons inside strings,
/// quoted identifiers and comments do not split. Empty statements are dropped.
/// Returned statements have no trailing `;`.
pub fn split_statements(sql: &str) -> Result<Vec<String>> {
    let tokens = tokenize(sql)?;
    let mut statements = Vec::new();
    let mut current: Vec<&Token> = Vec::new();
    for token in &tokens {
        if *token == Token::SemiColon {
            push_statement(&mut statements, &current);
            current.clear();
        } else {
            current.push(token);
        }
    }
    push_statement(&mut statements, &current);
    Ok(statements)
}

fn push_statement(out: &mut Vec<String>, tokens: &[&Token]) {
    if tokens.iter().all(|t| is_trivia(t)) {
        return;
    }
    let text: String = tokens.iter().map(|t| t.to_string()).collect();
    out.push(text.trim().to_string());
}

/// Whether `sql` forms complete input for an interactive shell: its last
/// meaningful token is `;`. Input that cannot be tokenized because a string or
/// comment is still open is incomplete; other tokenizer errors count as
/// complete so the error is reported.
pub fn is_complete(sql: &str) -> bool {
    match tokenize(sql) {
        Ok(tokens) => tokens
            .iter()
            .rev()
            .find(|t| !is_trivia(t))
            .is_some_and(|t| *t == Token::SemiColon),
        Err(e) => {
            let msg = e.message.to_lowercase();
            !(msg.contains("unterminated") || msg.contains("unexpected eof"))
        }
    }
}

/// Meaningful tokens of a single statement, without whitespace and comments.
pub(crate) fn significant_tokens(sql: &str) -> Result<Vec<Token>> {
    Ok(tokenize(sql)?
        .into_iter()
        .filter(|t| !is_trivia(t))
        .collect())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn splits_on_top_level_semicolons() {
        let s = split_statements("SELECT 1; SELECT ';' ; -- x;\n SELECT 2;").unwrap_or_default();
        assert_eq!(s.len(), 3);
        assert_eq!(s[0], "SELECT 1");
        assert!(s[1].contains("';'"));
        assert!(s[2].ends_with("SELECT 2"));
    }

    #[test]
    fn drops_empty_statements() {
        assert_eq!(split_statements(" ; ;\n").unwrap_or_default().len(), 0);
    }

    #[test]
    fn completeness() {
        assert!(!is_complete("SELECT 1"));
        assert!(is_complete("SELECT 1;"));
        assert!(is_complete("SELECT 1; -- done"));
        assert!(!is_complete("SELECT ';"));
        assert!(!is_complete("SELECT 1 /* ; */"));
    }
}
