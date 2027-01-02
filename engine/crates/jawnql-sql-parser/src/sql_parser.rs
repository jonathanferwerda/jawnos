//! Recursive-descent parser for the SQLite-dialect SQL subset in the corpus.

use crate::sql_ast::*;
use crate::sql_lexer::{tokenize, Token, TokenKind};
use crate::ParseError;

/// Parse a script of one or more `;`-separated statements.
pub fn parse_sql(sql: &str) -> Result<Vec<Statement>, ParseError> {
	let tokens = tokenize(sql)?;
	let mut parser = Parser::new(tokens);
	parser.parse_script()
}

/// Parse exactly one statement (an optional trailing `;` is allowed).
pub fn parse_statement(sql: &str) -> Result<Statement, ParseError> {
	let mut statements = parse_sql(sql)?;
	if statements.len() != 1 {
		let offset = sql.len();
		let line = sql.lines().count().max(1);
		return Err(ParseError::syntax(
			format!("expected one statement, found {}", statements.len()),
			offset,
			line,
			1,
		));
	}
	Ok(statements.remove(0))
}

struct Parser {
	tokens: Vec<Token>,
	pos: usize,
}

impl Parser {
	fn new(tokens: Vec<Token>) -> Self {
		Self { tokens, pos: 0 }
	}

	// ---- token helpers -------------------------------------------------

	fn peek(&self) -> &Token {
		&self.tokens[self.pos.min(self.tokens.len() - 1)]
	}

	fn peek_kind(&self) -> &TokenKind {
		&self.peek().kind
	}

	fn peek_n(&self, n: usize) -> &Token {
		&self.tokens[(self.pos + n).min(self.tokens.len() - 1)]
	}

	fn bump(&mut self) -> Token {
		let tok = self.peek().clone();
		if self.pos + 1 < self.tokens.len() {
			self.pos += 1;
		}
		tok
	}

	fn at_eof(&self) -> bool {
		matches!(self.peek_kind(), TokenKind::Eof)
	}

	fn at_kw(&self, kw: &str) -> bool {
		matches!(self.peek_kind(), TokenKind::Word(w) if w.eq_ignore_ascii_case(kw))
	}

	fn peek_n_kw(&self, n: usize, kw: &str) -> bool {
		matches!(&self.peek_n(n).kind, TokenKind::Word(w) if w.eq_ignore_ascii_case(kw))
	}

	fn eat_kw(&mut self, kw: &str) -> bool {
		if self.at_kw(kw) {
			self.bump();
			true
		} else {
			false
		}
	}

	fn expect_kw(&mut self, kw: &str) -> Result<(), ParseError> {
		if self.eat_kw(kw) {
			Ok(())
		} else {
			Err(self.error(format!("expected keyword `{kw}`, found {}", self.peek_kind().describe())))
		}
	}

	fn at_punct(&self, c: char) -> bool {
		matches!(self.peek_kind(), TokenKind::Punct(x) if *x == c)
	}

	fn eat_punct(&mut self, c: char) -> bool {
		if self.at_punct(c) {
			self.bump();
			true
		} else {
			false
		}
	}

	fn expect_punct(&mut self, c: char) -> Result<(), ParseError> {
		if self.eat_punct(c) {
			Ok(())
		} else {
			Err(self.error(format!("expected `{c}`, found {}", self.peek_kind().describe())))
		}
	}

	fn at_op(&self, op: &str) -> bool {
		matches!(self.peek_kind(), TokenKind::Operator(o) if o == op)
	}

	fn eat_op(&mut self, op: &str) -> bool {
		if self.at_op(op) {
			self.bump();
			true
		} else {
			false
		}
	}

	fn expect_op(&mut self, op: &str) -> Result<(), ParseError> {
		if self.eat_op(op) {
			Ok(())
		} else {
			Err(self.error(format!("expected `{op}`, found {}", self.peek_kind().describe())))
		}
	}

	fn error(&self, message: impl Into<String>) -> ParseError {
		let tok = self.peek();
		ParseError::syntax(message, tok.offset, tok.line, tok.column)
	}

	fn unsupported(&self, message: impl Into<String>) -> ParseError {
		let tok = self.peek();
		ParseError::unsupported(message, tok.offset, tok.line, tok.column)
	}

	fn parse_ident_strict(&mut self) -> Result<String, ParseError> {
		let tok = self.peek().clone();
		match tok.kind {
			TokenKind::Word(w) | TokenKind::QuotedIdent(w) => {
				self.bump();
				Ok(w)
			}
			_ => Err(self.error(format!("expected identifier, found {}", tok.kind.describe()))),
		}
	}

	fn parse_qualified_name(&mut self) -> Result<(Option<String>, String), ParseError> {
		let first = self.parse_ident_strict()?;
		if self.eat_punct('.') {
			let second = self.parse_ident_strict()?;
			Ok((Some(first), second))
		} else {
			Ok((None, first))
		}
	}

	fn parse_table_name(&mut self) -> Result<String, ParseError> {
		let (schema, name) = self.parse_qualified_name()?;
		Ok(match schema {
			Some(s) => format!("{s}.{name}"),
			None => name,
		})
	}

	// ---- script / statements -------------------------------------------

	fn parse_script(&mut self) -> Result<Vec<Statement>, ParseError> {
		let mut out = Vec::new();
		loop {
			while self.eat_punct(';') {}
			if self.at_eof() {
				break;
			}
			out.push(self.parse_statement()?);
			if self.at_eof() {
				break;
			}
			self.expect_punct(';')?;
		}
		Ok(out)
	}

	fn parse_statement(&mut self) -> Result<Statement, ParseError> {
		if self.at_kw("WITH") || self.at_kw("SELECT") {
			return Ok(Statement::Select(self.parse_select()?));
		}
		if self.at_kw("VALUES") {
			return Ok(Statement::Values(self.parse_values_statement()?));
		}
		if self.at_kw("INSERT") {
			self.bump();
			return self.parse_insert(None);
		}
		if self.at_kw("REPLACE") {
			self.bump();
			return self.parse_insert(Some(ConflictAction::Replace));
		}
		if self.at_kw("UPDATE") {
			self.bump();
			return self.parse_update();
		}
		if self.at_kw("DELETE") {
			self.bump();
			return self.parse_delete();
		}
		if self.at_kw("CREATE") {
			self.bump();
			return self.parse_create();
		}
		if self.at_kw("DROP") {
			self.bump();
			return self.parse_drop();
		}
		if self.at_kw("ALTER") {
			self.bump();
			return self.parse_alter();
		}
		if self.at_kw("PRAGMA") {
			self.bump();
			return self.parse_pragma();
		}
		if self.at_kw("EXPLAIN") {
			self.bump();
			return self.parse_explain();
		}
		if self.at_kw("BEGIN") || self.at_kw("COMMIT") || self.at_kw("END") || self.at_kw("ROLLBACK")
			|| self.at_kw("SAVEPOINT") || self.at_kw("RELEASE")
		{
			return self.parse_transaction();
		}
		if self.at_kw("VACUUM") || self.at_kw("ANALYZE") || self.at_kw("REINDEX")
			|| self.at_kw("ATTACH") || self.at_kw("DETACH")
		{
			return self.parse_maintenance();
		}
		Err(self.unsupported(format!("statement starting with {}", self.peek_kind().describe())))
	}

	// ---- SELECT --------------------------------------------------------

	/// SQLite's standalone `VALUES (expr, ...), ...` row source: the same
	/// tail clauses a SELECT has (ORDER BY, LIMIT [OFFSET]) follow the rows.
	fn parse_values_statement(&mut self) -> Result<ValuesStatement, ParseError> {
		self.expect_kw("VALUES")?;
		let mut rows = Vec::new();
		loop {
			self.expect_punct('(')?;
			let mut row = Vec::new();
			if !self.at_punct(')') {
				row = self.parse_expr_list()?;
			}
			self.expect_punct(')')?;
			rows.push(row);
			if !self.eat_punct(',') {
				break;
			}
		}
		let order_by = if self.eat_kw("ORDER") {
			self.expect_kw("BY")?;
			self.parse_order_by_list()?
		} else {
			Vec::new()
		};
		let mut limit = None;
		let mut offset = None;
		if self.eat_kw("LIMIT") {
			let first = self.parse_expr()?;
			if self.eat_kw("OFFSET") {
				limit = Some(first);
				offset = Some(self.parse_expr()?);
			} else if self.eat_punct(',') {
				offset = Some(first);
				limit = Some(self.parse_expr()?);
			} else {
				limit = Some(first);
			}
		}
		Ok(ValuesStatement { rows, order_by, limit, offset })
	}

