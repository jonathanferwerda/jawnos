//! SQLite-dialect tokenizer: words (quoted and bare), strings, blob literals,
//! numbers, parameters (`?`, `?NNN`, `:name`, `@name`, `$name`), symbols and
//! `--`/`/* */` comments. Every token carries its byte offset and line/column.

use crate::ParseError;

#[derive(Debug, Clone, PartialEq)]
pub struct Token {
	pub kind: TokenKind,
	pub offset: usize,
	pub line: usize,
	pub column: usize,
}

#[derive(Debug, Clone, PartialEq)]
pub enum TokenKind {
	/// A bare identifier or keyword (case-insensitive matching in the parser).
	Word(String),
	/// A quoted identifier: `"x"`, `[x]` or `` `x` ``.
	QuotedIdent(String),
	String(String),
	Number(String),
	Blob(String),
	Parameter(String),
	/// A single punctuation character: `(`, `)`, `,`, `.`, `;`.
	Punct(char),
	/// An operator: `= == != <> < <= > >= + - * / % || & | << >> ~`.
	Operator(String),
	Eof,
}

impl TokenKind {
	pub fn describe(&self) -> String {
		match self {
			TokenKind::Word(w) => format!("word `{w}`"),
			TokenKind::QuotedIdent(w) => format!("identifier `{w}`"),
			TokenKind::String(_) => "string literal".to_string(),
			TokenKind::Number(n) => format!("number `{n}`"),
			TokenKind::Blob(_) => "blob literal".to_string(),
			TokenKind::Parameter(p) => format!("parameter `{p}`"),
			TokenKind::Punct(c) => format!("`{c}`"),
			TokenKind::Operator(o) => format!("`{o}`"),
			TokenKind::Eof => "end of input".to_string(),
		}
	}
}

/// Tokenize one SQL text (comments and whitespace are dropped).
pub fn tokenize(sql: &str) -> Result<Vec<Token>, ParseError> {
	let mut lexer = Lexer::new(sql);
	lexer.run()
}

struct Lexer<'a> {
	sql: &'a str,
	chars: Vec<(usize, char)>,
	pos: usize,
	line: usize,
	column: usize,
}

impl<'a> Lexer<'a> {
	fn new(sql: &'a str) -> Self {
		Self {
			sql,
			chars: sql.char_indices().collect(),
			pos: 0,
			line: 1,
			column: 1,
		}
	}

	fn peek(&self) -> Option<char> {
		self.chars.get(self.pos).map(|(_, c)| *c)
	}

	fn peek_at(&self, n: usize) -> Option<char> {
		self.chars.get(self.pos + n).map(|(_, c)| *c)
	}

	fn bump(&mut self) -> Option<char> {
		let (_, c) = *self.chars.get(self.pos)?;
		self.pos += 1;
		if c == '\n' {
			self.line += 1;
			self.column = 1;
		} else {
			self.column += 1;
		}
		Some(c)
	}

	fn offset(&self) -> usize {
		self.chars
			.get(self.pos)
			.map(|(o, _)| *o)
			.unwrap_or(self.sql.len())
	}

	fn error(&self, message: impl Into<String>) -> ParseError {
		ParseError::syntax(message, self.offset(), self.line, self.column)
	}

	fn token(&self, kind: TokenKind, offset: usize, line: usize, column: usize) -> Token {
		Token { kind, offset, line, column }
	}

	fn run(&mut self) -> Result<Vec<Token>, ParseError> {
		let mut out = Vec::new();
		loop {
			self.skip_trivia()?;
			let offset = self.offset();
			let line = self.line;
			let column = self.column;
			let Some(ch) = self.peek() else {
				out.push(self.token(TokenKind::Eof, offset, line, column));
				return Ok(out);
			};
			let kind = match ch {
				'\'' => TokenKind::String(self.lex_string()?),
				'"' => TokenKind::QuotedIdent(self.lex_quoted_ident('"')?),
				'`' => TokenKind::QuotedIdent(self.lex_backtick_ident()?),
				'[' => TokenKind::QuotedIdent(self.lex_bracket_ident()?),
				'(' | ')' | ',' | '.' | ';' => {
					self.bump();
					TokenKind::Punct(ch)
				}
				'?' => TokenKind::Parameter(self.lex_question_parameter()),
				':' | '@' | '$' => TokenKind::Parameter(self.lex_named_parameter()?),
				'0'..='9' => TokenKind::Number(self.lex_number()),
				'x' | 'X' if self.peek_at(1) == Some('\'') => {
					self.bump();
					let hex = self.lex_string()?;
					TokenKind::Blob(hex)
				}
				'a'..='z' | 'A'..='Z' | '_' => TokenKind::Word(self.lex_word()),
				c if c.is_alphabetic() || (c as u32) > 0x7f => TokenKind::Word(self.lex_word()),
				'-' | '+' | '*' | '/' | '%' | '=' | '!' | '<' | '>' | '&' | '|' | '~' => {
					TokenKind::Operator(self.lex_operator()?)
				}
				other => {
					return Err(self.error(format!("unexpected character `{other}`")));
				}
			};
			out.push(self.token(kind, offset, line, column));
		}
	}

