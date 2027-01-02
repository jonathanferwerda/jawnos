//! Typed AST for the SQLite-dialect SQL subset the house writes.
//!
//! The parser produces these nodes from `t/fixtures/jawnql-sql-corpus.json`
//! statements; the query layer lowers the same AST to the typed logical query
//! IR (`jawnql-planner`) once that IR is available. The AST keeps every field
//! a lowering needs (table/column names, aliases, clauses, expression shape)
//! without depending on the planner types, so this crate stays std-only plus
//! `jawnql-types` for the shared vocabulary.

/// A parsed statement.
#[derive(Debug, Clone, PartialEq)]
pub enum Statement {
	Select(Select),
	Values(ValuesStatement),
	Insert(Insert),
	Update(Update),
	Delete(Delete),
	CreateTable(CreateTable),
	CreateIndex(CreateIndex),
	CreateView(CreateView),
	CreateVirtualTable(CreateVirtualTable),
	Drop(DropStatement),
	AlterTable(AlterTable),
	Pragma(PragmaStatement),
	Explain { query_plan: bool, statement: Box<Statement> },
	Transaction(TransactionStatement),
	Maintenance(MaintenanceStatement),
}

#[derive(Debug, Clone, PartialEq)]
pub struct WithClause {
	pub recursive: bool,
	pub ctes: Vec<Cte>,
}

#[derive(Debug, Clone, PartialEq)]
pub struct Cte {
	pub name: String,
	pub columns: Vec<String>,
	pub query: Box<Select>,
}

#[derive(Debug, Clone, PartialEq)]
pub struct ValuesStatement {
	pub rows: Vec<Vec<Expr>>,
	pub order_by: Vec<OrderBy>,
	pub limit: Option<Expr>,
	pub offset: Option<Expr>,
}