	fn parse_select(&mut self) -> Result<Select, ParseError> {
		let with = if self.eat_kw("WITH") { Some(self.parse_with()?) } else { None };
		let mut select = self.parse_select_core(with)?;
		loop {
			let op = if self.eat_kw("UNION") {
				if self.eat_kw("ALL") {
					CompoundOp::UnionAll
				} else {
					CompoundOp::Union
				}
			} else if self.eat_kw("INTERSECT") {
				CompoundOp::Intersect
			} else if self.eat_kw("EXCEPT") {
				CompoundOp::Except
			} else {
				break;
			};
			let rhs = self.parse_select_core(None)?;
			select.compounds.push((op, rhs));
		}
		Ok(select)
	}

	fn parse_with(&mut self) -> Result<WithClause, ParseError> {
		let recursive = self.eat_kw("RECURSIVE");
		let mut ctes = Vec::new();
		loop {
			let name = self.parse_ident_strict()?;
			let mut columns = Vec::new();
			if self.eat_punct('(') {
				columns = self.parse_ident_list()?;
				self.expect_punct(')')?;
			}
			self.expect_kw("AS")?;
			if self.eat_kw("NOT") {
				self.expect_kw("MATERIALIZED")?;
			} else {
				self.eat_kw("MATERIALIZED");
			}
			self.expect_punct('(')?;
			let query = self.parse_select()?;
			self.expect_punct(')')?;
			ctes.push(Cte { name, columns, query: Box::new(query) });
			if !self.eat_punct(',') {
				break;
			}
		}
		Ok(WithClause { recursive, ctes })
	}

	fn parse_select_core(&mut self, with: Option<WithClause>) -> Result<Select, ParseError> {
		self.expect_kw("SELECT")?;
		let distinct = if self.eat_kw("DISTINCT") {
			true
		} else {
			self.eat_kw("ALL");
			false
		};
		let columns = self.parse_select_list()?;
		let from = if self.eat_kw("FROM") { self.parse_from_list()? } else { Vec::new() };
		let where_clause = if self.eat_kw("WHERE") { Some(self.parse_expr()?) } else { None };
		let mut group_by = Vec::new();
		let mut having = None;
		if self.eat_kw("GROUP") {
			self.expect_kw("BY")?;
			group_by = self.parse_expr_list()?;
			if self.eat_kw("HAVING") {
				having = Some(self.parse_expr()?);
			}
		} else if self.eat_kw("HAVING") {
			having = Some(self.parse_expr()?);
		}
		let order_by = if self.eat_kw("ORDER") {
			self.expect_kw("BY")?;
			self.parse_order_by_list()?
		} else {
			Vec::new()
		};
		let mut limit = None;
		let mut offset = None;
		if self.eat_kw("LIMIT") {
			let first = self.parse_expr()?;
			if self.eat_kw("OFFSET") {
				limit = Some(first);
				offset = Some(self.parse_expr()?);
			} else if self.eat_punct(',') {
				offset = Some(first);
				limit = Some(self.parse_expr()?);
			} else {
				limit = Some(first);
			}
		}
		Ok(Select {
			with,
			distinct,
			columns,
			from,
			where_clause,
			group_by,
			having,
			order_by,
			limit,
			offset,
			compounds: Vec::new(),
		})
	}

	fn parse_select_list(&mut self) -> Result<Vec<SelectItem>, ParseError> {
		let mut items = Vec::new();
		loop {
			if self.eat_op("*") {
				items.push(SelectItem::Wildcard);
			} else if matches!(self.peek_kind(), TokenKind::Word(_) | TokenKind::QuotedIdent(_))
				&& self.peek_n(1).kind == TokenKind::Punct('.')
				&& matches!(self.peek_n(2).kind, TokenKind::Operator(ref o) if o == "*")
			{
				let table = self.parse_ident_strict()?;
				self.expect_punct('.')?;
				self.expect_op("*")?;
				items.push(SelectItem::TableWildcard(table));
			} else {
				let expr = self.parse_expr()?;
				let alias = self.parse_optional_alias();
				items.push(SelectItem::Expr { expr, alias });
			}
			if !self.eat_punct(',') {
				break;
			}
		}
		Ok(items)
	}

	fn parse_expr_list(&mut self) -> Result<Vec<Expr>, ParseError> {
		let mut list = Vec::new();
		loop {
			list.push(self.parse_expr()?);
			if !self.eat_punct(',') {
				break;
			}
		}
		Ok(list)
	}

	fn parse_ident_list(&mut self) -> Result<Vec<String>, ParseError> {
		let mut list = Vec::new();
		loop {
			list.push(self.parse_ident_strict()?);
			if !self.eat_punct(',') {
				break;
			}
		}
		Ok(list)
	}

	fn parse_order_by_list(&mut self) -> Result<Vec<OrderBy>, ParseError> {
		let mut list = Vec::new();
		loop {
			let expr = self.parse_expr()?;
			let direction = if self.eat_kw("ASC") {
				Some(SortDirection::Asc)
			} else if self.eat_kw("DESC") {
				Some(SortDirection::Desc)
			} else {
				None
			};
			let nulls = if self.eat_kw("NULLS") {
				if self.eat_kw("FIRST") {
					Some(NullsOrder::First)
				} else if self.eat_kw("LAST") {
					Some(NullsOrder::Last)
				} else {
					return Err(self.error("expected FIRST or LAST after NULLS"));
				}
			} else {
				None
			};
			list.push(OrderBy { expr, direction, nulls });
			if !self.eat_punct(',') {
				break;
			}
		}
		Ok(list)
	}

	fn parse_optional_alias(&mut self) -> Option<String> {
		if self.eat_kw("AS") {
			return match self.parse_ident_strict() {
				Ok(name) => Some(name),
				Err(_) => None,
			};
		}
		if let Some(name) = self.alias_candidate() {
			self.bump();
			Some(name)
		} else {
			None
		}
	}

	fn alias_candidate(&self) -> Option<String> {
		match self.peek_kind() {
			TokenKind::QuotedIdent(s) => Some(s.clone()),
			TokenKind::Word(w) if !is_stop_word(w) => Some(w.clone()),
			_ => None,
		}
	}

	fn parse_optional_table_alias(&mut self) -> Option<String> {
		if self.eat_kw("AS") {
			return match self.parse_ident_strict() {
				Ok(name) => Some(name),
				Err(_) => None,
			};
		}
		if let Some(name) = self.alias_candidate() {
			if !is_table_alias_stop(&name) {
				self.bump();
				return Some(name);
			}
		}
		None
	}

	// ---- FROM / joins --------------------------------------------------

	fn parse_from_list(&mut self) -> Result<Vec<FromItem>, ParseError> {
		let mut items = Vec::new();
		loop {
			items.push(self.parse_from_item()?);
			if !self.eat_punct(',') {
				break;
			}
		}
		Ok(items)
	}