	fn skip_trivia(&mut self) -> Result<(), ParseError> {
		loop {
			while let Some(c) = self.peek() {
				if c.is_whitespace() {
					self.bump();
				} else {
					break;
				}
			}
			if self.peek() == Some('-') && self.peek_at(1) == Some('-') {
				while let Some(c) = self.bump() {
					if c == '\n' {
						break;
					}
				}
				continue;
			}
			if self.peek() == Some('/') && self.peek_at(1) == Some('*') {
				let start_line = self.line;
				let start_col = self.column;
				self.bump();
				self.bump();
				loop {
					match self.bump() {
						Some('*') if self.peek() == Some('/') => {
							self.bump();
							break;
						}
						Some(_) => {}
						None => {
							return Err(ParseError::syntax(
								"unterminated block comment",
								self.offset(),
								start_line,
								start_col,
							));
						}
					}
				}
				continue;
			}
			return Ok(());
		}
	}

	fn lex_string(&mut self) -> Result<String, ParseError> {
		let start_offset = self.offset();
		let start_line = self.line;
		let start_col = self.column;
		self.bump(); // opening quote
		let mut out = String::new();
		loop {
			match self.bump() {
				Some('\'') => {
					if self.peek() == Some('\'') {
						self.bump();
						out.push('\'');
					} else {
						return Ok(out);
					}
				}
				Some(c) => out.push(c),
				None => {
					return Err(ParseError::syntax(
						"unterminated string literal",
						start_offset,
						start_line,
						start_col,
					));
				}
			}
		}
	}

	fn lex_quoted_ident(&mut self, quote: char) -> Result<String, ParseError> {
		let start_offset = self.offset();
		let start_line = self.line;
		let start_col = self.column;
		self.bump(); // opening quote
		let mut out = String::new();
		loop {
			match self.bump() {
				Some(c) if c == quote => {
					if self.peek() == Some(quote) {
						self.bump();
						out.push(quote);
					} else {
						return Ok(out);
					}
				}
				Some(c) => out.push(c),
				None => {
					return Err(ParseError::syntax(
						"unterminated quoted identifier",
						start_offset,
						start_line,
						start_col,
					));
				}
			}
		}
	}

	fn lex_backtick_ident(&mut self) -> Result<String, ParseError> {
		self.lex_quoted_ident('`')
	}

	fn lex_bracket_ident(&mut self) -> Result<String, ParseError> {
		let start_offset = self.offset();
		let start_line = self.line;
		let start_col = self.column;
		self.bump(); // [
		let mut out = String::new();
		loop {
			match self.bump() {
				Some(']') => return Ok(out),
				Some(c) => out.push(c),
				None => {
					return Err(ParseError::syntax(
						"unterminated bracketed identifier",
						start_offset,
						start_line,
						start_col,
					));
				}
			}
		}
	}

	fn lex_question_parameter(&mut self) -> String {
		let mut out = String::new();
		out.push(self.bump().unwrap_or('?'));
		while let Some(c) = self.peek() {
			if c.is_ascii_digit() {
				out.push(self.bump().unwrap());
			} else {
				break;
			}
		}
		out
	}

	fn lex_named_parameter(&mut self) -> Result<String, ParseError> {
		let start_offset = self.offset();
		let start_line = self.line;
		let start_col = self.column;
		let mut out = String::new();
		out.push(self.bump().unwrap_or(':'));
		let mut had_name = false;
		while let Some(c) = self.peek() {
			if c.is_alphanumeric() || c == '_' || c == '$' {
				had_name = true;
				out.push(self.bump().unwrap());
			} else {
				break;
			}
		}
		if !had_name {
			return Err(ParseError::syntax(
				format!("parameter `{out}` has no name"),
				start_offset,
				start_line,
				start_col,
			));
		}
		Ok(out)
	}

	fn lex_word(&mut self) -> String {
		let mut out = String::new();
		while let Some(c) = self.peek() {
			if c.is_alphanumeric() || c == '_' || c == '$' || (c as u32) > 0x7f {
				out.push(self.bump().unwrap());
			} else {
				break;
			}
		}
		out
	}

