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

/// Number `?` placeholders as `$1`, `$2`, ... from left to right (flight-sql
/// spec "Prepared statements": ADBC and JDBC clients write `?`). `?` inside
/// strings, quoted identifiers and comments is left alone. Text without `?`
/// placeholders is returned unchanged; mixing `?` and `$n` fails with
/// `syntax`.
pub fn number_placeholders(sql: &str) -> Result<String> {
    let tokens = Tokenizer::new(&GenericDialect {}, sql)
        .tokenize_with_location()
        .map_err(|e| Error::new(ErrorCategory::Syntax, e.to_string()))?;
    let questions: Vec<_> = tokens
        .iter()
        .filter(|t| matches!(&t.token, Token::Placeholder(p) if p == "?"))
        .map(|t| t.span.start)
        .collect();
    if questions.is_empty() {
        return Ok(sql.to_string());
    }
    if tokens
        .iter()
        .any(|t| matches!(&t.token, Token::Placeholder(p) if p.starts_with('$')))
    {
        return Err(Error::new(
            ErrorCategory::Syntax,
            "a statement cannot mix ? and $n parameters",
        ));
    }
    // Byte offsets of the `?` characters (locations are 1-based line and
    // character column).
    let lines: Vec<(usize, &str)> = sql
        .split_inclusive('\n')
        .scan(0, |offset, line| {
            let start = *offset;
            *offset += line.len();
            Some((start, line))
        })
        .collect();
    let mut offsets = Vec::new();
    for location in questions {
        let offset = usize::try_from(location.line)
            .ok()
            .and_then(|l| lines.get(l.checked_sub(1)?))
            .and_then(|(start, line)| {
                let column = usize::try_from(location.column).ok()?.checked_sub(1)?;
                line.char_indices().nth(column).map(|(i, _)| start + i)
            })
            .filter(|&i| sql.as_bytes().get(i) == Some(&b'?'))
            .ok_or_else(|| Error::new(ErrorCategory::Internal, "cannot locate a ? parameter"))?;
        offsets.push(offset);
    }
    let mut out = String::with_capacity(sql.len() + offsets.len() * 2);
    let mut rest = 0;
    for (n, offset) in offsets.into_iter().enumerate() {
        out.push_str(&sql[rest..offset]);
        out.push_str(&format!("${}", n + 1));
        rest = offset + 1;
    }
    out.push_str(&sql[rest..]);
    Ok(out)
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
    #[test]
    fn question_marks_become_numbered_parameters() {
        let numbered =
            |sql: &str| super::number_placeholders(sql).unwrap_or_else(|e| panic!("{e}"));
        assert_eq!(
            numbered("SELECT * FROM p WHERE id = ? AND name = ?"),
            "SELECT * FROM p WHERE id = $1 AND name = $2"
        );
        assert_eq!(
            numbered("SELECT 'ä?', \"?\" FROM t -- ?\nWHERE x = ?"),
            "SELECT 'ä?', \"?\" FROM t -- ?\nWHERE x = $1"
        );
        assert_eq!(numbered("SELECT ?,\n  ü, ?"), "SELECT $1,\n  ü, $2");
        let unchanged = "SELECT $1,  'it''s'";
        assert_eq!(numbered(unchanged), unchanged);
        match super::number_placeholders("SELECT ? + $1") {
            Err(e) => assert_eq!(e.category, super::ErrorCategory::Syntax),
            Ok(sql) => panic!("accepted {sql}"),
        }
    }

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
