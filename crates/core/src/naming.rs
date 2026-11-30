//! Result column naming (query-execution spec, "Result column names"):
//! unaliased select-list expressions get an alias equal to their SQL text as
//! written, with whitespace runs collapsed and repeated names suffixed.

use std::collections::HashSet;
use std::ops::ControlFlow;

use datafusion::sql::parser::Statement as DFStatement;
use datafusion::sql::sqlparser::ast::{
    Expr, Ident, Query, Select, SelectItem, SetExpr, Spanned, VisitMut, VisitorMut,
};
use datafusion::sql::sqlparser::dialect::GenericDialect;
use datafusion::sql::sqlparser::parser::Parser;
use datafusion::sql::sqlparser::tokenizer::Location;

/// Alias every unaliased, non-identifier select item in `statement`, which was
/// parsed from `sql`. Statements other than plain SQL are left unchanged.
pub(crate) fn name_columns(statement: &mut DFStatement, sql: &str) {
    if let DFStatement::Statement(inner) = statement {
        let mut namer = Namer {
            line_starts: line_starts(sql),
            sql,
        };
        let _ = inner.visit(&mut namer);
    }
}

struct Namer<'a> {
    sql: &'a str,
    /// Byte offset at which each line (1-based index - 1) starts.
    line_starts: Vec<usize>,
}

impl VisitorMut for Namer<'_> {
    type Break = ();

    fn post_visit_query(&mut self, query: &mut Query) -> ControlFlow<()> {
        self.name_set_expr(&mut query.body);
        ControlFlow::Continue(())
    }
}

impl Namer<'_> {
    /// Name the selects of a query body. Nested `SetExpr::Query` bodies are
    /// queries of their own and are visited separately.
    fn name_set_expr(&self, body: &mut SetExpr) {
        match body {
            SetExpr::Select(select) => self.name_select(select),
            SetExpr::SetOperation { left, right, .. } => {
                self.name_set_expr(left);
                self.name_set_expr(right);
            }
            _ => {}
        }
    }

    fn name_select(&self, select: &mut Select) {
        let mut taken: HashSet<String> =
            select.projection.iter().filter_map(existing_name).collect();
        for item in &mut select.projection {
            let SelectItem::UnnamedExpr(expr) = item else {
                continue;
            };
            if is_identifier(expr) {
                continue;
            }
            let base = self.expr_text(expr);
            let mut name = base.clone();
            let mut n = 1;
            while !taken.insert(name.clone()) {
                name = format!("{base}_{n}");
                n += 1;
            }
            let expr = std::mem::replace(
                expr,
                Expr::value(datafusion::sql::sqlparser::ast::Value::Null),
            );
            *item = SelectItem::ExprWithAlias {
                expr,
                alias: Ident::with_quote('"', name),
            };
        }
    }

    /// The expression's text as written, whitespace collapsed. Falls back to
    /// the AST's rendering when no slice of the input re-parses to exactly
    /// this expression.
    fn expr_text(&self, expr: &Expr) -> String {
        let rendered = expr.to_string();
        let span = expr.span();
        if let (Some(start), Some(end)) = (self.offset(span.start), self.offset(span.end)) {
            for stop in candidate_ends(self.sql, end) {
                if let Some(text) = self.sql.get(start..stop)
                    && reparses_to(text, &rendered)
                {
                    return collapse_whitespace(text);
                }
            }
        }
        collapse_whitespace(&rendered)
    }

    fn offset(&self, loc: Location) -> Option<usize> {
        let line_start = *self.line_starts.get((loc.line as usize).checked_sub(1)?)?;
        let column = (loc.column as usize).checked_sub(1)?;
        let line = &self.sql[line_start..];
        let rel = line
            .char_indices()
            .map(|(i, _)| i)
            .chain(std::iter::once(line.len()))
            .nth(column)?;
        Some(line_start + rel)
    }
}

/// Where an expression starting before `end` may end. Spans are exact for
/// most expressions, but for function calls sqlparser's span stops before the
/// closing parenthesis, so also try just after each following `)`.
fn candidate_ends(sql: &str, end: usize) -> Vec<usize> {
    const MAX_PARENS: usize = 32;
    let mut ends = vec![end];
    if let Some(rest) = sql.get(end..) {
        ends.extend(
            rest.match_indices(')')
                .take(MAX_PARENS)
                .map(|(i, _)| end + i + 1),
        );
    }
    ends
}