	fn lex_number(&mut self) -> String {
		let mut out = String::new();
		if self.peek() == Some('0') && matches!(self.peek_at(1), Some('x') | Some('X')) {
			out.push(self.bump().unwrap());
			out.push(self.bump().unwrap());
			while let Some(c) = self.peek() {
				if c.is_ascii_hexdigit() {
					out.push(self.bump().unwrap());
				} else {
					break;
				}
			}
			return out;
		}
		while let Some(c) = self.peek() {
			if c.is_ascii_digit() {
				out.push(self.bump().unwrap());
			} else {
				break;
			}
		}
		if self.peek() == Some('.') {
			out.push(self.bump().unwrap());
			while let Some(c) = self.peek() {
				if c.is_ascii_digit() {
					out.push(self.bump().unwrap());
				} else {
					break;
				}
			}
		}
		if matches!(self.peek(), Some('e') | Some('E')) {
			let next = self.peek_at(1);
			let next2 = self.peek_at(2);
			let exp_ok = matches!(next, Some('+') | Some('-')) && matches!(next2, Some(c) if c.is_ascii_digit());
			let exp_ok_direct = matches!(next, Some(c) if c.is_ascii_digit());
			if exp_ok || exp_ok_direct {
				out.push(self.bump().unwrap());
				if matches!(self.peek(), Some('+') | Some('-')) {
					out.push(self.bump().unwrap());
				}
				while let Some(c) = self.peek() {
					if c.is_ascii_digit() {
						out.push(self.bump().unwrap());
					} else {
						break;
					}
				}
			}
		}
		out
	}

	fn lex_operator(&mut self) -> Result<String, ParseError> {
		let first = self.bump().unwrap_or('?');
		let second = self.peek();
		let op = match (first, second) {
			('|', Some('|')) => {
				self.bump();
				"||"
			}
			('<', Some('<')) => {
				self.bump();
				"<<"
			}
			('>', Some('>')) => {
				self.bump();
				">>"
			}
			('<', Some('=')) => {
				self.bump();
				"<="
			}
			('>', Some('=')) => {
				self.bump();
				">="
			}
			('<', Some('>')) => {
				self.bump();
				"<>"
			}
			('!', Some('=')) => {
				self.bump();
				"!="
			}
			('=', Some('=')) => {
				self.bump();
				"=="
			}
			('!', _) => {
				return Err(self.error("unexpected `!` (use `!=`)"));
			}
			_ => {
				return Ok(first.to_string());
			}
		};
		Ok(op.to_string())
	}
}

#[cfg(test)]
mod tests {
	use super::*;

	#[test]
	fn lexes_words_strings_numbers_and_operators() {
		let toks = tokenize("select count(*), 'it''s', 1.5e3, x'0f' from t where a>=? and b!=:p").unwrap();
		let kinds: Vec<_> = toks.into_iter().map(|t| t.kind).collect();
		assert_eq!(
			kinds,
			vec![
				TokenKind::Word("select".into()),
				TokenKind::Word("count".into()),
				TokenKind::Punct('('),
				TokenKind::Operator("*".into()),
				TokenKind::Punct(')'),
				TokenKind::Punct(','),
				TokenKind::String("it's".into()),
				TokenKind::Punct(','),
				TokenKind::Number("1.5e3".into()),
				TokenKind::Punct(','),
				TokenKind::Blob("0f".into()),
				TokenKind::Word("from".into()),
				TokenKind::Word("t".into()),
				TokenKind::Word("where".into()),
				TokenKind::Word("a".into()),
				TokenKind::Operator(">=".into()),
				TokenKind::Parameter("?".into()),
				TokenKind::Word("and".into()),
				TokenKind::Word("b".into()),
				TokenKind::Operator("!=".into()),
				TokenKind::Parameter(":p".into()),
				TokenKind::Eof,
			]
		);
	}

	#[test]
	fn lexes_quoted_identifiers_and_comments() {
		let toks = tokenize("-- hi\n/* block */ select \"a\"\"b\", [c d], `e`").unwrap();
		let kinds: Vec<_> = toks.into_iter().map(|t| t.kind).collect();
		assert_eq!(
			kinds,
			vec![
				TokenKind::Word("select".into()),
				TokenKind::QuotedIdent("a\"b".into()),
				TokenKind::Punct(','),
				TokenKind::QuotedIdent("c d".into()),
				TokenKind::Punct(','),
				TokenKind::QuotedIdent("e".into()),
				TokenKind::Eof,
			]
		);
	}

	#[test]
	fn positions_are_tracked_for_errors() {
		let err = tokenize("select 'unterminated").unwrap_err();
		assert!(err.message.contains("unterminated string"));
		let err = tokenize("select @").unwrap_err();
		assert!(err.code == "PARSE");
	}
}