	fn parse_from_item(&mut self) -> Result<FromItem, ParseError> {
		let source = self.parse_table_factor()?;
		let alias = self.parse_optional_table_alias();
		let indexed_by = self.parse_indexed_by();
		let mut joins = Vec::new();
		loop {
			let save = self.pos;
			let natural = self.eat_kw("NATURAL");
			let kind = if self.eat_kw("LEFT") {
				if self.eat_kw("OUTER") {
					Some(JoinKind::LeftOuter)
				} else {
					Some(JoinKind::Left)
				}
			} else if self.eat_kw("INNER") {
				Some(JoinKind::Inner)
			} else if self.eat_kw("CROSS") {
				Some(JoinKind::Cross)
			} else if self.eat_kw("RIGHT") {
				let _ = self.eat_kw("OUTER");
				Some(JoinKind::Right)
			} else if self.eat_kw("FULL") {
				let _ = self.eat_kw("OUTER");
				Some(JoinKind::Full)
			} else {
				None
			};
			let explicit_join = self.eat_kw("JOIN");
			if !explicit_join && kind.is_none() && !natural {
				self.pos = save;
				break;
			}
			if !explicit_join && kind.is_none() && natural {
				// NATURAL must be followed by an optional LEFT/RIGHT/... and JOIN.
				if !self.eat_kw("JOIN") {
					self.pos = save;
					break;
				}
			}
			let jk = kind.unwrap_or(JoinKind::Inner);
			let jsource = self.parse_table_factor()?;
			let jalias = self.parse_optional_table_alias();
			let jindexed = self.parse_indexed_by();
			let mut on = None;
			let mut using = Vec::new();
			if self.eat_kw("ON") {
				on = Some(self.parse_expr()?);
			} else if self.eat_kw("USING") {
				self.expect_punct('(')?;
				using = self.parse_ident_list()?;
				self.expect_punct(')')?;
			}
			joins.push(Join {
				natural,
				kind: jk,
				source: jsource,
				alias: jalias,
				indexed_by: jindexed,
				on,
				using,
			});
		}
		Ok(FromItem { source, alias, indexed_by, joins })
	}

	fn parse_table_factor(&mut self) -> Result<TableSource, ParseError> {
		if self.eat_punct('(') {
			let query = self.parse_select()?;
			self.expect_punct(')')?;
			return Ok(TableSource::Subquery(Box::new(query)));
		}
		let (schema, name) = self.parse_qualified_name()?;
		if schema.is_none() && self.eat_punct('(') {
			let mut args = Vec::new();
			if !self.at_punct(')') {
				args = self.parse_expr_list()?;
			}
			self.expect_punct(')')?;
			return Ok(TableSource::TableFunction { name, args });
		}
		Ok(TableSource::Table { schema, name })
	}

	fn parse_indexed_by(&mut self) -> Option<String> {
		if self.at_kw("INDEXED") && self.peek_n_kw(1, "BY") {
			self.bump();
			self.bump();
			return self.parse_ident_strict().ok();
		}
		if self.at_kw("NOT") && self.peek_n_kw(1, "INDEXED") {
			self.bump();
			self.bump();
		}
		None
	}

	// ---- INSERT / UPDATE / DELETE --------------------------------------

	fn parse_conflict_action(&mut self) -> Result<ConflictAction, ParseError> {
		if self.eat_kw("REPLACE") {
			Ok(ConflictAction::Replace)
		} else if self.eat_kw("IGNORE") {
			Ok(ConflictAction::Ignore)
		} else if self.eat_kw("ABORT") {
			Ok(ConflictAction::Abort)
		} else if self.eat_kw("FAIL") {
			Ok(ConflictAction::Fail)
		} else if self.eat_kw("ROLLBACK") {
			Ok(ConflictAction::Rollback)
		} else {
			Err(self.error(format!("expected conflict action, found {}", self.peek_kind().describe())))
		}
	}

	fn parse_insert(&mut self, replace_action: Option<ConflictAction>) -> Result<Statement, ParseError> {
		let or = if replace_action.is_some() {
			replace_action
		} else if self.eat_kw("OR") {
			Some(self.parse_conflict_action()?)
		} else {
			None
		};
		let _ = self.eat_kw("INTO");
		let table = self.parse_table_name()?;
		let mut columns = Vec::new();
		if self.eat_punct('(') {
			columns = self.parse_ident_list()?;
			self.expect_punct(')')?;
		}
		let source = if self.eat_kw("DEFAULT") {
			self.expect_kw("VALUES")?;
			InsertSource::DefaultValues
		} else if self.eat_kw("VALUES") {
			let mut rows = Vec::new();
			loop {
				self.expect_punct('(')?;
				let mut row = Vec::new();
				if !self.at_punct(')') {
					row = self.parse_expr_list()?;
				}
				self.expect_punct(')')?;
				rows.push(row);
				if !self.eat_punct(',') {
					break;
				}
			}
			InsertSource::Values(rows)
		} else if self.at_kw("SELECT") || self.at_kw("WITH") {
			InsertSource::Select(Box::new(self.parse_select()?))
		} else {
			return Err(self.error(format!(
				"expected VALUES, SELECT or DEFAULT VALUES after INSERT, found {}",
				self.peek_kind().describe()
			)));
		};
		if self.at_kw("ON") && self.peek_n_kw(1, "CONFLICT") {
			return Err(self.unsupported("UPSERT ON CONFLICT (assigned to slice 4)"));
		}
		let mut returning = Vec::new();
		if self.eat_kw("RETURNING") {
			returning = self.parse_select_list()?;
		}
		Ok(Statement::Insert(Insert { or, table, columns, source, returning }))
	}

	fn parse_update(&mut self) -> Result<Statement, ParseError> {
		let or = if self.eat_kw("OR") { Some(self.parse_conflict_action()?) } else { None };
		let table = self.parse_table_name()?;
		let alias = self.parse_optional_table_alias();
		self.expect_kw("SET")?;
		let mut assignments = Vec::new();
		loop {
			let column = self.parse_ident_strict()?;
			self.expect_op("=")?;
			let expr = self.parse_expr()?;
			assignments.push((column, expr));
			if !self.eat_punct(',') {
				break;
			}
		}
		let where_clause = if self.eat_kw("WHERE") { Some(self.parse_expr()?) } else { None };
		let order_by = if self.eat_kw("ORDER") {
			self.expect_kw("BY")?;
			self.parse_order_by_list()?
		} else {
			Vec::new()
		};
		let limit = if self.eat_kw("LIMIT") { Some(self.parse_expr()?) } else { None };
		let mut returning = Vec::new();
		if self.eat_kw("RETURNING") {
			returning = self.parse_select_list()?;
		}
		Ok(Statement::Update(Update { or, table, alias, assignments, where_clause, order_by, limit, returning }))
	}

	fn parse_delete(&mut self) -> Result<Statement, ParseError> {
		self.expect_kw("FROM")?;
		let table = self.parse_table_name()?;
		let alias = self.parse_optional_table_alias();
		let where_clause = if self.eat_kw("WHERE") { Some(self.parse_expr()?) } else { None };
		let order_by = if self.eat_kw("ORDER") {
			self.expect_kw("BY")?;
			self.parse_order_by_list()?
		} else {
			Vec::new()
		};
		let limit = if self.eat_kw("LIMIT") { Some(self.parse_expr()?) } else { None };
		let mut returning = Vec::new();
		if self.eat_kw("RETURNING") {
			returning = self.parse_select_list()?;
		}
		Ok(Statement::Delete(Delete { table, alias, where_clause, order_by, limit, returning }))
	}

	// ---- DDL -----------------------------------------------------------

	fn parse_create(&mut self) -> Result<Statement, ParseError> {
		let mut temporary = false;
		if self.eat_kw("TEMP") || self.eat_kw("TEMPORARY") {
			temporary = true;
		}
		let unique = self.eat_kw("UNIQUE");
		let virtual_table = self.eat_kw("VIRTUAL");
		if self.eat_kw("TABLE") {
			if virtual_table {
				return self.parse_create_virtual_table();
			}
			return self.parse_create_table(temporary);
		}
		if self.at_kw("INDEX") {
			self.bump();
			return self.parse_create_index(unique);
		}
		if self.eat_kw("VIEW") {
			return self.parse_create_view(temporary);
		}
		if self.eat_kw("TRIGGER") {
			return Err(self.unsupported("CREATE TRIGGER (native FTS/change feed replaces triggers in slice 5)"));
		}
		Err(self.error(format!("unsupported CREATE target {}", self.peek_kind().describe())))
	}

	fn parse_if_not_exists(&mut self) -> bool {
		if self.at_kw("IF") && self.peek_n_kw(1, "NOT") && self.peek_n_kw(2, "EXISTS") {
			self.bump();
			self.bump();
			self.bump();
			true
		} else {
			false
		}
	}

	fn parse_if_exists(&mut self) -> bool {
		if self.at_kw("IF") && self.peek_n_kw(1, "EXISTS") {
			self.bump();
			self.bump();
			true
		} else {
			false
		}
	}

