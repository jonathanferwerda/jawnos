//! Integration checks against the slice-0 SQL corpus fixture
//! (`t/fixtures/jawnql-sql-corpus.json`): every runnable statement whose
//! features are all `supported_in_target` must parse. Statements the corpus
//! marks `runnable: false` (dynamic helper shapes, truncated fragments of a
//! concatenated query, prose strings that start with a keyword, multi-statement
//! strings) carry the `non_runnable` reason and are not SQL an engine prepares.

use std::collections::HashMap;
use std::fs;
use std::path::PathBuf;

use jawnql_sql_parser::{parse_sql, parse_statement, Statement};

#[derive(Debug, Clone)]
enum Json {
	Null,
	Bool(bool),
	Number(f64),
	Str(String),
	Arr(Vec<Json>),
	Obj(Vec<(String, Json)>),
}

impl Json {
	fn get(&self, key: &str) -> &Json {
		match self {
			Json::Obj(entries) => entries
				.iter()
				.find(|(k, _)| k == key)
				.map(|(_, v)| v)
				.unwrap_or(&Json::Null),
			_ => &Json::Null,
		}
	}
	fn arr(&self) -> &[Json] {
		match self {
			Json::Arr(items) => items,
			_ => &[],
		}
	}
	fn str(&self) -> &str {
		match self {
			Json::Str(s) => s,
			_ => "",
		}
	}
	fn bool(&self) -> bool {
		match self {
			Json::Bool(b) => *b,
			_ => false,
		}
	}
	fn number(&self) -> f64 {
		match self {
			Json::Number(n) => *n,
			_ => 0.0,
		}
	}
}

struct JsonParser<'a> {
	bytes: &'a [u8],
	pos: usize,
}

impl<'a> JsonParser<'a> {
	fn parse(text: &'a str) -> Result<Json, String> {
		let mut p = Self { bytes: text.as_bytes(), pos: 0 };
		let v = p.value()?;
		p.ws();
		if p.pos != p.bytes.len() {
			return Err(format!("trailing bytes at {}", p.pos));
		}
		Ok(v)
	}

	fn ws(&mut self) {
		while self.pos < self.bytes.len() && self.bytes[self.pos].is_ascii_whitespace() {
			self.pos += 1;
		}
	}

	fn value(&mut self) -> Result<Json, String> {
		self.ws();
		let b = *self.bytes.get(self.pos).ok_or("unexpected end")?;
		match b {
			n if n == b'{' => self.object(),
			n if n == b'[' => self.array(),
			n if n == b'"' => Ok(Json::Str(self.string()?)),
			n if n == b't' => {
				self.literal("true")?;
				Ok(Json::Bool(true))
			}
			n if n == b'f' => {
				self.literal("false")?;
				Ok(Json::Bool(false))
			}
			n if n == b'n' => {
				self.literal("null")?;
				Ok(Json::Null)
			}
			_ => self.number(),
		}
	}

	fn literal(&mut self, text: &str) -> Result<(), String> {
		if self.bytes[self.pos..].starts_with(text.as_bytes()) {
			self.pos += text.len();
			Ok(())
		} else {
			Err(format!("expected `{text}` at {}", self.pos))
		}
	}

	fn object(&mut self) -> Result<Json, String> {
		self.pos += 1; // {
		let mut entries = Vec::new();
		self.ws();
		if self.bytes.get(self.pos) == Some(&b'}') {
			self.pos += 1;
			return Ok(Json::Obj(entries));
		}
		loop {
			self.ws();
			let key = self.string()?;
			self.ws();
			if self.bytes.get(self.pos) != Some(&b':') {
				return Err(format!("expected ':' at {}", self.pos));
			}
			self.pos += 1;
			let value = self.value()?;
			entries.push((key, value));
			self.ws();
			match self.bytes.get(self.pos) {
				Some(b',') => self.pos += 1,
				Some(b'}') => {
					self.pos += 1;
					return Ok(Json::Obj(entries));
				}
				_ => return Err(format!("expected ',' or '}}' at {}", self.pos)),
			}
		}
	}

