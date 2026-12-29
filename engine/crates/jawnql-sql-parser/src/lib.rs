//! jawnql-sql-parser: the corpus-driven SQLite-dialect SQL front-end.
//!
//! Slice 3 (docs/jawnql.md decisions 4, 16, 23): a std-only tokenizer, typed
//! AST and recursive-descent parser covering the target SQLite statements the
//! JawnOS tree writes (the slice-0 corpus in `t/fixtures/jawnql-sql-corpus.json`
//! is the test oracle). The AST is lowered to the typed logical query IR in
//! `jawnql-planner` by the query layer; this crate does not depend on the
//! planner so the parser can be built, tested and used independently.

pub mod sql_ast;
pub mod sql_lexer;
pub mod sql_parser;

pub use sql_ast::*;
pub use sql_lexer::{tokenize, Token, TokenKind};
pub use sql_parser::{parse_sql, parse_statement};

/// Package/crate name for per-crate `-p` test selection and build_jawnql.pl.
pub const CRATE_NAME: &str = "jawnql-sql-parser";

/// Crate version from the package manifest.
pub const VERSION: &str = env!("CARGO_PKG_VERSION");

use std::fmt;

/// A stable parse/unsupported error with the source position.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ParseError {
	/// `PARSE` for a syntax error, `UNSUPPORTED` for a construct assigned to a
	/// later jawnql slice (for example `CREATE TRIGGER` or `UPSERT`).
	pub code: &'static str,
	pub message: String,
	pub offset: usize,
	pub line: usize,
	pub column: usize,
}

impl ParseError {
	pub fn syntax(message: impl Into<String>, offset: usize, line: usize, column: usize) -> Self {
		Self { code: "PARSE", message: message.into(), offset, line, column }
	}

	pub fn unsupported(message: impl Into<String>, offset: usize, line: usize, column: usize) -> Self {
		Self { code: "UNSUPPORTED", message: message.into(), offset, line, column }
	}
}

impl fmt::Display for ParseError {
	fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
		write!(f, "{} at line {}, column {}: {}", self.code, self.line, self.column, self.message)
	}
}

impl std::error::Error for ParseError {}

#[cfg(test)]
mod tests {
	use super::*;

	#[test]
	fn crate_id_and_version_are_set() {
		assert_eq!(CRATE_NAME, "jawnql-sql-parser");
		assert!(!VERSION.is_empty());
	}

	#[test]
	fn shares_types_vocabulary() {
		assert_eq!(jawnql_types::CRATE_NAME, "jawnql-types");
	}

	#[test]
	fn parses_a_simple_corpus_select() {
		let stmt = parse_statement("select url from tickets where uuid = ? order by server_time desc limit 1").unwrap();
		match stmt {
			Statement::Select(s) => {
				assert_eq!(s.columns.len(), 1);
				assert_eq!(s.from.len(), 1);
				assert!(s.where_clause.is_some());
				assert_eq!(s.order_by.len(), 1);
				assert_eq!(s.order_by[0].direction, Some(SortDirection::Desc));
				assert!(s.limit.is_some());
			}
			other => panic!("expected select, got {other:?}"),
		}
	}

	#[test]
	fn reports_the_error_position() {
		let err = parse_statement("select from").unwrap_err();
		assert_eq!(err.code, "PARSE");
		assert!(err.line >= 1 && err.column >= 1);
	}
}