	fn parse_create_table(&mut self, temporary: bool) -> Result<Statement, ParseError> {
		let if_not_exists = self.parse_if_not_exists();
		let name = self.parse_table_name()?;
		if self.eat_kw("AS") {
			return Err(self.unsupported("CREATE TABLE ... AS SELECT"));
		}
		self.expect_punct('(')?;
		let mut columns = Vec::new();
		let mut constraints = Vec::new();
		loop {
			if self.at_punct(')') {
				break;
			}
			if self.at_kw("CONSTRAINT") || self.at_kw("PRIMARY") || self.at_kw("UNIQUE")
				|| self.at_kw("CHECK") || self.at_kw("FOREIGN")
			{
				constraints.push(self.parse_table_constraint()?);
			} else {
				columns.push(self.parse_column_def()?);
			}
			if !self.eat_punct(',') {
				break;
			}
		}
		self.expect_punct(')')?;
		let mut without_rowid = false;
		let mut strict = false;
		loop {
			if self.eat_kw("WITHOUT") {
				self.expect_kw("ROWID")?;
				without_rowid = true;
			} else if self.eat_kw("STRICT") {
				strict = true;
			} else {
				break;
			}
			let _ = self.eat_punct(',');
		}
		Ok(Statement::CreateTable(CreateTable {
			temporary,
			if_not_exists,
			name,
			columns,
			constraints,
			without_rowid,
			strict,
		}))
	}

	fn parse_column_def(&mut self) -> Result<ColumnDef, ParseError> {
		let name = self.parse_ident_strict()?;
		let mut type_name = None;
		if self.is_column_type_start() {
			let mut parts = Vec::new();
			while self.is_type_word() {
				let tok = self.bump();
				if let TokenKind::Word(w) = tok.kind {
					parts.push(w);
				}
				if self.eat_punct('(') {
					let mut args = Vec::new();
					let mut depth = 1usize;
					let mut text = String::new();
					while depth > 0 {
						let tok = self.bump();
						match &tok.kind {
							TokenKind::Eof => return Err(self.error("unterminated type arguments")),
							TokenKind::Punct('(') => {
								depth += 1;
								text.push('(');
							}
							TokenKind::Punct(')') => {
								depth -= 1;
								if depth > 0 {
									text.push(')');
								}
							}
							TokenKind::Punct(c) => {
								text.push(*c);
							}
							TokenKind::Operator(o) => text.push_str(o),
							TokenKind::Number(n) => text.push_str(n),
							TokenKind::Word(w) | TokenKind::QuotedIdent(w) => text.push_str(w),
							_ => {}
						}
						if depth == 1 && matches!(tok.kind, TokenKind::Punct(',')) {
							// keep commas inside the joined text
						}
					}
					args.push(text);
					if let Some(last) = parts.last_mut() {
						last.push('(');
						last.push_str(&args.join(","));
						last.push(')');
					}
				}
			}
			if !parts.is_empty() {
				type_name = Some(parts.join(" "));
			}
		}
		let mut constraints = Vec::new();
		loop {
			if self.at_punct(',') || self.at_punct(')') || self.at_eof() {
				break;
			}
			if self.at_kw("CONSTRAINT") {
				self.bump();
				let cname = self.parse_ident_strict()?;
				let inner = self.parse_column_constraint()?;
				constraints.push(ColumnConstraint::Named { name: cname, inner: Box::new(inner) });
			} else if self.is_column_constraint_start() {
				constraints.push(self.parse_column_constraint()?);
			} else {
				break;
			}
		}
		Ok(ColumnDef { name, type_name, constraints })
	}

	fn is_column_type_start(&self) -> bool {
		match self.peek_kind() {
			TokenKind::Word(w) => !is_column_constraint_word(w),
			_ => false,
		}
	}

	fn is_type_word(&self) -> bool {
		match self.peek_kind() {
			TokenKind::Word(w) => !is_column_constraint_word(w),
			_ => false,
		}
	}

	fn is_column_constraint_start(&self) -> bool {
		match self.peek_kind() {
			TokenKind::Word(w) => is_column_constraint_word(w),
			_ => false,
		}
	}

	fn parse_column_constraint(&mut self) -> Result<ColumnConstraint, ParseError> {
		if self.eat_kw("PRIMARY") {
			self.expect_kw("KEY")?;
			let direction = if self.eat_kw("ASC") {
				Some(SortDirection::Asc)
			} else if self.eat_kw("DESC") {
				Some(SortDirection::Desc)
			} else {
				None
			};
			let mut autoincrement = false;
			loop {
				if self.eat_kw("AUTOINCREMENT") {
					autoincrement = true;
				} else if self.eat_kw("ON") {
					self.expect_kw("CONFLICT")?;
					let _ = self.parse_conflict_action()?;
				} else {
					break;
				}
			}
			return Ok(ColumnConstraint::PrimaryKey { direction, autoincrement });
		}
		if self.eat_kw("NOT") {
			self.expect_kw("NULL")?;
			self.skip_on_conflict()?;
			return Ok(ColumnConstraint::NotNull);
		}
		if self.eat_kw("NULL") {
			return Ok(ColumnConstraint::Null);
		}
		if self.eat_kw("UNIQUE") {
			self.skip_on_conflict()?;
			return Ok(ColumnConstraint::Unique);
		}
		if self.eat_kw("DEFAULT") {
			let expr = self.parse_expr()?;
			return Ok(ColumnConstraint::Default(expr));
		}
		if self.eat_kw("COLLATE") {
			let collation = self.parse_ident_strict()?;
			return Ok(ColumnConstraint::Collate(collation));
		}
		if self.eat_kw("CHECK") {
			self.expect_punct('(')?;
			let expr = self.parse_expr()?;
			self.expect_punct(')')?;
			return Ok(ColumnConstraint::Check(expr));
		}
		if self.eat_kw("REFERENCES") {
			let references = self.parse_foreign_key_ref()?;
			return Ok(ColumnConstraint::References(references));
		}
		if self.eat_kw("GENERATED") {
			self.expect_kw("ALWAYS")?;
			self.expect_kw("AS")?;
			self.expect_punct('(')?;
			let expr = self.parse_expr()?;
			self.expect_punct(')')?;
			let stored = if self.eat_kw("STORED") {
				true
			} else {
				self.eat_kw("VIRTUAL");
				false
			};
			return Ok(ColumnConstraint::Generated { expr, stored });
		}
		if self.eat_kw("AS") {
			self.expect_punct('(')?;
			let expr = self.parse_expr()?;
			self.expect_punct(')')?;
			let stored = if self.eat_kw("STORED") {
				true
			} else {
				self.eat_kw("VIRTUAL");
				false
			};
			return Ok(ColumnConstraint::Generated { expr, stored });
		}
		Err(self.error(format!(
			"expected column constraint, found {}",
			self.peek_kind().describe()
		)))
	}

	fn skip_on_conflict(&mut self) -> Result<(), ParseError> {
		if self.eat_kw("ON") {
			self.expect_kw("CONFLICT")?;
			let _ = self.parse_conflict_action()?;
		}
		Ok(())
	}

	fn parse_foreign_key_ref(&mut self) -> Result<ForeignKeyRef, ParseError> {
		let table = self.parse_table_name()?;
		let mut columns = Vec::new();
		if self.eat_punct('(') {
			columns = self.parse_ident_list()?;
			self.expect_punct(')')?;
		}
		let mut on_delete = None;
		let mut on_update = None;
		loop {
			if self.eat_kw("ON") {
				if self.eat_kw("DELETE") {
					on_delete = Some(self.parse_fk_action()?);
				} else if self.eat_kw("UPDATE") {
					on_update = Some(self.parse_fk_action()?);
				} else {
					return Err(self.error("expected DELETE or UPDATE after ON"));
				}
			} else if self.eat_kw("MATCH") {
				let _ = self.parse_ident_strict()?;
			} else if self.eat_kw("DEFERRABLE") {
				if self.eat_kw("INITIALLY") {
					let _ = self.eat_kw("DEFERRED") || self.eat_kw("IMMEDIATE");
				}
			} else if self.eat_kw("NOT") && self.peek_n_kw(0, "DEFERRABLE") {
				let _ = self.parse_ident_strict()?;
				if self.eat_kw("INITIALLY") {
					let _ = self.eat_kw("DEFERRED") || self.eat_kw("IMMEDIATE");
				}
			} else {
				break;
			}
		}
		Ok(ForeignKeyRef { table, columns, on_delete, on_update })
	}