fn line_starts(sql: &str) -> Vec<usize> {
    std::iter::once(0)
        .chain(sql.match_indices('\n').map(|(i, _)| i + 1))
        .collect()
}

fn reparses_to(text: &str, rendered: &str) -> bool {
    Parser::new(&GenericDialect {})
        .try_with_sql(text)
        .and_then(|mut p| {
            let expr = p.parse_expr()?;
            // Reject slices with trailing tokens.
            p.expect_token(&datafusion::sql::sqlparser::tokenizer::Token::EOF)?;
            Ok(expr)
        })
        .is_ok_and(|e| e.to_string() == rendered)
}

fn collapse_whitespace(text: &str) -> String {
    text.split_whitespace().collect::<Vec<_>>().join(" ")
}

fn is_identifier(expr: &Expr) -> bool {
    matches!(expr, Expr::Identifier(_) | Expr::CompoundIdentifier(_))
}

/// Output name of an item that is not renamed, as DataFusion will name it
/// (unquoted identifiers are lower-cased).
fn existing_name(item: &SelectItem) -> Option<String> {
    let ident = match item {
        SelectItem::ExprWithAlias { alias, .. } => alias,
        SelectItem::UnnamedExpr(Expr::Identifier(ident)) => ident,
        SelectItem::UnnamedExpr(Expr::CompoundIdentifier(parts)) => parts.last()?,
        _ => return None,
    };
    Some(if ident.quote_style.is_some() {
        ident.value.clone()
    } else {
        ident.value.to_lowercase()
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use datafusion::sql::parser::DFParser;

    fn names(sql: &str) -> Vec<String> {
        let mut statements = DFParser::parse_sql(sql).unwrap_or_else(|e| panic!("{e}"));
        let mut statement = statements
            .pop_front()
            .unwrap_or_else(|| panic!("no statement"));
        name_columns(&mut statement, sql);
        let DFStatement::Statement(inner) = statement else {
            panic!("not a SQL statement")
        };
        let datafusion::sql::sqlparser::ast::Statement::Query(query) = *inner else {
            panic!("not a query")
        };
        let SetExpr::Select(select) = *query.body else {
            panic!("not a select")
        };
        select
            .projection
            .iter()
            .map(|item| match item {
                SelectItem::ExprWithAlias { alias, .. } => alias.value.clone(),
                other => other.to_string(),
            })
            .collect()
    }

    #[test]
    fn multi_line_expression() {
        assert_eq!(names("SELECT 1\n   +\n 2"), ["1 + 2"]);
    }

    #[test]
    fn function_call_text_as_written() {
        assert_eq!(
            names("SELECT UPPER(  'a'  ), count( * )"),
            ["UPPER( 'a' )", "count( * )"]
        );
    }

    #[test]
    fn nested_function_calls_keep_closing_parens() {
        assert_eq!(
            names("SELECT upper(lower('A')), coalesce(NULL, abs(-1))"),
            ["upper(lower('A'))", "coalesce(NULL, abs(-1))"]
        );
    }

    #[test]
    fn string_literal_whitespace_is_collapsed_too() {
        // Names are display text; collapsing inside literals is accepted.
        assert_eq!(names("SELECT 'a   b' || 'c'"), ["'a b' || 'c'"]);
    }

    #[test]
    fn keeps_case_as_written() {
        assert_eq!(
            names("SELECT COUNT(*), Upper('x')"),
            ["COUNT(*)", "Upper('x')"]
        );
    }

    #[test]
    fn non_ascii_text() {
        assert_eq!(names("SELECT 'é' || 'ü'"), ["'é' || 'ü'"]);
    }

    #[test]
    fn suffixes_avoid_aliases_and_columns() {
        assert_eq!(names("SELECT 1 AS \"1\", 1, x FROM t"), ["1", "1_1", "x"]);
    }

    #[test]
    fn falls_back_to_rendering_when_span_is_unusable() {
        let namer = Namer {
            sql: "",
            line_starts: line_starts(""),
        };
        let expr = Parser::new(&GenericDialect {})
            .try_with_sql("1 + 2")
            .and_then(|mut p| p.parse_expr())
            .unwrap_or_else(|e| panic!("{e}"));
        assert_eq!(namer.expr_text(&expr), "1 + 2");
    }
}