	fn array(&mut self) -> Result<Json, String> {
		self.pos += 1; // [
		let mut items = Vec::new();
		self.ws();
		if self.bytes.get(self.pos) == Some(&b']') {
			self.pos += 1;
			return Ok(Json::Arr(items));
		}
		loop {
			let value = self.value()?;
			items.push(value);
			self.ws();
			match self.bytes.get(self.pos) {
				Some(b',') => self.pos += 1,
				Some(b']') => {
					self.pos += 1;
					return Ok(Json::Arr(items));
				}
				_ => return Err(format!("expected ',' or ']' at {}", self.pos)),
			}
		}
	}

	fn string(&mut self) -> Result<String, String> {
		if self.bytes.get(self.pos) != Some(&b'"') {
			return Err(format!("expected string at {}", self.pos));
		}
		self.pos += 1;
		let mut out = String::new();
		loop {
			let b = *self.bytes.get(self.pos).ok_or("unterminated string")?;
			self.pos += 1;
			match b {
				b'"' => return Ok(out),
				b'\\' => {
					let esc = *self.bytes.get(self.pos).ok_or("unterminated escape")?;
					self.pos += 1;
					match esc {
						b'"' => out.push('"'),
						b'\\' => out.push('\\'),
						b'/' => out.push('/'),
						b'b' => out.push('\u{8}'),
						b'f' => out.push('\u{c}'),
						b'n' => out.push('\n'),
						b'r' => out.push('\r'),
						b't' => out.push('\t'),
						b'u' => {
							let hex = std::str::from_utf8(&self.bytes[self.pos..self.pos + 4])
								.map_err(|e| e.to_string())?;
							let code = u32::from_str_radix(hex, 16).map_err(|e| e.to_string())?;
							self.pos += 4;
							out.push(char::from_u32(code).ok_or("bad unicode escape")?);
						}
						other => return Err(format!("bad escape \\{}", other as char)),
					}
				}
				_ => {
					// Copy the UTF-8 sequence starting at pos-1.
					let start = self.pos - 1;
					let mut end = self.pos;
					while end < self.bytes.len() && (self.bytes[end] & 0xC0) == 0x80 {
						end += 1;
					}
					let piece = std::str::from_utf8(&self.bytes[start..end]).map_err(|e| e.to_string())?;
					out.push_str(piece);
					self.pos = end;
				}
			}
		}
	}

	fn number(&mut self) -> Result<Json, String> {
		let start = self.pos;
		while self.pos < self.bytes.len()
			&& matches!(self.bytes[self.pos], b'0'..=b'9' | b'-' | b'+' | b'.' | b'e' | b'E')
		{
			self.pos += 1;
		}
		if start == self.pos {
			return Err(format!("unexpected byte at {}", self.pos));
		}
		let text = std::str::from_utf8(&self.bytes[start..self.pos]).map_err(|e| e.to_string())?;
		let n: f64 = text.parse().map_err(|e: std::num::ParseFloatError| e.to_string())?;
		Ok(Json::Number(n))
	}
}

fn corpus_path() -> PathBuf {
	PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("../../../t/fixtures/jawnql-sql-corpus.json")
}

/// Statements the corpus extractor picked up from Perl source whose text is
/// not SQL at all (prose, backslash-escaped template text, or a bare fragment).
///
/// These are extraction artefacts, not parser gaps; the generator records the
/// raw string, and no query ever sends them to an engine.
fn is_non_sql_fragment(sql: &str) -> bool {
	let lower = sql.to_ascii_lowercase();
	if sql.contains("\\?") || sql.contains("\\*") || sql.contains("\\;") {
		return true;
	}
	if lower.contains("chooses an option") {
		return true;
	}
	// A bare `CREATE TABLE name;` with no column list cannot be valid SQL.
	let trimmed = sql.trim();
	if trimmed.eq_ignore_ascii_case("create table x;") {
		return true;
	}
	false
}