	fn parse_fk_action(&mut self) -> Result<ForeignKeyAction, ParseError> {
		if self.eat_kw("SET") {
			if self.eat_kw("NULL") {
				Ok(ForeignKeyAction::SetNull)
			} else if self.eat_kw("DEFAULT") {
				Ok(ForeignKeyAction::SetDefault)
			} else {
				Err(self.error("expected NULL or DEFAULT after SET"))
			}
		} else if self.eat_kw("CASCADE") {
			Ok(ForeignKeyAction::Cascade)
		} else if self.eat_kw("RESTRICT") {
			Ok(ForeignKeyAction::Restrict)
		} else if self.eat_kw("NO") {
			self.expect_kw("ACTION")?;
			Ok(ForeignKeyAction::NoAction)
		} else {
			Err(self.error("expected foreign key action"))
		}
	}

	fn parse_table_constraint(&mut self) -> Result<TableConstraint, ParseError> {
		if self.eat_kw("CONSTRAINT") {
			let name = self.parse_ident_strict()?;
			let inner = self.parse_table_constraint()?;
			return Ok(TableConstraint::Named { name, inner: Box::new(inner) });
		}
		if self.eat_kw("PRIMARY") {
			self.expect_kw("KEY")?;
			self.expect_punct('(')?;
			let columns = self.parse_indexed_columns()?;
			self.expect_punct(')')?;
			self.skip_on_conflict()?;
			return Ok(TableConstraint::PrimaryKey { columns });
		}
		if self.eat_kw("UNIQUE") {
			self.expect_punct('(')?;
			let columns = self.parse_indexed_columns()?;
			self.expect_punct(')')?;
			self.skip_on_conflict()?;
			return Ok(TableConstraint::Unique { columns });
		}
		if self.eat_kw("CHECK") {
			self.expect_punct('(')?;
			let expr = self.parse_expr()?;
			self.expect_punct(')')?;
			return Ok(TableConstraint::Check(expr));
		}
		if self.eat_kw("FOREIGN") {
			self.expect_kw("KEY")?;
			self.expect_punct('(')?;
			let columns = self.parse_ident_list()?;
			self.expect_punct(')')?;
			self.expect_kw("REFERENCES")?;
			let references = self.parse_foreign_key_ref()?;
			return Ok(TableConstraint::ForeignKey { columns, references });
		}
		Err(self.error(format!("expected table constraint, found {}", self.peek_kind().describe())))
	}

	fn parse_indexed_columns(&mut self) -> Result<Vec<IndexedColumn>, ParseError> {
		let mut columns = Vec::new();
		loop {
			let expr = self.parse_expr()?;
			// A postfix COLLATE on an indexed column is metadata of the
			// indexed column itself, not an expression wrapper: lift it into
			// the collate field so CREATE INDEX and table PRIMARY KEY/UNIQUE
			// constraints record it in the slot consumers inspect.
			let (expr, collate) = match expr {
				Expr::Collate { expr, collation } => (*expr, Some(collation)),
				other => (other, None),
			};
			let direction = if self.eat_kw("ASC") {
				Some(SortDirection::Asc)
			} else if self.eat_kw("DESC") {
				Some(SortDirection::Desc)
			} else {
				None
			};
			columns.push(IndexedColumn { expr, collate, direction });
			if !self.eat_punct(',') {
				break;
			}
		}
		Ok(columns)
	}

	fn parse_create_index(&mut self, unique: bool) -> Result<Statement, ParseError> {
		let if_not_exists = self.parse_if_not_exists();
		let name = self.parse_table_name()?;
		self.expect_kw("ON")?;
		let table = self.parse_table_name()?;
		self.expect_punct('(')?;
		let columns = self.parse_indexed_columns()?;
		self.expect_punct(')')?;
		let where_clause = if self.eat_kw("WHERE") { Some(self.parse_expr()?) } else { None };
		Ok(Statement::CreateIndex(CreateIndex {
			unique,
			if_not_exists,
			name,
			table,
			columns,
			where_clause,
		}))
	}

	fn parse_create_view(&mut self, temporary: bool) -> Result<Statement, ParseError> {
		let if_not_exists = self.parse_if_not_exists();
		let name = self.parse_table_name()?;
		let mut columns = Vec::new();
		if self.eat_punct('(') {
			columns = self.parse_ident_list()?;
			self.expect_punct(')')?;
		}
		self.expect_kw("AS")?;
		let select = self.parse_select()?;
		Ok(Statement::CreateView(CreateView {
			temporary,
			if_not_exists,
			name,
			columns,
			select: Box::new(select),
		}))
	}

	fn parse_create_virtual_table(&mut self) -> Result<Statement, ParseError> {
		let if_not_exists = self.parse_if_not_exists();
		let name = self.parse_table_name()?;
		self.expect_kw("USING")?;
		let module = self.parse_ident_strict()?;
		let mut args = Vec::new();
		if self.eat_punct('(') {
			let mut depth = 1usize;
			let mut current = Vec::new();
			while depth > 0 {
				let tok = self.bump();
				match &tok.kind {
					TokenKind::Eof => return Err(self.error("unterminated virtual table arguments")),
					TokenKind::Punct('(') => {
						depth += 1;
						current.push("(".to_string());
					}
					TokenKind::Punct(')') => {
						depth -= 1;
						if depth > 0 {
							current.push(")".to_string());
						}
					}
					TokenKind::Punct(',') if depth == 1 => {
						if !current.is_empty() {
							args.push(current.join(" "));
							current.clear();
						}
					}
					TokenKind::Punct(c) => current.push(c.to_string()),
					TokenKind::Operator(o) => current.push(o.clone()),
					TokenKind::Number(n) => current.push(n.clone()),
					TokenKind::String(s) => current.push(format!("'{s}'")),
					TokenKind::Word(w) | TokenKind::QuotedIdent(w) => current.push(w.clone()),
					TokenKind::Blob(b) => current.push(format!("x'{b}'")),
					TokenKind::Parameter(p) => current.push(p.clone()),
				}
			}
			if !current.is_empty() {
				args.push(current.join(" "));
			}
		}
		Ok(Statement::CreateVirtualTable(CreateVirtualTable { if_not_exists, name, module, args }))
	}

	fn parse_drop(&mut self) -> Result<Statement, ParseError> {
		let kind = if self.eat_kw("TABLE") {
			DropKind::Table
		} else if self.eat_kw("INDEX") {
			DropKind::Index
		} else if self.eat_kw("VIEW") {
			DropKind::View
		} else if self.eat_kw("TRIGGER") {
			DropKind::Trigger
		} else {
			return Err(self.error(format!("expected TABLE, INDEX, VIEW or TRIGGER after DROP, found {}", self.peek_kind().describe())));
		};
		let if_exists = self.parse_if_exists();
		let mut names = Vec::new();
		if !matches!(self.peek_kind(), TokenKind::Eof | TokenKind::Punct(';')) {
			loop {
				names.push(self.parse_table_name()?);
				if !self.eat_punct(',') {
					break;
				}
			}
		}
		if names.is_empty() {
			return Err(self.error(format!(
				"expected a name after DROP {kind:?}, found {}",
				self.peek_kind().describe()
			)));
		}
		Ok(Statement::Drop(DropStatement { kind, if_exists, names }))
	}

	fn parse_alter(&mut self) -> Result<Statement, ParseError> {
		self.expect_kw("TABLE")?;
		let table = self.parse_table_name()?;
		let action = if self.eat_kw("ADD") {
			let _ = self.eat_kw("COLUMN");
			AlterAction::AddColumn(self.parse_column_def()?)
		} else if self.eat_kw("RENAME") {
			if self.eat_kw("TO") {
				AlterAction::RenameTo(self.parse_ident_strict()?)
			} else if self.eat_kw("COLUMN") {
				let old = self.parse_ident_strict()?;
				self.expect_kw("TO")?;
				let new = self.parse_ident_strict()?;
				AlterAction::RenameColumn { old, new }
			} else {
				return Err(self.error("expected TO or COLUMN after RENAME"));
			}
		} else if self.eat_kw("DROP") {
			let _ = self.eat_kw("COLUMN");
			AlterAction::DropColumn(self.parse_ident_strict()?)
		} else {
			return Err(self.error(format!("unsupported ALTER TABLE action {}", self.peek_kind().describe())));
		};
		Ok(Statement::AlterTable(AlterTable { table, action }))
	}

