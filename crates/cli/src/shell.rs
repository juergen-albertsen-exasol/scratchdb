//! Interactive shell. The read-eval loop is written against [`LineSource`] so
//! it can be tested with scripted input.

use std::io::Write;
use std::process::ExitCode;

#[cfg(test)]
use scratchdb_core::Database;
use scratchdb_core::{Session, sql::is_complete};
use tokio::runtime::Runtime;

use crate::output::Format;
use crate::run::run_sql;

pub const PROMPT: &str = "scratchdb> ";
pub const CONTINUATION_PROMPT: &str = "     -> ";

const HELP: &str = "\
Meta commands (client-side only):
  .help    show this help
  .quit    exit the shell (or press Ctrl-D)

Everything else is SQL; end statements with ';'. Useful statements:
  SHOW TABLES;                          list tables
  DESCRIBE 'file.parquet';              columns of a Parquet file
  SELECT * FROM 'file.parquet';         query a Parquet file
  SELECT * FROM read_parquet('dir/*.parquet');
  SHOW ALL;  SET <name> = <value>;      settings
  SELECT version();";

/// What a line source returned.
#[derive(Debug, PartialEq, Eq)]
pub enum Line {
    /// A line of input.
    Text(String),
    /// Ctrl-C: discard the current statement.
    Interrupted,
    /// Ctrl-D / end of input.
    Eof,
}

/// Source of input lines for the shell.
pub trait LineSource {
    /// Show `prompt` and read one line.
    fn read_line(&mut self, prompt: &str) -> Line;
    /// Record a complete entry in history.
    fn add_history(&mut self, _entry: &str) {}
}

struct Editor(rustyline::DefaultEditor);

impl LineSource for Editor {
    fn read_line(&mut self, prompt: &str) -> Line {
        use rustyline::error::ReadlineError;
        match self.0.readline(prompt) {
            Ok(line) => Line::Text(line),
            Err(ReadlineError::Interrupted) => Line::Interrupted,
            Err(_) => Line::Eof,
        }
    }

    fn add_history(&mut self, entry: &str) {
        let _ = self.0.add_history_entry(entry);
    }
}

/// Run the shell on the terminal.
pub fn run_interactive(runtime: &Runtime, session: &Session, format: Format) -> ExitCode {
    let editor = match rustyline::DefaultEditor::new() {
        Ok(e) => e,
        Err(e) => {
            eprintln!("Error [internal]: cannot start line editor: {e}");
            return ExitCode::FAILURE;
        }
    };
    println!(
        "scratchdb {} — type .help for help, .quit to exit",
        scratchdb_core::VERSION
    );
    let mut stdout = std::io::stdout();
    let mut stderr = std::io::stderr();
    run_loop(
        &mut Editor(editor),
        runtime,
        session,
        format,
        &mut stdout,
        &mut stderr,
    );
    ExitCode::SUCCESS
}

/// The read-eval-print loop. Returns when the user quits or input ends.
pub fn run_loop(
    source: &mut dyn LineSource,
    runtime: &Runtime,
    session: &Session,
    format: Format,
    out: &mut dyn Write,
    err: &mut dyn Write,
) {
    let mut buffer = String::new();
    loop {
        let prompt = if buffer.is_empty() {
            PROMPT
        } else {
            CONTINUATION_PROMPT
        };
        let line = match source.read_line(prompt) {
            Line::Text(line) => line,
            Line::Interrupted => {
                buffer.clear();
                continue;
            }
            Line::Eof => return,
        };

        if buffer.is_empty() {
            let trimmed = line.trim();
            if trimmed.is_empty() {
                continue;
            }
            if trimmed.starts_with('.') {
                source.add_history(trimmed);
                match trimmed {
                    ".quit" | ".exit" => return,
                    ".help" => {
                        let _ = writeln!(out, "{HELP}");
                    }
                    other => {
                        let _ = writeln!(
                            err,
                            "Unknown command '{other}'. Type .help for a list of commands."
                        );
                    }
                }
                continue;
            }
        }

        if !buffer.is_empty() {
            buffer.push('\n');
        }
        buffer.push_str(&line);
        if is_complete(&buffer) {
            source.add_history(&buffer);
            run_sql(runtime, session, &buffer, format, out, err);
            buffer.clear();
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::collections::VecDeque;

    struct Script {
        lines: VecDeque<&'static str>,
        prompts: Vec<String>,
    }

    impl LineSource for Script {
        fn read_line(&mut self, prompt: &str) -> Line {
            self.prompts.push(prompt.to_string());
            self.lines
                .pop_front()
                .map_or(Line::Eof, |l| Line::Text(l.to_string()))
        }
    }

    struct Outcome {
        out: String,
        err: String,
        prompts: Vec<String>,
        remaining: usize,
    }

    fn run(lines: &[&'static str]) -> Outcome {
        let runtime = Runtime::new().unwrap_or_else(|e| panic!("{e}"));
        let session = Database::new().session();
        let mut script = Script {
            lines: lines.iter().copied().collect(),
            prompts: Vec::new(),
        };
        let (mut out, mut err) = (Vec::new(), Vec::new());
        run_loop(
            &mut script,
            &runtime,
            &session,
            Format::Csv,
            &mut out,
            &mut err,
        );
        Outcome {
            out: String::from_utf8_lossy(&out).into_owned(),
            err: String::from_utf8_lossy(&err).into_owned(),
            prompts: script.prompts,
            remaining: script.lines.len(),
        }
    }

    // cli-shell — Multi-line statement
    #[test]
    fn multi_line_statement() {
        let o = run(&["SELECT 1", "AS a;"]);
        assert_eq!(o.prompts[..2], [PROMPT, CONTINUATION_PROMPT]);
        assert_eq!(o.out, "a\n1\n");
    }

    // cli-shell — Error does not end the session
    #[test]
    fn error_does_not_end_session() {
        let o = run(&["SELEC 1;", "SELECT 2 AS b;"]);
        assert!(o.err.contains("Error [syntax]:"), "{}", o.err);
        assert_eq!(o.out, "b\n2\n");
    }

    // cli-shell — Help and quit
    #[test]
    fn help_and_quit() {
        let o = run(&[".help", ".quit", "SELECT 1 AS never;"]);
        assert!(o.out.contains(".help") && o.out.contains(".quit"));
        assert!(o.out.contains("SHOW TABLES"));
        assert_eq!(o.remaining, 1, "shell must stop reading after .quit");
    }

    // cli-shell — Unknown meta command
    #[test]
    fn unknown_meta_command() {
        let o = run(&[".nope", "SELECT 3 AS c;"]);
        assert!(
            o.err.contains(".nope") && o.err.contains(".help"),
            "{}",
            o.err
        );
        assert_eq!(o.out, "c\n3\n");
    }

    // cli-shell — end of input (Ctrl-D) exits
    #[test]
    fn eof_exits() {
        let o = run(&["SELECT 1 AS a;"]);
        assert_eq!(o.out, "a\n1\n");
        assert_eq!(o.remaining, 0);
    }

    #[test]
    fn semicolon_in_string_does_not_end_statement() {
        let o = run(&["SELECT ';", "' AS s;"]);
        assert_eq!(o.prompts[..2], [PROMPT, CONTINUATION_PROMPT]);
        assert!(o.out.starts_with("s\n"), "{}", o.out);
    }
}