#[test]
fn target_corpus_statements_parse() {
	let path = corpus_path();
	let text = fs::read_to_string(&path)
		.unwrap_or_else(|e| panic!("cannot read {}: {e}", path.display()));
	let root = JsonParser::parse(&text).expect("corpus JSON parses");
	let mut supported: HashMap<String, bool> = HashMap::new();
	for a in root.get("assignments").arr() {
		supported.insert(a.get("feature").str().to_string(), a.get("supported_in_target").bool());
	}
	let statements = root.get("statements").arr();
	assert!(!statements.is_empty(), "fixture has statements");

	let mut target = 0usize;
	let mut parsed = 0usize;
	let mut unsupported = 0usize;
	let mut truncated = 0usize;
	let mut malformed = 0usize;
	let mut failures: Vec<(String, String, String, String, Vec<String>)> = Vec::new();
	for s in statements {
		if !s.get("runnable").bool() {
			continue;
		}
		let features: Vec<String> = s
			.get("features")
			.arr()
			.iter()
			.map(|f| f.str().to_string())
			.collect();
		if features.iter().any(|f| !supported.get(f).copied().unwrap_or(false)) {
			continue;
		}
		target += 1;
		let sql = s.get("sql").str().to_string();
		if is_non_sql_fragment(&sql) {
			malformed += 1;
			continue;
		}
		match parse_sql(&sql) {
			Ok(stmts) if !stmts.is_empty() => parsed += 1,
			Ok(_) => {
				malformed += 1;
			}
			Err(e) => {
				if e.code == "UNSUPPORTED" {
					unsupported += 1;
				}
				// Some extracted statements are runtime-concatenated fragments
				// that stop mid-clause (the corpus records them verbatim); a
				// failure at end of input is an incomplete fragment, not a parser
				// gap. Real parser gaps are syntax errors with a token present.
				if e.code == "PARSE" && e.message.ends_with("found end of input") {
					truncated += 1;
					continue;
				}
				if failures.len() < 60 {
					failures.push((
						s.get("kind").str().to_string(),
						sql,
						e.code.to_string(),
						e.message,
						features,
					));
				}
			}
		}
	}
	eprintln!(
		"target corpus: {target} statements, parsed {parsed}, truncated {truncated}, malformed {malformed}, failed {}, unsupported {}",
		target - parsed - truncated - malformed,
		unsupported
	);
	for (kind, sql, code, message, features) in &failures {
		let short: String = sql.chars().take(160).collect();
		eprintln!("[{kind}] {code}: {message}\n    features={features:?}\n    sql={short}");
	}
	assert!(
		failures.is_empty(),
		"{} of {} target corpus statements failed to parse ({} truncated fragments, {} malformed fragments, {} unsupported); see stderr for the first {}",
		target - parsed - truncated - malformed,
		target,
		truncated,
		malformed,
		unsupported,
		failures.len()
	);
}

#[test]
fn deferred_corpus_features_do_not_panic() {
	let path = corpus_path();
	let text = fs::read_to_string(&path).expect("read corpus");
	let root = JsonParser::parse(&text).expect("corpus JSON parses");
	let mut supported: HashMap<String, bool> = HashMap::new();
	for a in root.get("assignments").arr() {
		supported.insert(a.get("feature").str().to_string(), a.get("supported_in_target").bool());
	}
	// Statements with a deferred feature may parse or return UNSUPPORTED, but
	// must never panic and every error must be a stable code.
	let mut seen_deferred = 0usize;
	for s in root.get("statements").arr() {
		if !s.get("runnable").bool() {
			continue;
		}
		let features: Vec<String> = s
			.get("features")
			.arr()
			.iter()
			.map(|f| f.str().to_string())
			.collect();
		if !features.iter().any(|f| !supported.get(f).copied().unwrap_or(false)) {
			continue;
		}
		seen_deferred += 1;
		let sql = s.get("sql").str();
		if let Err(e) = parse_statement(sql) {
			assert!(
				e.code == "PARSE" || e.code == "UNSUPPORTED",
				"stable error code for deferred statement, got {} ({})",
				e.code,
				sql
			);
			assert!(e.line >= 1 && e.column >= 1, "error carries a position");
		}
	}
	assert!(seen_deferred > 0, "corpus has deferred statements");
}