	// ---- PRAGMA, EXPLAIN, transactions, maintenance --------------------

	fn parse_pragma(&mut self) -> Result<Statement, ParseError> {
		let (schema, name) = self.parse_qualified_name()?;
		let value = if self.eat_op("=") {
			Some(PragmaValue::Assign(self.parse_expr()?))
		} else if self.eat_punct('(') {
			let mut args = Vec::new();
			if !self.at_punct(')') {
				args = self.parse_expr_list()?;
			}
			self.expect_punct(')')?;
			Some(PragmaValue::Call(args))
		} else {
			None
		};
		Ok(Statement::Pragma(PragmaStatement { schema, name, value }))
	}

	fn parse_explain(&mut self) -> Result<Statement, ParseError> {
		let mut query_plan = false;
		if self.eat_kw("QUERY") {
			self.expect_kw("PLAN")?;
			query_plan = true;
		}
		let statement = self.parse_statement()?;
		Ok(Statement::Explain { query_plan, statement: Box::new(statement) })
	}

	fn parse_transaction(&mut self) -> Result<Statement, ParseError> {
		let stmt = if self.eat_kw("BEGIN") {
			let mode = if self.eat_kw("DEFERRED") {
				Some(TransactionMode::Deferred)
			} else if self.eat_kw("IMMEDIATE") {
				Some(TransactionMode::Immediate)
			} else if self.eat_kw("EXCLUSIVE") {
				Some(TransactionMode::Exclusive)
			} else {
				None
			};
			let _ = self.eat_kw("TRANSACTION");
			TransactionStatement::Begin { mode }
		} else if self.eat_kw("COMMIT") || self.eat_kw("END") {
			let _ = self.eat_kw("TRANSACTION");
			TransactionStatement::Commit
		} else if self.eat_kw("ROLLBACK") {
			let _ = self.eat_kw("TRANSACTION");
			let to = if self.eat_kw("TO") {
				let _ = self.eat_kw("SAVEPOINT");
				Some(self.parse_ident_strict()?)
			} else {
				None
			};
			TransactionStatement::Rollback { to }
		} else if self.eat_kw("SAVEPOINT") {
			TransactionStatement::Savepoint(self.parse_ident_strict()?)
		} else if self.eat_kw("RELEASE") {
			let _ = self.eat_kw("SAVEPOINT");
			TransactionStatement::Release(self.parse_ident_strict()?)
		} else {
			return Err(self.error("expected transaction statement"));
		};
		Ok(Statement::Transaction(stmt))
	}

	fn parse_maintenance(&mut self) -> Result<Statement, ParseError> {
		let stmt = if self.eat_kw("VACUUM") {
			let schema = if !self.at_kw("INTO") && !matches!(self.peek_kind(), TokenKind::Eof | TokenKind::Punct(';')) {
				Some(self.parse_ident_strict()?)
			} else {
				None
			};
			let into = if self.eat_kw("INTO") { Some(self.parse_expr()?) } else { None };
			MaintenanceStatement::Vacuum { schema, into }
		} else if self.eat_kw("ANALYZE") {
			let target = if !matches!(self.peek_kind(), TokenKind::Eof | TokenKind::Punct(';')) {
				Some(self.parse_ident_strict()?)
			} else {
				None
			};
			MaintenanceStatement::Analyze(target)
		} else if self.eat_kw("REINDEX") {
			let target = if !matches!(self.peek_kind(), TokenKind::Eof | TokenKind::Punct(';')) {
				Some(self.parse_ident_strict()?)
			} else {
				None
			};
			MaintenanceStatement::Reindex(target)
		} else if self.eat_kw("ATTACH") {
			let _ = self.eat_kw("DATABASE");
			let target = self.parse_expr()?;
			self.expect_kw("AS")?;
			let name = self.parse_ident_strict()?;
			MaintenanceStatement::Attach { target, name }
		} else if self.eat_kw("DETACH") {
			let _ = self.eat_kw("DATABASE");
			MaintenanceStatement::Detach(self.parse_ident_strict()?)
		} else {
			return Err(self.error("expected maintenance statement"));
		};
		Ok(Statement::Maintenance(stmt))
	}

	// ---- expressions ---------------------------------------------------

	fn parse_expr(&mut self) -> Result<Expr, ParseError> {
		self.parse_or()
	}

	fn parse_or(&mut self) -> Result<Expr, ParseError> {
		let mut left = self.parse_and()?;
		while self.eat_kw("OR") {
			let right = self.parse_and()?;
			left = Expr::Binary { left: Box::new(left), op: BinaryOp::Or, right: Box::new(right) };
		}
		Ok(left)
	}

	fn parse_and(&mut self) -> Result<Expr, ParseError> {
		let mut left = self.parse_not()?;
		while self.eat_kw("AND") {
			let right = self.parse_not()?;
			left = Expr::Binary { left: Box::new(left), op: BinaryOp::And, right: Box::new(right) };
		}
		Ok(left)
	}

	fn parse_not(&mut self) -> Result<Expr, ParseError> {
		if self.eat_kw("NOT") {
			let expr = self.parse_not()?;
			return Ok(Expr::Unary { op: UnaryOp::Not, expr: Box::new(expr) });
		}
		self.parse_comparison()
	}

	fn parse_comparison(&mut self) -> Result<Expr, ParseError> {
		let mut left = self.parse_bit_or()?;
		loop {
			if let Some(op) = self.comparison_op() {
				self.bump();
				let right = self.parse_bit_or()?;
				left = Expr::Binary { left: Box::new(left), op, right: Box::new(right) };
				continue;
			}
			if self.at_kw("IS") {
				self.bump();
				let negated = self.eat_kw("NOT");
				if self.eat_kw("NULL") {
					left = Expr::IsNull { expr: Box::new(left), negated };
				} else {
					let right = self.parse_bit_or()?;
					left = Expr::Is { left: Box::new(left), right: Box::new(right), negated };
				}
				continue;
			}
			if self.at_kw("ISNULL") {
				self.bump();
				left = Expr::IsNull { expr: Box::new(left), negated: false };
				continue;
			}
			if self.at_kw("NOTNULL") {
				self.bump();
				left = Expr::IsNull { expr: Box::new(left), negated: true };
				continue;
			}
			let negated = if self.at_kw("NOT") && self.next_is_comparison_suffix() {
				self.bump();
				true
			} else {
				false
			};
			if self.at_kw("IN") {
				self.bump();
				left = self.parse_in_suffix(left, negated)?;
				continue;
			}
			if let Some(op) = self.peek_like_op() {
				self.bump();
				let pattern = self.parse_bit_or()?;
				let escape = if self.eat_kw("ESCAPE") {
					Some(Box::new(self.parse_bit_or()?))
				} else {
					None
				};
				left = Expr::Like {
					expr: Box::new(left),
					pattern: Box::new(pattern),
					escape,
					op,
					negated,
				};
				continue;
			}
			if self.at_kw("BETWEEN") {
				self.bump();
				let low = self.parse_bit_or()?;
				self.expect_kw("AND")?;
				let high = self.parse_bit_or()?;
				left = Expr::Between {
					expr: Box::new(left),
					low: Box::new(low),
					high: Box::new(high),
					negated,
				};
				continue;
			}
			if negated {
				return Err(self.error("expected IN, LIKE, GLOB, REGEXP, MATCH or BETWEEN after NOT"));
			}
			break;
		}
		Ok(left)
	}

	fn comparison_op(&self) -> Option<BinaryOp> {
		match self.peek_kind() {
			TokenKind::Operator(o) => match o.as_str() {
				"=" | "==" => Some(BinaryOp::Eq),
				"!=" | "<>" => Some(BinaryOp::Ne),
				"<" => Some(BinaryOp::Lt),
				"<=" => Some(BinaryOp::Le),
				">" => Some(BinaryOp::Gt),
				">=" => Some(BinaryOp::Ge),
				_ => None,
			},
			_ => None,
		}
	}