#[derive(Debug, Clone, PartialEq)]
pub struct Select {
	pub with: Option<WithClause>,
	pub distinct: bool,
	pub columns: Vec<SelectItem>,
	pub from: Vec<FromItem>,
	pub where_clause: Option<Expr>,
	pub group_by: Vec<Expr>,
	pub having: Option<Expr>,
	pub order_by: Vec<OrderBy>,
	pub limit: Option<Expr>,
	pub offset: Option<Expr>,
	/// Compound selects appended with `UNION [ALL]`, `INTERSECT` or `EXCEPT`.
	pub compounds: Vec<(CompoundOp, Select)>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum CompoundOp {
	Union,
	UnionAll,
	Intersect,
	Except,
}

#[derive(Debug, Clone, PartialEq)]
pub enum SelectItem {
	Wildcard,
	TableWildcard(String),
	Expr { expr: Expr, alias: Option<String> },
}

#[derive(Debug, Clone, PartialEq)]
pub struct FromItem {
	pub source: TableSource,
	pub alias: Option<String>,
	pub indexed_by: Option<String>,
	pub joins: Vec<Join>,
}

#[derive(Debug, Clone, PartialEq)]
pub enum TableSource {
	Table { schema: Option<String>, name: String },
	Subquery(Box<Select>),
	TableFunction { name: String, args: Vec<Expr> },
}

#[derive(Debug, Clone, PartialEq)]
pub struct Join {
	pub natural: bool,
	pub kind: JoinKind,
	pub source: TableSource,
	pub alias: Option<String>,
	pub indexed_by: Option<String>,
	pub on: Option<Expr>,
	pub using: Vec<String>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum JoinKind {
	Inner,
	Left,
	LeftOuter,
	Right,
	Full,
	Cross,
}

#[derive(Debug, Clone, PartialEq)]
pub struct OrderBy {
	pub expr: Expr,
	pub direction: Option<SortDirection>,
	pub nulls: Option<NullsOrder>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum SortDirection {
	Asc,
	Desc,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum NullsOrder {
	First,
	Last,
}

#[derive(Debug, Clone, PartialEq)]
pub struct Insert {
	pub or: Option<ConflictAction>,
	pub table: String,
	pub columns: Vec<String>,
	pub source: InsertSource,
	pub returning: Vec<SelectItem>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ConflictAction {
	Replace,
	Ignore,
	Abort,
	Fail,
	Rollback,
}

#[derive(Debug, Clone, PartialEq)]
pub enum InsertSource {
	Values(Vec<Vec<Expr>>),
	Select(Box<Select>),
	DefaultValues,
}

#[derive(Debug, Clone, PartialEq)]
pub struct Update {
	pub or: Option<ConflictAction>,
	pub table: String,
	pub alias: Option<String>,
	pub assignments: Vec<(String, Expr)>,
	pub where_clause: Option<Expr>,
	pub order_by: Vec<OrderBy>,
	pub limit: Option<Expr>,
	pub returning: Vec<SelectItem>,
}

#[derive(Debug, Clone, PartialEq)]
pub struct Delete {
	pub table: String,
	pub alias: Option<String>,
	pub where_clause: Option<Expr>,
	pub order_by: Vec<OrderBy>,
	pub limit: Option<Expr>,
	pub returning: Vec<SelectItem>,
}

#[derive(Debug, Clone, PartialEq)]
pub struct CreateTable {
	pub temporary: bool,
	pub if_not_exists: bool,
	pub name: String,
	pub columns: Vec<ColumnDef>,
	pub constraints: Vec<TableConstraint>,
	pub without_rowid: bool,
	pub strict: bool,
}

#[derive(Debug, Clone, PartialEq)]
pub struct ColumnDef {
	pub name: String,
	pub type_name: Option<String>,
	pub constraints: Vec<ColumnConstraint>,
}

#[derive(Debug, Clone, PartialEq)]
pub enum ColumnConstraint {
	PrimaryKey { direction: Option<SortDirection>, autoincrement: bool },
	NotNull,
	Null,
	Unique,
	Default(Expr),
	Collate(String),
	Check(Expr),
	References(ForeignKeyRef),
	Generated { expr: Expr, stored: bool },
	Named { name: String, inner: Box<ColumnConstraint> },
}

#[derive(Debug, Clone, PartialEq)]
pub struct ForeignKeyRef {
	pub table: String,
	pub columns: Vec<String>,
	pub on_delete: Option<ForeignKeyAction>,
	pub on_update: Option<ForeignKeyAction>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ForeignKeyAction {
	SetNull,
	SetDefault,
	Cascade,
	Restrict,
	NoAction,
}

#[derive(Debug, Clone, PartialEq)]
pub enum TableConstraint {
	PrimaryKey { columns: Vec<IndexedColumn> },
	Unique { columns: Vec<IndexedColumn> },
	Check(Expr),
	ForeignKey { columns: Vec<String>, references: ForeignKeyRef },
	Named { name: String, inner: Box<TableConstraint> },
}

#[derive(Debug, Clone, PartialEq)]
pub struct IndexedColumn {
	pub expr: Expr,
	pub collate: Option<String>,
	pub direction: Option<SortDirection>,
}

#[derive(Debug, Clone, PartialEq)]
pub struct CreateIndex {
	pub unique: bool,
	pub if_not_exists: bool,
	pub name: String,
	pub table: String,
	pub columns: Vec<IndexedColumn>,
	pub where_clause: Option<Expr>,
}

#[derive(Debug, Clone, PartialEq)]
pub struct CreateView {
	pub temporary: bool,
	pub if_not_exists: bool,
	pub name: String,
	pub columns: Vec<String>,
	pub select: Box<Select>,
}

#[derive(Debug, Clone, PartialEq)]
pub struct CreateVirtualTable {
	pub if_not_exists: bool,
	pub name: String,
	pub module: String,
	pub args: Vec<String>,
}

#[derive(Debug, Clone, PartialEq)]
pub struct DropStatement {
	pub kind: DropKind,
	pub if_exists: bool,
	pub names: Vec<String>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum DropKind {
	Table,
	Index,
	View,
	Trigger,
}

#[derive(Debug, Clone, PartialEq)]
pub struct AlterTable {
	pub table: String,
	pub action: AlterAction,
}

#[derive(Debug, Clone, PartialEq)]
pub enum AlterAction {
	AddColumn(ColumnDef),
	RenameTo(String),
	RenameColumn { old: String, new: String },
	DropColumn(String),
}

#[derive(Debug, Clone, PartialEq)]
pub struct PragmaStatement {
	pub schema: Option<String>,
	pub name: String,
	pub value: Option<PragmaValue>,
}

#[derive(Debug, Clone, PartialEq)]
pub enum PragmaValue {
	Assign(Expr),
	Call(Vec<Expr>),
}

#[derive(Debug, Clone, PartialEq)]
pub enum TransactionStatement {
	Begin { mode: Option<TransactionMode> },
	Commit,
	Rollback { to: Option<String> },
	Savepoint(String),
	Release(String),
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum TransactionMode {
	Deferred,
	Immediate,
	Exclusive,
}

#[derive(Debug, Clone, PartialEq)]
pub enum MaintenanceStatement {
	Vacuum { schema: Option<String>, into: Option<Expr> },
	Analyze(Option<String>),
	Reindex(Option<String>),
	Attach { target: Expr, name: String },
	Detach(String),
}

#[derive(Debug, Clone, PartialEq)]
pub enum Expr {
	Literal(Literal),
	Parameter(String),
	Column { table: Option<String>, name: String },
	Unary { op: UnaryOp, expr: Box<Expr> },
	Binary { left: Box<Expr>, op: BinaryOp, right: Box<Expr> },
	IsNull { expr: Box<Expr>, negated: bool },
	Is { left: Box<Expr>, right: Box<Expr>, negated: bool },
	Between { expr: Box<Expr>, low: Box<Expr>, high: Box<Expr>, negated: bool },
	InList { expr: Box<Expr>, list: Vec<Expr>, negated: bool },
	InSubquery { expr: Box<Expr>, query: Box<Select>, negated: bool },
	InTable { expr: Box<Expr>, table: TableSource, negated: bool },
	Like { expr: Box<Expr>, pattern: Box<Expr>, escape: Option<Box<Expr>>, op: LikeOp, negated: bool },
	Exists(Box<Select>),
	Subquery(Box<Select>),
	Function(FunctionCall),
	Case {
		operand: Option<Box<Expr>>,
		whens: Vec<(Expr, Expr)>,
		else_expr: Option<Box<Expr>>,
	},
	Cast { expr: Box<Expr>, type_name: String },
	Collate { expr: Box<Expr>, collation: String },
	RowValue(Vec<Expr>),
}

#[derive(Debug, Clone, PartialEq)]
pub enum Literal {
	Null,
	True,
	False,
	Integer(i64),
	Real(String),
	String(String),
	Blob(String),
	Keyword(String),
}

#[derive(Debug, Clone, PartialEq)]
pub struct FunctionCall {
	pub name: String,
	pub distinct: bool,
	pub args: Vec<FunctionArg>,
	/// `OVER (PARTITION BY ... ORDER BY ...)` window specification
	/// (job 00001286); `None` for an ordinary scalar/aggregate call.
	pub window: Option<WindowSpec>,
}

/// The `OVER (...)` clause of a window function call: partitioning and
/// ordering (job 00001286). Frame clauses are refused by the parser.
#[derive(Debug, Clone, PartialEq)]
pub struct WindowSpec {
	pub partition_by: Vec<Expr>,
	pub order_by: Vec<OrderBy>,
}

#[derive(Debug, Clone, PartialEq)]
pub enum FunctionArg {
	Star,
	Expr(Expr),
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum UnaryOp {
	Not,
	Neg,
	Pos,
	BitNot,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum BinaryOp {
	Or,
	And,
	Eq,
	Ne,
	Lt,
	Le,
	Gt,
	Ge,
	Add,
	Sub,
	Mul,
	Div,
	Mod,
	Concat,
	BitAnd,
	BitOr,
	ShiftLeft,
	ShiftRight,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum LikeOp {
	Like,
	Glob,
	Regexp,
	Match,
}