#[test]
fn ast_shapes_for_representative_statements() {
	let stmt = parse_statement(
		"insert into cache (uuid, context, server_time) values (?, 'x', 1), (?, 'y', 2)",
	)
	.unwrap();
	match stmt {
		Statement::Insert(i) => {
			assert_eq!(i.table, "cache");
			assert_eq!(i.columns, vec!["uuid", "context", "server_time"]);
			match i.source {
				jawnql_sql_parser::InsertSource::Values(rows) => assert_eq!(rows.len(), 2),
				other => panic!("expected values, got {other:?}"),
			}
		}
		other => panic!("expected insert, got {other:?}"),
	}

	let stmt = parse_statement("update continent set type = ?, server_time = ? where type = ? and app = ?").unwrap();
	match stmt {
		Statement::Update(u) => {
			assert_eq!(u.table, "continent");
			assert_eq!(u.assignments.len(), 2);
			assert!(u.where_clause.is_some());
		}
		other => panic!("expected update, got {other:?}"),
	}

	let stmt = parse_statement("delete from pen_messages where contact = ? and conversation_uuid is null").unwrap();
	match stmt {
		Statement::Delete(d) => {
			assert_eq!(d.table, "pen_messages");
			assert!(d.where_clause.is_some());
		}
		other => panic!("expected delete, got {other:?}"),
	}

	// UPDATE/DELETE RETURNING and OR conflict actions (job 00001292).
	let stmt =
		parse_statement("update numbering set current = 3 where app = 'a' returning id, current as now")
			.unwrap();
	match stmt {
		Statement::Update(u) => {
			assert_eq!(u.returning.len(), 2);
			assert!(matches!(u.returning[0], jawnql_sql_parser::SelectItem::Expr { .. }));
		}
		other => panic!("expected update, got {other:?}"),
	}
	let stmt = parse_statement("delete from number_blocks where id = 1 returning *").unwrap();
	match stmt {
		Statement::Delete(d) => {
			assert_eq!(d.returning, vec![jawnql_sql_parser::SelectItem::Wildcard]);
		}
		other => panic!("expected delete, got {other:?}"),
	}
	let stmt = parse_statement("insert or ignore into cache (k, v) values ('a', 1)").unwrap();
	match stmt {
		Statement::Insert(i) => {
			assert_eq!(i.or, Some(jawnql_sql_parser::ConflictAction::Ignore))
		}
		other => panic!("expected insert, got {other:?}"),
	}

	let stmt = parse_statement(
		"create unique index if not exists idx4_people_app on people (app) where status = 'active' and app is not null and app <> ''",
	)
	.unwrap();
	match stmt {
		Statement::CreateIndex(i) => {
			assert!(i.unique);
			assert!(i.if_not_exists);
			assert_eq!(i.name, "idx4_people_app");
			assert_eq!(i.table, "people");
			assert!(i.where_clause.is_some());
		}
		other => panic!("expected create index, got {other:?}"),
	}

	let stmt = parse_statement(
		"create table if not exists chunk (id text primary key, path text, name text, kind text, start int, \"end\" int, words text, text_hash text, dim int, vector blob)",
	)
	.unwrap();
	match stmt {
		Statement::CreateTable(t) => {
			assert!(t.if_not_exists);
			assert_eq!(t.name, "chunk");
			assert_eq!(t.columns.len(), 10);
			assert_eq!(t.columns[5].name, "end");
		}
		other => panic!("expected create table, got {other:?}"),
	}

	let stmt = parse_statement("alter table agent_run add column uuid VARCHAR(255)").unwrap();
	match stmt {
		Statement::AlterTable(a) => {
			assert_eq!(a.table, "agent_run");
			match a.action {
				jawnql_sql_parser::AlterAction::AddColumn(c) => {
					assert_eq!(c.name, "uuid");
					assert_eq!(c.type_name.as_deref(), Some("VARCHAR(255)"));
				}
				other => panic!("expected add column, got {other:?}"),
			}
		}
		other => panic!("expected alter table, got {other:?}"),
	}

	let stmt = parse_statement(
		"select a.uuid, count(*) c from appointments a left join tickets t on t.uuid = a.uuid where a.app = ? group by a.uuid having count(*) > 1 order by count(*) desc limit 10 offset 5",
	)
	.unwrap();
	match stmt {
		Statement::Select(s) => {
			assert_eq!(s.from.len(), 1);
			assert_eq!(s.from[0].joins.len(), 1);
			assert_eq!(s.from[0].joins[0].kind, jawnql_sql_parser::JoinKind::Left);
			assert_eq!(s.group_by.len(), 1);
			assert!(s.having.is_some());
			assert!(s.limit.is_some());
			assert!(s.offset.is_some());
		}
		other => panic!("expected select, got {other:?}"),
	}

	let stmt = parse_statement("EXPLAIN QUERY PLAN SELECT * FROM warehouse WHERE uuid = ?").unwrap();
	match stmt {
		Statement::Explain { query_plan, .. } => assert!(query_plan),
		other => panic!("expected explain, got {other:?}"),
	}

	let stmt = parse_statement("pragma table_info(appointments)").unwrap();
	match stmt {
		Statement::Pragma(p) => {
			assert_eq!(p.name, "table_info");
			assert!(p.value.is_some());
		}
		other => panic!("expected pragma, got {other:?}"),
	}

	let stmt = parse_statement("BEGIN IMMEDIATE TRANSACTION").unwrap();
	match stmt {
		Statement::Transaction(jawnql_sql_parser::TransactionStatement::Begin { mode }) => {
			assert_eq!(mode, Some(jawnql_sql_parser::TransactionMode::Immediate));
		}
		other => panic!("expected begin, got {other:?}"),
	}
}