	fn next_is_comparison_suffix(&self) -> bool {
		self.peek_n_kw(1, "IN")
			|| self.peek_n_kw(1, "LIKE")
			|| self.peek_n_kw(1, "GLOB")
			|| self.peek_n_kw(1, "REGEXP")
			|| self.peek_n_kw(1, "MATCH")
			|| self.peek_n_kw(1, "BETWEEN")
	}

	fn peek_like_op(&self) -> Option<LikeOp> {
		if self.at_kw("LIKE") {
			Some(LikeOp::Like)
		} else if self.at_kw("GLOB") {
			Some(LikeOp::Glob)
		} else if self.at_kw("REGEXP") {
			Some(LikeOp::Regexp)
		} else if self.at_kw("MATCH") {
			Some(LikeOp::Match)
		} else {
			None
		}
	}

	fn parse_in_suffix(&mut self, left: Expr, negated: bool) -> Result<Expr, ParseError> {
		if self.eat_punct('(') {
			if self.at_kw("SELECT") || self.at_kw("WITH") {
				let query = self.parse_select()?;
				self.expect_punct(')')?;
				return Ok(Expr::InSubquery {
					expr: Box::new(left),
					query: Box::new(query),
					negated,
				});
			}
			let mut list = Vec::new();
			if !self.at_punct(')') {
				list = self.parse_expr_list()?;
			}
			self.expect_punct(')')?;
			return Ok(Expr::InList { expr: Box::new(left), list, negated });
		}
		let (schema, name) = self.parse_qualified_name()?;
		Ok(Expr::InTable {
			expr: Box::new(left),
			table: TableSource::Table { schema, name },
			negated,
		})
	}

	fn parse_bit_or(&mut self) -> Result<Expr, ParseError> {
		let mut left = self.parse_bit_and()?;
		while self.at_op("|") {
			self.bump();
			let right = self.parse_bit_and()?;
			left = Expr::Binary { left: Box::new(left), op: BinaryOp::BitOr, right: Box::new(right) };
		}
		Ok(left)
	}

	fn parse_bit_and(&mut self) -> Result<Expr, ParseError> {
		let mut left = self.parse_shift()?;
		while self.at_op("&") {
			self.bump();
			let right = self.parse_shift()?;
			left = Expr::Binary { left: Box::new(left), op: BinaryOp::BitAnd, right: Box::new(right) };
		}
		Ok(left)
	}

	fn parse_shift(&mut self) -> Result<Expr, ParseError> {
		let mut left = self.parse_add()?;
		loop {
			let op = if self.at_op("<<") {
				Some(BinaryOp::ShiftLeft)
			} else if self.at_op(">>") {
				Some(BinaryOp::ShiftRight)
			} else {
				None
			};
			let Some(op) = op else { break };
			self.bump();
			let right = self.parse_add()?;
			left = Expr::Binary { left: Box::new(left), op, right: Box::new(right) };
		}
		Ok(left)
	}

	fn parse_add(&mut self) -> Result<Expr, ParseError> {
		let mut left = self.parse_mul()?;
		loop {
			let op = if self.at_op("+") {
				Some(BinaryOp::Add)
			} else if self.at_op("-") {
				Some(BinaryOp::Sub)
			} else {
				None
			};
			let Some(op) = op else { break };
			self.bump();
			let right = self.parse_mul()?;
			left = Expr::Binary { left: Box::new(left), op, right: Box::new(right) };
		}
		Ok(left)
	}

	fn parse_mul(&mut self) -> Result<Expr, ParseError> {
		let mut left = self.parse_concat()?;
		loop {
			let op = if self.at_op("*") {
				Some(BinaryOp::Mul)
			} else if self.at_op("/") {
				Some(BinaryOp::Div)
			} else if self.at_op("%") {
				Some(BinaryOp::Mod)
			} else {
				None
			};
			let Some(op) = op else { break };
			self.bump();
			let right = self.parse_concat()?;
			left = Expr::Binary { left: Box::new(left), op, right: Box::new(right) };
		}
		Ok(left)
	}

	fn parse_concat(&mut self) -> Result<Expr, ParseError> {
		let mut left = self.parse_unary()?;
		while self.at_op("||") {
			self.bump();
			let right = self.parse_unary()?;
			left = Expr::Binary { left: Box::new(left), op: BinaryOp::Concat, right: Box::new(right) };
		}
		Ok(left)
	}

	fn parse_unary(&mut self) -> Result<Expr, ParseError> {
		if self.at_op("-") {
			self.bump();
			let expr = self.parse_unary()?;
			return Ok(Expr::Unary { op: UnaryOp::Neg, expr: Box::new(expr) });
		}
		if self.at_op("+") {
			self.bump();
			let expr = self.parse_unary()?;
			return Ok(Expr::Unary { op: UnaryOp::Pos, expr: Box::new(expr) });
		}
		if self.at_op("~") {
			self.bump();
			let expr = self.parse_unary()?;
			return Ok(Expr::Unary { op: UnaryOp::BitNot, expr: Box::new(expr) });
		}
		if self.at_kw("NOT") {
			self.bump();
			let expr = self.parse_unary()?;
			return Ok(Expr::Unary { op: UnaryOp::Not, expr: Box::new(expr) });
		}
		let mut expr = self.parse_primary()?;
		while self.eat_kw("COLLATE") {
			let collation = self.parse_ident_strict()?;
			expr = Expr::Collate { expr: Box::new(expr), collation };
		}
		Ok(expr)
	}

	fn parse_primary(&mut self) -> Result<Expr, ParseError> {
		let tok = self.peek().clone();
		match tok.kind {
			TokenKind::Number(text) => {
				self.bump();
				if text.starts_with("0x") || text.starts_with("0X") {
					let value = i64::from_str_radix(&text[2..], 16)
						.map_err(|_| self.error(format!("invalid hex literal `{text}`")))?;
					Ok(Expr::Literal(Literal::Integer(value)))
				} else if text.contains('.') || text.contains('e') || text.contains('E') {
					Ok(Expr::Literal(Literal::Real(text)))
				} else {
					let value: i64 = text
						.parse()
						.map_err(|_| self.error(format!("invalid integer literal `{text}`")))?;
					Ok(Expr::Literal(Literal::Integer(value)))
				}
			}
			TokenKind::String(s) => {
				self.bump();
				Ok(Expr::Literal(Literal::String(s)))
			}
			TokenKind::Blob(b) => {
				self.bump();
				Ok(Expr::Literal(Literal::Blob(b)))
			}
			TokenKind::Parameter(p) => {
				self.bump();
				Ok(Expr::Parameter(p))
			}
			TokenKind::QuotedIdent(name) => {
				self.bump();
				Ok(self.finish_column(name))
			}
			TokenKind::Punct('(') => {
				self.bump();
				if self.at_kw("SELECT") || self.at_kw("WITH") {
					let query = self.parse_select()?;
					self.expect_punct(')')?;
					return Ok(Expr::Subquery(Box::new(query)));
				}
				let first = self.parse_expr()?;
				if self.eat_punct(',') {
					let mut items = vec![first];
					loop {
						items.push(self.parse_expr()?);
						if !self.eat_punct(',') {
							break;
						}
					}
					self.expect_punct(')')?;
					Ok(Expr::RowValue(items))
				} else {
					self.expect_punct(')')?;
					Ok(first)
				}
			}
			TokenKind::Word(word) => {
				// NULL / TRUE / FALSE / CURRENT_* constants.
				if word.eq_ignore_ascii_case("NULL") {
					self.bump();
					return Ok(Expr::Literal(Literal::Null));
				}
				if word.eq_ignore_ascii_case("TRUE") {
					self.bump();
					return Ok(Expr::Literal(Literal::True));
				}
				if word.eq_ignore_ascii_case("FALSE") {
					self.bump();
					return Ok(Expr::Literal(Literal::False));
				}
				if word.eq_ignore_ascii_case("CURRENT_TIMESTAMP")
					|| word.eq_ignore_ascii_case("CURRENT_DATE")
					|| word.eq_ignore_ascii_case("CURRENT_TIME")
				{
					self.bump();
					return Ok(Expr::Literal(Literal::Keyword(word.to_ascii_uppercase())));
				}
				if word.eq_ignore_ascii_case("CASE") {
					self.bump();
					return self.parse_case();
				}
				if word.eq_ignore_ascii_case("CAST") && matches!(self.peek_n(1).kind, TokenKind::Punct('(')) {
					self.bump();
					self.bump();
					let expr = self.parse_expr()?;
					self.expect_kw("AS")?;
					let type_name = self.parse_cast_type();
					self.expect_punct(')')?;
					return Ok(Expr::Cast { expr: Box::new(expr), type_name });
				}
				if word.eq_ignore_ascii_case("EXISTS") && matches!(self.peek_n(1).kind, TokenKind::Punct('(')) {
					self.bump();
					self.bump();
					let query = self.parse_select()?;
					self.expect_punct(')')?;
					return Ok(Expr::Exists(Box::new(query)));
				}
				if is_expr_stop_word(&word) {
					return Err(self.error(format!("expected expression, found `{word}`")));
				}
				self.bump();
				// Function call: name(...)
				if self.at_punct('(') {
					self.bump();
					let mut distinct = false;
					let mut args = Vec::new();
					if self.at_punct(')') {
						// no arguments
					} else if self.at_op("*") && matches!(self.peek_n(1).kind, TokenKind::Punct(')')) {
						self.bump();
						args.push(FunctionArg::Star);
					} else {
						if self.eat_kw("DISTINCT") {
							distinct = true;
						} else {
							self.eat_kw("ALL");
						}
						loop {
							args.push(FunctionArg::Expr(self.parse_expr()?));
							if !self.eat_punct(',') {
								break;
							}
						}
					}
					self.expect_punct(')')?;
					let window = if self.eat_kw("OVER") {
						Some(self.parse_window_spec()?)
					} else {
						None
					};
					return Ok(Expr::Function(FunctionCall { name: word, distinct, args, window }));
				}
				Ok(self.finish_column(word))
			}
			other => Err(self.error(format!("expected expression, found {}", other.describe()))),
		}
	}

	fn parse_window_spec(&mut self) -> Result<WindowSpec, ParseError> {
		self.expect_punct('(')?;
		let mut partition_by = Vec::new();
		let mut order_by = Vec::new();
		if self.eat_kw("PARTITION") {
			self.expect_kw("BY")?;
			loop {
				partition_by.push(self.parse_expr()?);
				if !self.eat_punct(',') {
					break;
				}
			}
		}
		if self.eat_kw("ORDER") {
			self.expect_kw("BY")?;
			order_by = self.parse_order_by_list()?;
		}
		if self.at_kw("ROWS") || self.at_kw("RANGE") || self.at_kw("GROUPS") {
			return Err(self.unsupported("window frame clause (ROWS/RANGE/GROUPS)"));
		}
		self.expect_punct(')')?;
		Ok(WindowSpec { partition_by, order_by })
	}

	fn finish_column(&mut self, first: String) -> Expr {
		if self.eat_punct('.') {
			if let Ok(second) = self.parse_ident_strict() {
				if self.eat_punct('.') {
					if let Ok(third) = self.parse_ident_strict() {
						return Expr::Column { table: Some(format!("{first}.{second}")), name: third };
					}
				}
				return Expr::Column { table: Some(first), name: second };
			}
		}
		Expr::Column { table: None, name: first }
	}

	fn parse_case(&mut self) -> Result<Expr, ParseError> {
		let operand = if !self.at_kw("WHEN") { Some(Box::new(self.parse_expr()?)) } else { None };
		let mut whens = Vec::new();
		while self.eat_kw("WHEN") {
			let condition = self.parse_expr()?;
			self.expect_kw("THEN")?;
			let result = self.parse_expr()?;
			whens.push((condition, result));
		}
		if whens.is_empty() {
			return Err(self.error("CASE needs at least one WHEN"));
		}
		let else_expr = if self.eat_kw("ELSE") {
			Some(Box::new(self.parse_expr()?))
		} else {
			None
		};
		self.expect_kw("END")?;
		Ok(Expr::Case { operand, whens, else_expr })
	}

	fn parse_cast_type(&mut self) -> String {
		let mut parts: Vec<String> = Vec::new();
		let mut depth = 0usize;
		loop {
			if depth == 0 && (self.at_punct(')') || self.at_eof()) {
				break;
			}
			let tok = self.bump();
			match tok.kind {
				TokenKind::Word(w) | TokenKind::QuotedIdent(w) => {
					if let Some(last) = parts.last_mut() {
						if last.ends_with('(') {
							last.push_str(&w);
						} else {
							parts.push(w);
						}
					} else {
						parts.push(w);
					}
				}
				TokenKind::Punct('(') => {
					depth += 1;
					if let Some(last) = parts.last_mut() {
						last.push('(');
					}
				}
				TokenKind::Punct(')') => {
					depth = depth.saturating_sub(1);
					if let Some(last) = parts.last_mut() {
						last.push(')');
					}
				}
				TokenKind::Punct(c) => {
					if let Some(last) = parts.last_mut() {
						last.push(c);
					}
				}
				TokenKind::Number(n) => {
					if let Some(last) = parts.last_mut() {
						last.push_str(&n);
					}
				}
				_ => {}
			}
		}
		parts.join(" ")
	}
}

fn is_column_constraint_word(word: &str) -> bool {
	matches!(
		word.to_ascii_uppercase().as_str(),
		"CONSTRAINT"
			| "PRIMARY"
			| "KEY"
			| "NOT"
			| "NULL"
			| "UNIQUE"
			| "DEFAULT"
			| "COLLATE"
			| "CHECK"
			| "REFERENCES"
			| "GENERATED"
			| "AS"
			| "AUTOINCREMENT"
	)
}

fn is_stop_word(word: &str) -> bool {
	matches!(
		word.to_ascii_uppercase().as_str(),
		"FROM"
			| "WHERE"
			| "GROUP"
			| "HAVING"
			| "ORDER"
			| "LIMIT"
			| "OFFSET"
			| "UNION"
			| "INTERSECT"
			| "EXCEPT"
			| "JOIN"
			| "INNER"
			| "LEFT"
			| "RIGHT"
			| "FULL"
			| "CROSS"
			| "NATURAL"
			| "ON"
			| "USING"
			| "SET"
			| "VALUES"
			| "RETURNING"
			| "WHEN"
			| "THEN"
			| "ELSE"
			| "END"
			| "ASC"
			| "DESC"
			| "NULLS"
			| "COLLATE"
			| "BETWEEN"
			| "IN"
			| "LIKE"
			| "GLOB"
			| "REGEXP"
			| "MATCH"
			| "IS"
			| "ISNULL"
			| "NOTNULL"
			| "AND"
			| "OR"
			| "AS"
			| "INDEXED"
			| "NOT"
			| "ESCAPE"
	)
}

fn is_table_alias_stop(word: &str) -> bool {
	is_stop_word(word) || matches!(word.to_ascii_uppercase().as_str(), "WITHOUT" | "STRICT")
}

fn is_expr_stop_word(word: &str) -> bool {
	matches!(
		word.to_ascii_uppercase().as_str(),
		"FROM"
			| "WHERE"
			| "GROUP"
			| "HAVING"
			| "ORDER"
			| "LIMIT"
			| "OFFSET"
			| "UNION"
			| "INTERSECT"
			| "EXCEPT"
			| "JOIN"
			| "INNER"
			| "LEFT"
			| "RIGHT"
			| "FULL"
			| "CROSS"
			| "NATURAL"
			| "ON"
			| "USING"
			| "SET"
			| "VALUES"
			| "RETURNING"
			| "WHEN"
			| "THEN"
			| "ELSE"
			| "END"
			| "ASC"
			| "DESC"
			| "NULLS"
			| "AS"
			| "BY"
			| "AND"
			| "OR"
			| "IN"
			| "LIKE"
			| "GLOB"
			| "REGEXP"
			| "MATCH"
			| "IS"
			| "BETWEEN"
			| "ESCAPE"
	)
}