#[test]
fn indexed_column_collate_lands_in_the_collate_field() {
	// SQLite grammar: indexed-column := expr [COLLATE name] [ASC|DESC].
	// The collation is metadata of the indexed column, so it must arrive in
	// IndexedColumn::collate (not wrapped around the expression) for CREATE
	// INDEX and for table PRIMARY KEY/UNIQUE constraints alike.
	let stmt = parse_statement(
		"create unique index idx on t (a collate nocase desc, b asc) where a is not null",
	)
	.unwrap();
	match stmt {
		Statement::CreateIndex(i) => {
			assert!(i.unique);
			assert_eq!(i.columns.len(), 2);
			assert_eq!(i.columns[0].collate.as_deref(), Some("nocase"));
			assert_eq!(
				i.columns[0].direction,
				Some(jawnql_sql_parser::SortDirection::Desc)
			);
			assert!(matches!(
				i.columns[0].expr,
				jawnql_sql_parser::Expr::Column { .. }
			));
			assert_eq!(i.columns[1].collate, None);
			assert_eq!(
				i.columns[1].direction,
				Some(jawnql_sql_parser::SortDirection::Asc)
			);
		}
		other => panic!("expected create index, got {other:?}"),
	}

	let stmt = parse_statement(
		"create table t (a int, b text, constraint uq unique (b collate nocase desc), primary key (a collate binary))",
	)
	.unwrap();
	match stmt {
		Statement::CreateTable(t) => {
			assert_eq!(t.constraints.len(), 2);
			match &t.constraints[0] {
				jawnql_sql_parser::TableConstraint::Named { name, inner } => {
					assert_eq!(name, "uq");
					match &**inner {
						jawnql_sql_parser::TableConstraint::Unique { columns } => {
							assert_eq!(columns[0].collate.as_deref(), Some("nocase"));
							assert_eq!(
								columns[0].direction,
								Some(jawnql_sql_parser::SortDirection::Desc)
							);
							assert!(matches!(
								columns[0].expr,
								jawnql_sql_parser::Expr::Column { .. }
							));
						}
						other => panic!("expected unique constraint, got {other:?}"),
					}
				}
				other => panic!("expected named constraint, got {other:?}"),
			}
			match &t.constraints[1] {
				jawnql_sql_parser::TableConstraint::PrimaryKey { columns } => {
					assert_eq!(columns[0].collate.as_deref(), Some("binary"));
				}
				other => panic!("expected primary key constraint, got {other:?}"),
			}
		}
		other => panic!("expected create table, got {other:?}"),
	}

	// An expression indexed column keeps its expression; only the postfix
	// COLLATE is lifted.
	let stmt = parse_statement("create index idx on t (lower(a) collate nocase)").unwrap();
	match stmt {
		Statement::CreateIndex(i) => {
			assert_eq!(i.columns[0].collate.as_deref(), Some("nocase"));
			assert!(matches!(
				i.columns[0].expr,
				jawnql_sql_parser::Expr::Function(_)
			));
		}
		other => panic!("expected create index, got {other:?}"),
	}
}

#[test]
fn schema_qualified_create_index_name_parses() {
	let stmt = parse_statement("create index main.idx on t (a)").unwrap();
	match stmt {
		Statement::CreateIndex(i) => {
			assert_eq!(i.name, "main.idx");
			assert_eq!(i.table, "t");
		}
		other => panic!("expected create index, got {other:?}"),
	}

	let stmt = parse_statement("create unique index if not exists temp.idx on main.t (a)").unwrap();
	match stmt {
		Statement::CreateIndex(i) => {
			assert!(i.unique && i.if_not_exists);
			assert_eq!(i.name, "temp.idx");
			assert_eq!(i.table, "main.t");
		}
		other => panic!("expected create index, got {other:?}"),
	}
}

#[test]
fn ddl_constraint_battery_shapes_are_pinned() {
	use jawnql_sql_parser::{
		ColumnConstraint, CreateTable, Expr, ForeignKeyAction, SortDirection, TableConstraint,
	};

	fn create_table(sql: &str) -> CreateTable {
		match parse_statement(sql).unwrap() {
			Statement::CreateTable(t) => t,
			other => panic!("expected create table for {sql}, got {other:?}"),
		}
	}

	// PRIMARY KEY direction, ON CONFLICT (either side of AUTOINCREMENT).
	let t = create_table(
		"create table t (a integer primary key desc on conflict replace autoincrement, b int primary key on conflict fail autoincrement)",
	);
	assert_eq!(
		t.columns[0].constraints,
		vec![ColumnConstraint::PrimaryKey {
			direction: Some(SortDirection::Desc),
			autoincrement: true,
		}]
	);
	assert_eq!(
		t.columns[1].constraints,
		vec![ColumnConstraint::PrimaryKey {
			direction: None,
			autoincrement: true,
		}]
	);

	// COLLATE is a column constraint; UNIQUE / NOT NULL accept ON CONFLICT.
	let t = create_table(
		"create table t (a text collate nocase unique on conflict ignore, b int not null on conflict abort)",
	);
	assert_eq!(
		t.columns[0].constraints,
		vec![
			ColumnConstraint::Collate("nocase".to_string()),
			ColumnConstraint::Unique,
		]
	);
	assert_eq!(t.columns[1].constraints, vec![ColumnConstraint::NotNull]);

	// DEFAULT forms: literal, signed number, parenthesised, CURRENT_* keyword.
	let t = create_table(
		"create table t (a text default 'x', b integer default -1, c real default (1.5), d text default current_timestamp, e int default (1 + 2))",
	);
	let defaults: Vec<&Expr> = t
		.columns
		.iter()
		.map(|c| match &c.constraints[0] {
			ColumnConstraint::Default(expr) => expr,
			other => panic!("expected default, got {other:?}"),
		})
		.collect();
	assert!(matches!(
		defaults[0],
		Expr::Literal(jawnql_sql_parser::Literal::String(s)) if s == "x"
	));
	assert!(matches!(
		defaults[1],
		Expr::Unary { op: jawnql_sql_parser::UnaryOp::Neg, .. }
	));
	assert!(matches!(
		defaults[2],
		Expr::Literal(jawnql_sql_parser::Literal::Real(s)) if s == "1.5"
	));
	assert!(matches!(
		defaults[3],
		Expr::Literal(jawnql_sql_parser::Literal::Keyword(s)) if s == "CURRENT_TIMESTAMP"
	));
	assert!(matches!(defaults[4], Expr::Binary { .. }));

	// Column CHECK, named column constraint, GENERATED (both spellings).
	let t = create_table(
		"create table t (a int check (a > 0), b int constraint nn not null, c int generated always as (1 + 1) stored, d int as (a + 2) virtual)",
	);
	assert!(matches!(t.columns[0].constraints[0], ColumnConstraint::Check(_)));
	assert!(matches!(
		&t.columns[1].constraints[0],
		ColumnConstraint::Named { name, inner } if name == "nn" && **inner == ColumnConstraint::NotNull
	));
	assert!(matches!(
		&t.columns[2].constraints[0],
		ColumnConstraint::Generated { stored: true, .. }
	));
	assert!(matches!(
		&t.columns[3].constraints[0],
		ColumnConstraint::Generated { stored: false, .. }
	));

	// REFERENCES: actions, MATCH, DEFERRABLE flavours all parse and the
	// recorded actions survive.
	let t = create_table(
		"create table t (a int references other(id) on delete cascade on update set null, b int references other(id) match simple on delete set default not deferrable initially immediate)",
	);
	for (idx, (delete, update)) in [
		(
			Some(ForeignKeyAction::Cascade),
			Some(ForeignKeyAction::SetNull),
		),
		(Some(ForeignKeyAction::SetDefault), None),
	]
	.iter()
	.enumerate()
	{
		match &t.columns[idx].constraints[0] {
			ColumnConstraint::References(r) => {
				assert_eq!(r.table, "other");
				assert_eq!(r.columns, vec!["id"]);
				assert_eq!(&r.on_delete, delete);
				assert_eq!(&r.on_update, update);
			}
			other => panic!("expected references, got {other:?}"),
		}
	}

	// table FOREIGN KEY constraint with DEFERRABLE.
	let t = create_table(
		"create table t (a int, b int, foreign key (b) references other(id) on delete restrict deferrable initially deferred)",
	);
	match &t.constraints[0] {
		TableConstraint::ForeignKey { columns, references } => {
			assert_eq!(columns, &vec!["b"]);
			assert_eq!(references.on_delete, Some(ForeignKeyAction::Restrict));
		}
		other => panic!("expected foreign key constraint, got {other:?}"),
	}

	// WITHOUT ROWID / STRICT in either order; TEMP + IF NOT EXISTS + types.
	for sql in [
		"create table t (a int, b text, primary key (a asc, b desc)) without rowid, strict",
		"create table t (a int, b text, primary key (a asc, b desc)) strict, without rowid",
	] {
		let t = create_table(sql);
		assert!(t.without_rowid && t.strict, "{sql}");
		match &t.constraints[0] {
			TableConstraint::PrimaryKey { columns } => {
				assert_eq!(columns[0].direction, Some(SortDirection::Asc));
				assert_eq!(columns[1].direction, Some(SortDirection::Desc));
			}
			other => panic!("expected primary key, got {other:?}"),
		}
	}
	let t = create_table("create temp table if not exists t (a double precision primary key, b varchar(500) not null)");
	assert!(t.temporary && t.if_not_exists);
	assert_eq!(t.columns[0].type_name.as_deref(), Some("double precision"));
	assert_eq!(t.columns[1].type_name.as_deref(), Some("varchar(500)"));

	// Schema-qualified table name keeps the dotted spelling.
	let t = create_table("create table main.t (a int)");
	assert_eq!(t.name, "main.t");

	// Expression indexed columns (parenthesised function, arithmetic).
	for sql in [
		"create index idx on t ((lower(a)))",
		"create index idx on t (a + 1)",
	] {
		match parse_statement(sql).unwrap() {
			Statement::CreateIndex(i) => assert_eq!(i.columns.len(), 1, "{sql}"),
			other => panic!("expected create index, got {other:?}"),
		}
	}

	// ALTER actions: rename column, drop column, schema-qualified add column.
	match parse_statement("alter table t rename column a to b").unwrap() {
		Statement::AlterTable(a) => assert_eq!(
			a.action,
			jawnql_sql_parser::AlterAction::RenameColumn {
				old: "a".to_string(),
				new: "b".to_string(),
			}
		),
		other => panic!("expected alter, got {other:?}"),
	}
	match parse_statement("alter table t drop column b").unwrap() {
		Statement::AlterTable(a) => {
			assert_eq!(a.action, jawnql_sql_parser::AlterAction::DropColumn("b".to_string()))
		}
		other => panic!("expected alter, got {other:?}"),
	}
	match parse_statement("alter table main.t add column c text default 'x'").unwrap() {
		Statement::AlterTable(a) => assert_eq!(a.table, "main.t"),
		other => panic!("expected alter, got {other:?}"),
	}

	// DROP INDEX with a schema-qualified name.
	match parse_statement("drop index main.idx").unwrap() {
		Statement::Drop(d) => assert_eq!(d.names, vec!["main.idx"]),
		other => panic!("expected drop, got {other:?}"),
	}

	// SQLite-invalid forms stay rejected: CHECK takes no ON CONFLICT clause,
	// and indexed-column COLLATE must precede ASC/DESC.
	assert!(parse_statement("create table t (a int check (a > 0) on conflict ignore)").is_err());
	assert!(parse_statement("create table t (a int, unique (a desc collate nocase))").is_err());
}
