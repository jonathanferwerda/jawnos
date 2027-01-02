//! jawnql-exec: query execution over the typed logical IR (slice 4 part 1,
//! job 704).
//!
//! The relational executor the SQL front-end (jawnql-sql-parser) and the
//! planner (jawnql-planner) lower to: [`Plan`] nodes (scan, filter,
//! project, hash join, group-by aggregate, sort, limit) executed over
//! in-memory [`Table`]s whose cells are [`jawnql_functions::Value`]s.
//! Expression evaluation delegates scalar semantics to jawnql-functions
//! (one implementation of SQLite function/CAST/LIKE behaviour for the
//! executor, the aggregate path and the service layer) and keeps the
//! executor's own rules here:
//!
//! * comparisons with a NULL operand yield NULL (three-valued logic),
//!   `AND`/`OR` collapse `FALSE AND NULL` / `TRUE OR NULL` per SQL90;
//! * integer arithmetic is checked (overflow promotes to REAL), division
//!   or modulo by zero is NULL, and `||` concatenates text conversions
//!   (NULL if either side is NULL);
//! * joins are hash joins on the equality keys (numeric keys unify
//!   `1` and `1.0`), `LEFT` padding unmatched left rows with NULLs;
//! * aggregates group with NULLs together and return groups in SQLite's
//!   key-sorted order; `COUNT(*)` counts rows, `count(col)` counts non-nulls.
//!
//! Persistent execution over the storage slice (job 701) starts with
//! [`store_scan`], which loads rows from a committed `jawnql-storage` table
//! directory into an in-memory table; page-backed cursors replace the load
//! later, and the plan/expression semantics and their tests carry over
//! unchanged.

use std::cell::RefCell;
use std::cmp::Ordering;
use std::collections::{BTreeMap, HashMap};
use std::fmt;
use std::rc::Rc;
use std::sync::Arc;

use jawnql_cold::ColdError;
use jawnql_functions::{
    affinity_from_declared, apply_affinity, cast_value, cmp_values, compare_affine, eval_aggregate,
    eval_scalar, fts_snippet, values_equal, Affinity, DistinctCounter, FuncError, Value,
};
use jawnql_fts::fts_scan::{Fts5Schema, FtsScanIndex, FtsScanRow};
use jawnql_storage::StorageError;

/// Package/crate name for per-crate `-p` test selection and build_jawnql.pl.
pub const CRATE_NAME: &str = "jawnql-exec";

/// Crate version from the package manifest.
pub const VERSION: &str = env!("CARGO_PKG_VERSION");

pub mod aggregate;
pub mod cold_scan;
pub mod join;
pub mod path_scan;
pub mod planner;
pub mod store_scan;
pub mod store_write;

/// Why execution was refused.
#[derive(Debug, Clone, PartialEq)]
pub enum ExecError {
    /// A scan named a table that is not in the catalog.
    UnknownTable(String),
    /// A column index ran past the row width.
    ColumnOutOfRange(usize),
    /// A table was built with ragged rows.
    RaggedTable(String),
    /// A scalar/aggregate function refused (code delegated).
    Function(FuncError),
    /// A planner plan node or expression the executor cannot compile yet.
    UnsupportedPlan(String),
    /// A column name is not in the compiled source layout.
    UnknownColumn(String),
    /// A bare column name matches more than one joined source column.
    AmbiguousColumn(String),
    /// An IndexLookup names an index the planner catalog does not have.
    UnknownIndex(String),
    /// A cold columnar scan failed (code delegated).
    Cold(ColdError),
    /// A storage-backed scan failed (code delegated).
    Storage(StorageError),
    /// A value has no SQLite storage class in the executor yet.
    UnsupportedValue(String),
    /// A write row does not match the table definition.
    InvalidRow(String),
    /// A bound parameter had no value in the bindings.
    UnboundParameter(String),
    /// A subquery returned a different column count than the expression expects.
    SubselectColumns { expected: usize, found: usize },
    /// An FTS5 native search failed or was refused (code delegated).
    Search(String),
}

impl ExecError {
    /// Stable machine-readable code.
    pub fn code(&self) -> &'static str {
        match self {
            ExecError::UnknownTable(_) => "EXEC_UNKNOWN_TABLE",
            ExecError::ColumnOutOfRange(_) => "EXEC_COLUMN_OUT_OF_RANGE",
            ExecError::RaggedTable(_) => "EXEC_RAGGED_TABLE",
            ExecError::Function(inner) => inner.code(),
            ExecError::UnsupportedPlan(_) => "EXEC_UNSUPPORTED_PLAN",
            ExecError::UnknownColumn(_) => "EXEC_UNKNOWN_COLUMN",
            ExecError::AmbiguousColumn(_) => "EXEC_AMBIGUOUS_COLUMN",
            ExecError::UnknownIndex(_) => "EXEC_UNKNOWN_INDEX",
            ExecError::Cold(inner) => inner.code(),
            ExecError::Storage(inner) => inner.code,
            ExecError::UnsupportedValue(_) => "EXEC_UNSUPPORTED_VALUE",
            ExecError::InvalidRow(_) => "EXEC_INVALID_ROW",
            ExecError::UnboundParameter(_) => "EXEC_UNBOUND_PARAMETER",
            ExecError::SubselectColumns { .. } => "EXEC_SUBSELECT_COLUMNS",
            ExecError::Search(_) => "EXEC_SEARCH_ERROR",
        }
    }
}

impl fmt::Display for ExecError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            ExecError::UnknownTable(name) => write!(f, "no such table: {}", name),
            ExecError::ColumnOutOfRange(idx) => write!(f, "column {} out of range", idx),
            ExecError::RaggedTable(msg) => write!(f, "ragged table: {}", msg),
            ExecError::Function(inner) => write!(f, "{}", inner),
            ExecError::UnsupportedPlan(what) => write!(f, "unsupported planner plan: {}", what),
            ExecError::UnknownColumn(name) => write!(f, "no such column: {}", name),
            ExecError::AmbiguousColumn(name) => write!(f, "ambiguous column name: {}", name),
            ExecError::UnknownIndex(name) => write!(f, "no such index: {}", name),
            ExecError::Cold(inner) => write!(f, "{}", inner),
            ExecError::Storage(inner) => write!(f, "{}", inner),
            ExecError::UnsupportedValue(what) => write!(f, "unsupported value: {}", what),
            ExecError::InvalidRow(what) => write!(f, "invalid row: {}", what),
            ExecError::UnboundParameter(name) => write!(f, "unbound parameter: {}", name),
            ExecError::SubselectColumns { expected, found } => write!(
                f,
                "sub-select returns {} columns - expected {}",
                found, expected
            ),
            ExecError::Search(message) => write!(f, "search: {}", message),
        }
    }
}

impl std::error::Error for ExecError {}

/// An in-memory table: the scan source for part 1, replaced by
/// page-backed cursors when the storage slice lands.
#[derive(Debug)]
pub struct Table {
    /// Table name (scan lookup key).
    pub name: String,
    /// Column names in order.
    pub columns: Vec<String>,
    /// Declared column affinities (same order as `columns`); empty when the
    /// caller did not supply declared types, which keeps the old type-rank
    /// comparison (no affinity conversion).
    pub column_affinities: Vec<Affinity>,
    /// Rows, each exactly `columns.len()` cells.
    pub rows: Vec<Vec<Value>>,
    /// Lazily built sorted single-column seek indexes (column index ->
    /// (key value, row index) entries sorted by key then row index,
    /// NULL keys excluded), built on demand by the seek fast paths.
    /// Derived state: equality ignores it, and it assumes rows are not
    /// mutated after the first seek (executor tables are built, then
    /// executed read-only).
    pub seek_cache:
        std::sync::Mutex<std::collections::BTreeMap<usize, std::sync::Arc<Vec<(Value, usize)>>>>,
    /// Content rowids when the rows came from a SQLite table whose rowids are
    /// not the 1-based row index (an FTS5 table's content rows); `None` falls
    /// back to the row index + 1.
    pub rowids: Option<Vec<i64>>,
    /// Whether `rowids` is strictly ascending (computed once at build time so
    /// the FTS scan can binary-search it instead of re-checking every query).
    pub rowids_sorted: bool,
    /// Lazily built FTS5 scan index for an FTS5 virtual table (built on the
    /// first `Plan::Search` over the table); derived state like `seek_cache`.
    pub fts_cache: std::sync::Mutex<Option<Arc<FtsScanIndex>>>,
}

impl Clone for Table {
    fn clone(&self) -> Self {
        Table {
            name: self.name.clone(),
            columns: self.columns.clone(),
            column_affinities: self.column_affinities.clone(),
            rows: self.rows.clone(),
            seek_cache: std::sync::Mutex::new(seek_cache_lock(self).clone()),
            rowids: self.rowids.clone(),
            rowids_sorted: self.rowids_sorted,
            fts_cache: std::sync::Mutex::new(None),
        }
    }
}

impl PartialEq for Table {
    fn eq(&self, other: &Self) -> bool {
        self.name == other.name && self.columns == other.columns && self.rows == other.rows
    }
}

impl Table {
    /// Build and validate a table.
    pub fn new(
        name: &str,
        columns: &[&str],
        rows: Vec<Vec<Value>>,
    ) -> Result<Self, ExecError> {
        for (idx, row) in rows.iter().enumerate() {
            if row.len() != columns.len() {
                return Err(ExecError::RaggedTable(format!(
                    "table {} row {} has {} cells, expected {}",
                    name,
                    idx,
                    row.len(),
                    columns.len()
                )));
            }
        }
        Ok(Table {
            name: name.to_string(),
            columns: columns.iter().map(|c| c.to_string()).collect(),
            column_affinities: Vec::new(),
            rows,
            seek_cache: std::sync::Mutex::new(std::collections::BTreeMap::new()),
            rowids: None,
            rowids_sorted: true,
            fts_cache: std::sync::Mutex::new(None),
        })
    }

    /// Build a table whose rows carry their SQLite content rowids (an
    /// FTS5 virtual table's content rows, where the rowid is the FTS5
    /// document id rather than the 1-based row index).
    pub fn with_rowids(
        name: &str,
        columns: &[&str],
        rows: Vec<Vec<Value>>,
        rowids: Vec<i64>,
    ) -> Result<Self, ExecError> {
        if rowids.len() != rows.len() {
            return Err(ExecError::RaggedTable(format!(
                "table {} has {} rowid(s) for {} row(s)",
                name,
                rowids.len(),
                rows.len()
            )));
        }
        let mut built = Self::new(name, columns, rows)?;
        built.rowids_sorted = rowids.windows(2).all(|pair| pair[0] < pair[1]);
        built.rowids = Some(rowids);
        Ok(built)
    }

    /// Attach declared column types (same order as the columns) so
    /// comparison evaluation can apply SQLite column affinity.
    pub fn with_column_types(mut self, declared: &[&str]) -> Self {
        self.column_affinities = declared
            .iter()
            .map(|ty| affinity_from_declared(ty))
            .collect();
        self
    }

    /// Set per-column affinities explicitly.
    pub fn set_column_affinities(&mut self, affinities: Vec<Affinity>) {
        self.column_affinities = affinities;
    }

    /// Affinity for a column index (BLOB/no conversion when unknown).
    pub fn column_affinity(&self, idx: usize) -> Affinity {
        self.column_affinities
            .get(idx)
            .copied()
            .unwrap_or(Affinity::Blob)
    }

    /// Declared column affinities (empty when unknown).
    pub fn column_affinities(&self) -> &[Affinity] {
        &self.column_affinities
    }
}

/// Binary operators in [`Expr::Binary`].
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum BinOp {
    /// `=`
    Eq,
    /// `<>` / `!=`
    Ne,
    /// `<`
    Lt,
    /// `<=`
    Le,
    /// `>`
    Gt,
    /// `>=`
    Ge,
    /// `+`
    Add,
    /// `-`
    Sub,
    /// `*`
    Mul,
    /// `/` (division by zero is NULL)
    Div,
    /// `%` (modulo by zero is NULL)
    Mod,
    /// Three-valued AND.
    And,
    /// Three-valued OR.
    Or,
    /// `||` text concatenation.
    Concat,
    /// `&` (operands cast to INTEGER, NULL propagates).
    BitAnd,
    /// `|` (operands cast to INTEGER, NULL propagates).
    BitOr,
    /// `<<` (SQLite shift: negative count shifts right, |count| >= 64 saturates).
    ShiftLeft,
    /// `>>` arithmetic (SQLite shift: negative count shifts left).
    ShiftRight,
    /// `x LIKE pattern` (left is the string, right the pattern).
    Like,
    /// `x GLOB pattern`.
    Glob,
}

/// A scalar expression over a row (columns by index).
#[derive(Debug, Clone, PartialEq)]
pub enum Expr {
    /// A constant.
    Literal(Value),
    /// Row column by index.
    Column(usize),
    /// Binary operation.
    Binary(Box<Expr>, BinOp, Box<Expr>),
    /// A jawnql-functions scalar call by name.
    Func(String, Vec<Expr>),
    /// FTS5 `snippet()` / `highlight()` over the matched row's content text.
    FtsSnippet {
        /// FTS5 virtual table name.
        table: String,
        /// The MATCH query supplying the highlighted terms.
        query: String,
        /// Hidden content rowid column expression.
        rowid: Box<Expr>,
        /// Content column index (`-1` picks the first column).
        column: i64,
        /// Marker before a matched token.
        before: String,
        /// Marker after a matched token.
        after: String,
        /// Text marking elided tokens between snippet windows.
        ellipsis: String,
        /// Maximum tokens in a snippet (highlight keeps all text).
        tokens: i64,
        /// True for `highlight()`, false for `snippet()`.
        highlight: bool,
    },
    /// `CASE WHEN when THEN then ELSE otherwise END`.
    Case {
        /// Condition expression.
        when: Box<Expr>,
        /// Result when the condition is TRUE.
        then: Box<Expr>,
        /// Result otherwise (FALSE or NULL condition).
        otherwise: Box<Expr>,
    },
    /// `expr IS NULL` (yields 1/0, never NULL).
    IsNull(Box<Expr>),
    /// `NOT expr` (three-valued: NULL stays NULL).
    Not(Box<Expr>),
    /// `~expr` (operand cast to INTEGER; NULL stays NULL).
    BitNot(Box<Expr>),
    /// `CAST(expr AS type)`.
    Cast(Box<Expr>, String),
    /// `expr COLLATE NOCASE` (job 00001283): evaluates to the value folded for
    /// SQLite's NOCASE collation (ASCII letters lowered, other storage classes
    /// unchanged). A comparison that wraps it folds both operands.
    Nocase(Box<Expr>),
    /// A bound parameter (`?N` positional or `:name`/`@name`/`$name`).
    Param(String),
    /// Uncorrelated `EXISTS (SELECT ...)`.
    Exists(Box<Plan>),
    /// Uncorrelated `expr [NOT] IN (SELECT ...)`.
    InSubquery {
        expr: Box<Expr>,
        plan: Box<Plan>,
        negated: bool,
    },
    /// Uncorrelated scalar subquery.
    ScalarSubquery(Box<Plan>),
    /// Reference to a column of the enclosing query (correlated subquery).
    Outer(usize),
    /// Row-valued `(a, b) [NOT] IN (SELECT ...)`.
    RowInSubquery {
        exprs: Vec<Expr>,
        plan: Box<Plan>,
        negated: bool,
    },
}

/// Bindings supplied to one execution: positional (`?`, `?N`) and named
/// (`:name`, `@name`, `$name`) parameter values.
#[derive(Debug, Clone, Default, PartialEq)]
pub struct Bindings {
    pub positional: Vec<Value>,
    pub named: BTreeMap<String, Value>,
}

/// Compound SELECT operator.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum CompoundOp {
    Union,
    UnionAll,
    Intersect,
    Except,
}

/// One aggregate in an [`Plan::Aggregate`] node.
#[derive(Debug, Clone, PartialEq)]
pub struct AggSpec {
    /// Aggregate function name (`count`, `sum`, `avg`, `min`, `max`,
    /// `total`, `group_concat`).
    pub func: String,
    /// Input column, or None for COUNT(*) (row count).
    pub column: Option<usize>,
}

/// One aggregate in an [`Plan::AggregateRows`] node whose argument is an
/// arbitrary typed expression (None for COUNT(*), the row count).
#[derive(Debug, Clone, PartialEq)]
pub struct AggArg {
    /// Aggregate function name (`count`, `sum`, `avg`, `min`, `max`).
    pub func: String,
    /// Argument expression evaluated per member row, or None for COUNT(*).
    pub arg: Option<Expr>,
}

/// Join kind.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum JoinType {
    /// Only matched pairs.
    Inner,
    /// Matched pairs plus unmatched left rows padded with NULLs.
    Left,
}

/// A logical plan node. Column indexes in expressions and keys refer to
/// the node's input row layout (joins concatenate left then right).
/// An executable window function (job 00001286): partition and order key
/// expressions over the input row layout.
#[derive(Debug, Clone, PartialEq)]
pub struct WindowFunction {
    pub kind: WindowKind,
    pub partition_by: Vec<Expr>,
    pub order_by: Vec<(Expr, bool)>,
}

/// The window functions the executor implements (job 00001286).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum WindowKind {
    RowNumber,
    CountStar,
}

#[derive(Debug, Clone, PartialEq)]
pub enum Plan {
    /// Read a named table.
    Scan(String),
    /// FTS5 native search over an FTS5 virtual table's content rows:
    /// matching rows in rowid ascending scan order, optionally with the
    /// content rowid appended as the last column.
    Search {
        /// Content table name (an executor table built from the FTS5
        /// content rows).
        table: String,
        /// The FTS5 MATCH query.
        query: String,
        /// Append each matched row's content rowid as the last column.
        with_rowid: bool,
        /// Append each matched row's FTS5 `bm25()` score (negated so lower is
        /// better, matching SQLite) after the rowid column.
        with_rank: bool,
    },
    /// Compound SELECT (`left UNION [ALL] right`, INTERSECT, EXCEPT).
    Compound {
        op: CompoundOp,
        left: Box<Plan>,
        right: Box<Plan>,
    },
    /// Keep rows whose predicate is TRUE.
    Filter {
        /// Input plan.
        input: Box<Plan>,
        /// Row predicate.
        predicate: Expr,
    },
    /// Compute one output row per input row.
    Project {
        /// Input plan.
        input: Box<Plan>,
        /// Output expressions.
        exprs: Vec<Expr>,
    },
    /// Hash join on one equality key per side.
    Join {
        /// Left input.
        left: Box<Plan>,
        /// Right input.
        right: Box<Plan>,
        /// Key column on the left.
        left_key: usize,
        /// Key column on the right.
        right_key: usize,
        /// Inner or left join.
        join_type: JoinType,
    },
    /// Group-by aggregation (empty `group_by` = one whole-table group).
    Aggregate {
        /// Input plan.
        input: Box<Plan>,
        /// Grouping columns (output first, in order).
        group_by: Vec<usize>,
        /// Aggregate outputs after the group columns.
        aggregates: Vec<AggSpec>,
    },
    /// Nested-loop join with an arbitrary ON predicate over the
    /// concatenated `[left..., right...]` row.
    JoinLoop {
        /// Left input.
        left: Box<Plan>,
        /// Right input.
        right: Box<Plan>,
        /// Inner or left join.
        join_type: JoinType,
        /// Join predicate (TRUE matches; NULL/0 does not).
        predicate: Expr,
    },
    /// Correlated table-valued `json_each(value[, path])`: for each input row,
    /// evaluate the JSON value and emit one row per array element/object
    /// member with key, value, type, atom, id, parent, fullkey and path columns.
    JsonEach {
        /// Input rows that supply the JSON value expression.
        input: Box<Plan>,
        /// JSON value expression evaluated per input row.
        value: Expr,
        /// Optional path expression (defaults to `$`).
        path: Option<Expr>,
    },
    /// Group-by aggregation over typed group and argument expressions.
    AggregateRows {
        /// Input plan.
        input: Box<Plan>,
        /// Grouping expressions (output first, in order).
        group_by: Vec<Expr>,
        /// Aggregate outputs after the group expressions.
        aggregates: Vec<AggArg>,
    },
    /// Window function evaluation (job 00001286): input rows in their input
    /// order with one appended column per window function.
    Window {
        /// Input plan.
        input: Box<Plan>,
        /// Window functions, in output column order.
        windows: Vec<WindowFunction>,
    },
    /// Stable sort; keys are (column, descending).
    Sort {
        /// Input plan.
        input: Box<Plan>,
        /// Sort keys.
        keys: Vec<(usize, bool)>,
    },
    /// Skip `offset`, take `count` rows.
    Limit {
        /// Input plan.
        input: Box<Plan>,
        /// Maximum rows to return.
        count: usize,
        /// Rows to skip first.
        offset: usize,
    },
    /// Constant rows (sqlite_master / PRAGMA metadata shims).
    Values {
        /// Output rows.
        rows: Vec<Vec<Value>>,
        /// Declared row width (kept when `rows` is empty).
        width: usize,
    },
    /// Append the implicit 1-based rowid as the last column.
    Rowid {
        /// Input plan.
        input: Box<Plan>,
    },
}

fn column(row: &[Value], idx: usize) -> Result<Value, ExecError> {
    row.get(idx)
        .cloned()
        .ok_or(ExecError::ColumnOutOfRange(idx))
}

/// Cast one non-NULL operand the way SQLite casts bitwise/shift operands:
/// through INTEGER (text prefixes parse, reals truncate, blobs read as 0-prefixed).
fn int_operand(value: &Value) -> Result<i64, ExecError> {
    match cast_value(value, "INTEGER").map_err(ExecError::Function)? {
        Value::Int(number) => Ok(number),
        other => Err(ExecError::UnsupportedValue(format!(
            "bitwise operand {other:?} did not cast to INTEGER"
        ))),
    }
}

fn shift_value(value: i64, amount: i64, left: bool) -> i64 {
    // SQLite: a negative shift count reverses direction; |count| >= 64
    // saturates (0 shifting left, the sign bit shifting arithmetic right).
    let (left, amount) = if amount < 0 {
        (!left, amount.checked_neg())
    } else {
        (left, Some(amount))
    };
    match amount {
        Some(count) if count < 64 => {
            if left {
                value.wrapping_shl(count as u32)
            } else {
                value.wrapping_shr(count as u32)
            }
        }
        _ => {
            if left {
                0
            } else if value < 0 {
                -1
            } else {
                0
            }
        }
    }
}

fn bitwise_binary(op: BinOp, left: &Value, right: &Value) -> Result<Value, ExecError> {
    if left.is_null() || right.is_null() {
        return Ok(Value::Null);
    }
    let a = int_operand(left)?;
    let b = int_operand(right)?;
    let result = match op {
        BinOp::BitAnd => a & b,
        BinOp::BitOr => a | b,
        BinOp::ShiftLeft => shift_value(a, b, true),
        BinOp::ShiftRight => shift_value(a, b, false),
        _ => unreachable!("bitwise_binary called with non-bitwise op"),
    };
    Ok(Value::Int(result))
}

fn numeric_binary(
    op: BinOp,
    left: &Value,
    right: &Value,
) -> Result<Value, ExecError> {
    let lf = left.as_f64().unwrap_or(0.0);
    let rf = right.as_f64().unwrap_or(0.0);
    if matches!(op, BinOp::Div | BinOp::Mod) && rf == 0.0 {
        return Ok(Value::Null);
    }
    if let (Value::Int(a), Value::Int(b)) = (left, right) {
        let int_result = match op {
            BinOp::Add => a.checked_add(*b),
            BinOp::Sub => a.checked_sub(*b),
            BinOp::Mul => a.checked_mul(*b),
            BinOp::Div => {
                if *b == -1 && *a == i64::MIN {
                    None
                } else if *b != 0 {
                    Some(a / b)
                } else {
                    None
                }
            }
            BinOp::Mod => {
                if *b != 0 {
                    Some(a % b)
                } else {
                    None
                }
            }
            _ => None,
        };
        if let Some(result) = int_result {
            return Ok(Value::Int(result));
        }
        // Overflow (or the i64::MIN / -1 corner) promotes to REAL.
    }
    let result = match op {
        BinOp::Add => lf + rf,
        BinOp::Sub => lf - rf,
        BinOp::Mul => lf * rf,
        BinOp::Div => lf / rf,
        BinOp::Mod => lf % rf,
        _ => unreachable!("numeric_binary called with non-arithmetic op"),
    };
    Ok(Value::Real(result))
}

/// Evaluate an expression against one row.
pub fn eval_expr(expr: &Expr, row: &[Value]) -> Result<Value, ExecError> {
    eval_expr_ctx(expr, row, &[] as &[Table], &Bindings::default(), None)
}

pub(crate) fn resolve_param(name: &str, bindings: &Bindings) -> Result<Value, ExecError> {
    if let Some(rest) = name.strip_prefix('?') {
        if rest.is_empty() {
            return bindings
                .positional
                .first()
                .cloned()
                .ok_or_else(|| ExecError::UnboundParameter(name.to_string()));
        }
        if let Ok(index) = rest.parse::<usize>() {
            return bindings
                .positional
                .get(index.saturating_sub(1))
                .cloned()
                .ok_or_else(|| ExecError::UnboundParameter(name.to_string()));
        }
    }
    let key = name.trim_start_matches([':', '@', '$']);
    bindings
        .named
        .get(key)
        .or_else(|| bindings.named.get(name))
        .cloned()
        .ok_or_else(|| ExecError::UnboundParameter(name.to_string()))
}

fn in_subquery_result(left: &Value, rows: &[Vec<Value>]) -> Result<Value, ExecError> {
    if left.is_null() {
        return Ok(Value::Null);
    }
    let mut saw_null = false;
    for row in rows {
        let Some(value) = row.first() else {
            continue;
        };
        if value.is_null() {
            saw_null = true;
            continue;
        }
        if values_equal(left, value) {
            return Ok(Value::Int(1));
        }
    }
    if saw_null {
        Ok(Value::Null)
    } else {
        Ok(Value::Int(0))
    }
}

/// Per-execution cache for subquery work that does not depend on the outer
/// row: an uncorrelated subquery's rows are computed once instead of once per
/// outer row (job 00001199). Correlated subqueries over a base-table filter
/// are served by the scan seek path using the outer row's value.
enum SubqueryCacheEntry {
    /// Rows produced by an uncorrelated subquery plan.
    Rows(Vec<Vec<Value>>),
}

thread_local! {
    static SUBQUERY_CACHE: RefCell<Option<HashMap<(usize, u8), Rc<SubqueryCacheEntry>>>> =
        const { RefCell::new(None) };
}

/// Installs a fresh subquery cache for one top-level execution and restores
/// the previous one when execution ends.
struct SubqueryCacheScope {
    previous: Option<HashMap<(usize, u8), Rc<SubqueryCacheEntry>>>,
}

impl SubqueryCacheScope {
    fn enter() -> Self {
        let previous = SUBQUERY_CACHE.with(|cell| cell.borrow_mut().replace(HashMap::new()));
        Self { previous }
    }
}

impl Drop for SubqueryCacheScope {
    fn drop(&mut self) {
        let previous = self.previous.take();
        SUBQUERY_CACHE.with(|cell| {
            *cell.borrow_mut() = previous;
        });
    }
}

fn cached_subquery<T>(
    key: (usize, u8),
    build: impl FnOnce() -> Result<SubqueryCacheEntry, ExecError>,
    render: impl FnOnce(&SubqueryCacheEntry) -> Result<T, ExecError>,
) -> Result<T, ExecError> {
    let cached = SUBQUERY_CACHE.with(|cell| {
        cell.borrow()
            .as_ref()
            .and_then(|map| map.get(&key))
            .cloned()
    });
    let entry = match cached {
        Some(entry) => entry,
        None => {
            let built = Rc::new(build()?);
            SUBQUERY_CACHE.with(|cell| {
                if let Some(map) = cell.borrow_mut().as_mut() {
                    map.insert(key, built.clone());
                }
            });
            built
        }
    };
    render(&entry)
}

fn expr_uses_outer(expr: &Expr) -> bool {
    match expr {
        Expr::Literal(_) | Expr::Column(_) | Expr::Param(_) => false,
        Expr::Outer(_) => true,
        Expr::Binary(left, _, right) => expr_uses_outer(left) || expr_uses_outer(right),
        Expr::Func(_, args) => args.iter().any(expr_uses_outer),
        Expr::FtsSnippet { rowid, .. } => expr_uses_outer(rowid),
        Expr::Case {
            when,
            then,
            otherwise,
        } => expr_uses_outer(when) || expr_uses_outer(then) || expr_uses_outer(otherwise),
        Expr::IsNull(inner) | Expr::Not(inner) | Expr::BitNot(inner) | Expr::Cast(inner, _) => {
            expr_uses_outer(inner)
        }
        Expr::Nocase(inner) => expr_uses_outer(inner),
        Expr::Exists(plan) | Expr::ScalarSubquery(plan) => plan_uses_outer(plan),
        Expr::InSubquery { expr, plan, .. } => expr_uses_outer(expr) || plan_uses_outer(plan),
        Expr::RowInSubquery { exprs, plan, .. } => {
            exprs.iter().any(expr_uses_outer) || plan_uses_outer(plan)
        }
    }
}

fn plan_uses_outer(plan: &Plan) -> bool {
    match plan {
        Plan::Scan(_) | Plan::Values { .. } => false,
        Plan::Search { .. } => false,
        Plan::Compound { left, right, .. } => plan_uses_outer(left) || plan_uses_outer(right),
        Plan::Filter { input, predicate } => plan_uses_outer(input) || expr_uses_outer(predicate),
        Plan::Project { input, exprs } => {
            plan_uses_outer(input) || exprs.iter().any(expr_uses_outer)
        }
        Plan::Join { left, right, .. } => plan_uses_outer(left) || plan_uses_outer(right),
        Plan::Aggregate { input, .. } => plan_uses_outer(input),
        Plan::JoinLoop {
            left,
            right,
            predicate,
            ..
        } => plan_uses_outer(left) || plan_uses_outer(right) || expr_uses_outer(predicate),
        Plan::JsonEach { input, value, path } => {
            plan_uses_outer(input)
                || expr_uses_outer(value)
                || path.as_ref().map(expr_uses_outer).unwrap_or(false)
        }
        Plan::AggregateRows {
            input,
            group_by,
            aggregates,
        } => {
            plan_uses_outer(input)
                || group_by.iter().any(expr_uses_outer)
                || aggregates
                    .iter()
                    .any(|agg| agg.arg.as_ref().map(expr_uses_outer).unwrap_or(false))
        }
        Plan::Window { input, windows } => {
            plan_uses_outer(input)
                || windows.iter().any(|spec| {
                    spec.partition_by.iter().any(expr_uses_outer)
                        || spec.order_by.iter().any(|(expr, _)| expr_uses_outer(expr))
                })
        }
        Plan::Sort { input, .. } => plan_uses_outer(input),
        Plan::Limit { input, .. } => plan_uses_outer(input),
        Plan::Rowid { input } => plan_uses_outer(input),
    }
}

/// A table list plus an optional scanned-table row layout for expression
/// evaluation: when a scan row is evaluated, the scanned table's declared
/// column affinities apply even if `tables` also holds other loaded tables
/// (the bench passes every loaded table). Derived rows (projections over
/// computed rows, aggregate output, HAVING) carry no scanned layout and keep
/// the strict row-width guard.
pub(crate) trait TableView {
    /// The loaded tables (for subquery execution and FTS lookups).
    fn tables(&self) -> &[Table];
    /// The scanned table whose base row is being evaluated, when known.
    fn scan_table(&self) -> Option<&Table>;
}

impl TableView for [Table] {
    fn tables(&self) -> &[Table] {
        self
    }
    fn scan_table(&self) -> Option<&Table> {
        None
    }
}

impl<const N: usize> TableView for [Table; N] {
    fn tables(&self) -> &[Table] {
        self
    }
    fn scan_table(&self) -> Option<&Table> {
        None
    }
}

impl TableView for Vec<Table> {
    fn tables(&self) -> &[Table] {
        self
    }
    fn scan_table(&self) -> Option<&Table> {
        None
    }
}

/// Scan-row evaluation view: the loaded tables plus the scanned table whose
/// own base row is being evaluated (job 00001238).
pub(crate) struct ScanTables<'a> {
    tables: &'a [Table],
    scan: &'a Table,
}

impl TableView for ScanTables<'_> {
    fn tables(&self) -> &[Table] {
        self.tables
    }
    fn scan_table(&self) -> Option<&Table> {
        Some(self.scan)
    }
}

/// Evaluate an expression over one scanned table's base row: the scanned
/// table's declared column affinities apply even when `tables` also holds
/// other loaded tables. Used only for scan-row expressions (projections,
/// scan-predicate fallbacks, streaming aggregate keys/args); derived rows
/// keep the strict guard in [`eval_expr_ctx`].
pub(crate) fn eval_expr_scan(
    expr: &Expr,
    row: &[Value],
    table: &Table,
    tables: &[Table],
    bindings: &Bindings,
    outer: Option<&[Value]>,
) -> Result<Value, ExecError> {
    let view = ScanTables { tables, scan: table };
    eval_expr_ctx(expr, row, &view, bindings, outer)
}

pub(crate) fn eval_expr_ctx<V: TableView + ?Sized>(
    expr: &Expr,
    row: &[Value],
    tables: &V,
    bindings: &Bindings,
    outer: Option<&[Value]>,
) -> Result<Value, ExecError> {
    match expr {
        Expr::Literal(value) => Ok(value.clone()),
        Expr::Param(name) => resolve_param(name, bindings),
        Expr::Outer(index) => outer
            .and_then(|outer_row| outer_row.get(*index))
            .cloned()
            .ok_or(ExecError::ColumnOutOfRange(*index)),
        Expr::RowInSubquery {
            exprs,
            plan,
            negated,
        } => {
            let mut left_values = Vec::with_capacity(exprs.len());
            for item in exprs {
                left_values.push(eval_expr_ctx(item, row, tables, bindings, outer)?);
            }
            let render = |rows: &[Vec<Value>]| -> Value {
                let mut saw_null = false;
                let mut matched = false;
                for candidate in rows {
                    let mut state = Some(true);
                    for (idx, left) in left_values.iter().enumerate() {
                        let right = candidate.get(idx).cloned().unwrap_or(Value::Null);
                        if left.is_null() || right.is_null() {
                            state = None;
                            break;
                        }
                        if !values_equal(left, &right) {
                            state = Some(false);
                            break;
                        }
                    }
                    match state {
                        Some(true) => {
                            matched = true;
                            break;
                        }
                        None => saw_null = true,
                        Some(false) => {}
                    }
                }
                let result = if matched {
                    Value::Int(1)
                } else if saw_null {
                    Value::Null
                } else {
                    Value::Int(0)
                };
                if *negated {
                    match result.truthy() {
                        Some(true) => Value::Int(0),
                        Some(false) => Value::Int(1),
                        None => Value::Null,
                    }
                } else {
                    result
                }
            };
            if !plan_uses_outer(plan) {
                let key = (plan.as_ref() as *const Plan as usize, 2u8);
                return cached_subquery(
                    key,
                    || {
                        execute_inner(plan, tables.tables(), bindings, None)
                            .map(|(rows, _)| SubqueryCacheEntry::Rows(rows))
                    },
                    |entry| match entry {
                        SubqueryCacheEntry::Rows(rows) => Ok(render(rows)),
                        _ => Ok(Value::Null),
                    },
                );
            }
            let (rows, _) = execute_inner(plan, tables.tables(), bindings, Some(row))?;
            Ok(render(&rows))
        }
        Expr::Exists(plan) => {
            if !plan_uses_outer(plan) {
                let key = (plan.as_ref() as *const Plan as usize, 1u8);
                return cached_subquery(
                    key,
                    || {
                        execute_inner(plan, tables.tables(), bindings, None)
                            .map(|(rows, _)| SubqueryCacheEntry::Rows(rows))
                    },
                    |entry| match entry {
                        SubqueryCacheEntry::Rows(rows) => {
                            Ok(Value::Int(u8::from(!rows.is_empty()) as i64))
                        }
                        _ => Ok(Value::Int(0)),
                    },
                );
            }
            let (rows, _) = execute_inner(plan, tables.tables(), bindings, Some(row))?;
            Ok(Value::Int(u8::from(!rows.is_empty()) as i64))
        }
        Expr::InSubquery {
            expr,
            plan,
            negated,
        } => {
            let value = eval_expr_ctx(expr, row, tables, bindings, outer)?;
            let render = |rows: &[Vec<Value>]| -> Result<Value, ExecError> {
                let result = in_subquery_result(&value, rows)?;
                if *negated {
                    Ok(match result.truthy() {
                        Some(true) => Value::Int(0),
                        Some(false) => Value::Int(1),
                        None => Value::Null,
                    })
                } else {
                    Ok(result)
                }
            };
            if !plan_uses_outer(plan) {
                let key = (plan.as_ref() as *const Plan as usize, 3u8);
                return cached_subquery(
                    key,
                    || {
                        execute_inner(plan, tables.tables(), bindings, None)
                            .map(|(rows, _)| SubqueryCacheEntry::Rows(rows))
                    },
                    |entry| match entry {
                        SubqueryCacheEntry::Rows(rows) => render(rows),
                        _ => Ok(Value::Null),
                    },
                );
            }
            let (rows, _) = execute_inner(plan, tables.tables(), bindings, Some(row))?;
            render(&rows)
        }
        Expr::ScalarSubquery(plan) => {
            let first = |rows: &[Vec<Value>]| -> Value {
                rows.first()
                    .and_then(|row| row.first())
                    .cloned()
                    .unwrap_or(Value::Null)
            };
            if !plan_uses_outer(plan) {
                let key = (plan.as_ref() as *const Plan as usize, 4u8);
                return cached_subquery(
                    key,
                    || {
                        execute_inner(plan, tables.tables(), bindings, None)
                            .map(|(rows, _)| SubqueryCacheEntry::Rows(rows))
                    },
                    |entry| match entry {
                        SubqueryCacheEntry::Rows(rows) => Ok(first(rows)),
                        _ => Ok(Value::Null),
                    },
                );
            }
            let (rows, _) = execute_inner(plan, tables.tables(), bindings, Some(row))?;
            Ok(first(&rows))
        }
        Expr::Column(idx) => column(row, *idx),
        Expr::IsNull(inner) => Ok(Value::Int(u8::from(
            eval_expr_ctx(inner, row, tables, bindings, outer)?.is_null(),
        ) as i64)),
        Expr::Not(inner) => Ok(match eval_expr_ctx(inner, row, tables, bindings, outer)?.truthy() {
            Some(true) => Value::Int(0),
            Some(false) => Value::Int(1),
            None => Value::Null,
        }),
        Expr::BitNot(inner) => {
            let value = eval_expr_ctx(inner, row, tables, bindings, outer)?;
            if value.is_null() {
                Ok(Value::Null)
            } else {
                Ok(Value::Int(!int_operand(&value)?))
            }
        }
        Expr::Cast(inner, type_name) => {
            let value = eval_expr_ctx(inner, row, tables, bindings, outer)?;
            cast_value(&value, type_name).map_err(ExecError::Function)
        }
        Expr::Nocase(inner) => {
            let value = eval_expr_ctx(inner, row, tables, bindings, outer)?;
            Ok(jawnql_functions::nocase_fold(&value))
        }
        Expr::Case {
            when,
            then,
            otherwise,
        } => {
            if eval_expr_ctx(when, row, tables, bindings, outer)?.truthy() == Some(true) {
                eval_expr_ctx(then, row, tables, bindings, outer)
            } else {
                eval_expr_ctx(otherwise, row, tables, bindings, outer)
            }
        }
        Expr::Func(name, args) => {
            let mut values = Vec::with_capacity(args.len());
            for arg in args {
                values.push(eval_expr_ctx(arg, row, tables, bindings, outer)?);
            }
            eval_scalar(name, &values).map_err(ExecError::Function)
        }
        Expr::FtsSnippet {
            table,
            query,
            rowid,
            column,
            before,
            after,
            ellipsis,
            tokens,
            highlight,
        } => {
            let id = eval_expr_ctx(rowid, row, tables, bindings, outer)?;
            let rowid = match id {
                Value::Int(n) if n >= 0 => n as u64,
                _ => return Ok(Value::Null),
            };
            let Some(found) = tables.tables()
                .iter()
                .find(|candidate| candidate.name.eq_ignore_ascii_case(table))
            else {
                return Ok(Value::Null);
            };
            let index = table_fts_index(found)?;
            let Some(scan_row) = index.row(rowid) else {
                return Ok(Value::Null);
            };
            let text = if *column < 0 {
                scan_row.values.first().cloned().unwrap_or_default()
            } else {
                scan_row
                    .values
                    .get(*column as usize)
                    .cloned()
                    .unwrap_or_default()
            };
            let terms = fts_query_terms(query);
            Ok(Value::Text(fts_snippet(
                &text, &terms, before, after, ellipsis, *tokens, *highlight,
            )))
        }
        Expr::Binary(left, op, right) => {
            let lv = eval_expr_ctx(left, row, tables, bindings, outer)?;
            // Short-circuit the collapsing AND/OR cases so a NULL/false
            // identity does not need the other side.
            match op {
                BinOp::And => {
                    if lv.truthy() == Some(false) {
                        return Ok(Value::Int(0));
                    }
                    let rv = eval_expr_ctx(right, row, tables, bindings, outer)?;
                    return Ok(match (lv.truthy(), rv.truthy()) {
                        (Some(true), Some(true)) => Value::Int(1),
                        (Some(false), _) | (_, Some(false)) => Value::Int(0),
                        _ => Value::Null,
                    });
                }
                BinOp::Or => {
                    if lv.truthy() == Some(true) {
                        return Ok(Value::Int(1));
                    }
                    let rv = eval_expr_ctx(right, row, tables, bindings, outer)?;
                    return Ok(match (lv.truthy(), rv.truthy()) {
                        (Some(true), _) | (_, Some(true)) => Value::Int(1),
                        (Some(false), Some(false)) => Value::Int(0),
                        _ => Value::Null,
                    });
                }
                _ => {}
            }
            let rv = eval_expr_ctx(right, row, tables, bindings, outer)?;
            match op {
                BinOp::Eq | BinOp::Ne | BinOp::Lt | BinOp::Le | BinOp::Gt | BinOp::Ge => {
                    if lv.is_null() || rv.is_null() {
                        return Ok(Value::Null);
                    }
                    let affinity_of = |expr: &Expr| -> Option<Affinity> {
                        // `col COLLATE NOCASE` keeps the column's affinity
                        // (SQLite applies affinity before the collation, job
                        // 00001283).
                        let expr = match expr {
                            Expr::Nocase(inner) => inner.as_ref(),
                            other => other,
                        };
                        let Expr::Column(idx) = expr else {
                            return None;
                        };
                        // A scan-row evaluation names the scanned table: its
                        // declared column affinity applies even when the
                        // executor holds more loaded tables than the row spans
                        // (`select (timestamp <= 0) from appointments` with a
                        // bench that passes every loaded table).
                        if let Some(table) = tables.scan_table() {
                            if table.column_affinities.is_empty() || *idx >= table.columns.len() {
                                return None;
                            }
                            return Some(table.column_affinity(*idx));
                        }
                        // Derived rows (aggregate output, GROUP BY/HAVING,
                        // projected rows) carry no scanned table: only a row
                        // matching the concatenated base-table layout carries
                        // the base columns and computed rows must not borrow a
                        // base column's affinity by position.
                        let table_list = tables.tables();
                        let total_width: usize = table_list.iter().map(|t| t.columns.len()).sum();
                        if row.len() != total_width {
                            return None;
                        }
                        let mut offset = 0usize;
                        for table in table_list {
                            let width = table.columns.len();
                            if *idx < offset + width {
                                if table.column_affinities.is_empty() {
                                    return None;
                                }
                                return Some(table.column_affinity(*idx - offset));
                            }
                            offset += width;
                        }
                        None
                    };
                    let ordering = compare_affine(&lv, &rv, affinity_of(left), affinity_of(right));
                    // COLLATE NOCASE on either operand (job 00001283) folds
                    // both sides' ASCII letters before the compare, as SQLite's
                    // NOCASE collation does; one side alone evaluates folded.
                    let nocase = matches!(left.as_ref(), Expr::Nocase(_))
                        || matches!(right.as_ref(), Expr::Nocase(_));
                    let ordering = if nocase {
                        let (lf, rf) = (
                            jawnql_functions::nocase_fold(&lv),
                            jawnql_functions::nocase_fold(&rv),
                        );
                        compare_affine(&lf, &rf, affinity_of(left), affinity_of(right))
                    } else {
                        ordering
                    };
                    let truth = match op {
                        BinOp::Eq => ordering == Ordering::Equal,
                        BinOp::Ne => ordering != Ordering::Equal,
                        BinOp::Lt => ordering == Ordering::Less,
                        BinOp::Le => ordering != Ordering::Greater,
                        BinOp::Gt => ordering == Ordering::Greater,
                        BinOp::Ge => ordering != Ordering::Less,
                        _ => unreachable!(),
                    };
                    Ok(Value::Int(u8::from(truth) as i64))
                }
                BinOp::Add | BinOp::Sub | BinOp::Mul | BinOp::Div | BinOp::Mod => {
                    if lv.is_null() || rv.is_null() {
                        Ok(Value::Null)
                    } else {
                        numeric_binary(*op, &lv, &rv)
                    }
                }
                BinOp::Concat => {
                    if lv.is_null() || rv.is_null() {
                        Ok(Value::Null)
                    } else {
                        Ok(Value::Text(format!("{}{}", lv.to_text(), rv.to_text())))
                    }
                }
                BinOp::BitAnd | BinOp::BitOr | BinOp::ShiftLeft | BinOp::ShiftRight => {
                    bitwise_binary(*op, &lv, &rv)
                }
                BinOp::Like => {
                    // x LIKE pattern: eval_scalar takes (pattern, string).
                    eval_scalar("like", &[rv, lv]).map_err(ExecError::Function)
                }
                BinOp::Glob => eval_scalar("glob", &[rv, lv]).map_err(ExecError::Function),
                BinOp::And | BinOp::Or => unreachable!("handled above"),
            }
        }
    }
}

/// Join-key encoding: type-tagged, numeric-unifying (1 ≡ 1.0), with NULLs
/// sharing one key (join equality still excludes NULL keys at match time).
pub(crate) fn join_key(value: &Value) -> String {
    match value {
        Value::Null => "N;".to_string(),
        Value::Int(v) => format!("I{};", v),
        Value::Real(v) => {
            if v.fract() == 0.0 && *v >= i64::MIN as f64 && *v <= i64::MAX as f64 {
                format!("I{};", *v as i64)
            } else {
                format!("R{};", v.to_bits())
            }
        }
        Value::Text(text) => format!("T{}:{};", text.len(), text),
        Value::RawText(bytes) => format!(
            "T{}:{};",
            bytes.len(),
            bytes.iter().map(|b| format!("{:02x}", b)).collect::<String>()
        ),
        Value::Blob(bytes) => format!(
            "B{}:{};",
            bytes.len(),
            bytes.iter().map(|b| format!("{:02x}", b)).collect::<String>()
        ),
    }
}

/// Fold one group-key value into an FNV-1a hash using the same canonical,
/// numeric-unifying form as [`join_key`] (1 ≡ 1.0, NULLs together) without
/// allocating the encoded String (job 00001271).
fn group_key_value_hash(value: &Value, hash: &mut u64) {
    const PRIME: u64 = 0x100000001b3;
    let mut mix = |bytes: &[u8]| {
        for byte in bytes {
            *hash ^= u64::from(*byte);
            *hash = hash.wrapping_mul(PRIME);
        }
    };
    match value {
        Value::Null => mix(b"N;"),
        Value::Int(v) => {
            mix(b"I");
            mix(&v.to_le_bytes());
        }
        Value::Real(v) => {
            if v.fract() == 0.0 && *v >= i64::MIN as f64 && *v <= i64::MAX as f64 {
                mix(b"I");
                mix(&(*v as i64).to_le_bytes());
            } else {
                mix(b"R");
                mix(&v.to_bits().to_le_bytes());
            }
        }
        Value::Text(text) => {
            mix(b"T");
            mix(&text.len().to_le_bytes());
            mix(text.as_bytes());
        }
        Value::RawText(bytes) => {
            mix(b"T");
            mix(&bytes.len().to_le_bytes());
            mix(bytes);
        }
        Value::Blob(bytes) => {
            mix(b"B");
            mix(&bytes.len().to_le_bytes());
            mix(bytes);
        }
    }
}

/// Whether two group-key values are equal under [`join_key`]'s
/// numeric-unifying encoding, compared without building the encoding.
fn group_key_value_eq(a: &Value, b: &Value) -> bool {
    let as_integral = |v: &Value| -> Option<i64> {
        match v {
            Value::Int(n) => Some(*n),
            Value::Real(r)
                if r.fract() == 0.0 && *r >= i64::MIN as f64 && *r <= i64::MAX as f64 =>
            {
                Some(*r as i64)
            }
            _ => None,
        }
    };
    match (a, b) {
        (Value::Null, Value::Null) => true,
        (Value::Text(x), Value::Text(y)) => x == y,
        (Value::Text(x), Value::RawText(y)) => x.as_bytes() == y.as_slice(),
        (Value::RawText(x), Value::Text(y)) => x.as_slice() == y.as_bytes(),
        (Value::RawText(x), Value::RawText(y)) => x == y,
        (Value::Blob(x), Value::Blob(y)) => x == y,
        _ => match (as_integral(a), as_integral(b)) {
            (Some(x), Some(y)) => x == y,
            _ => match (a, b) {
                (Value::Real(x), Value::Real(y)) => x.to_bits() == y.to_bits(),
                _ => false,
            },
        },
    }
}

/// Execute a plan against named in-memory tables, returning output rows.
pub fn execute(plan: &Plan, tables: &[Table]) -> Result<Vec<Vec<Value>>, ExecError> {
    execute_with_bindings(plan, tables, &Bindings::default())
}

/// Execute a plan with positional `?`/`?N` parameter bindings.
pub fn execute_with_params(
    plan: &Plan,
    tables: &[Table],
    params: &[Value],
) -> Result<Vec<Vec<Value>>, ExecError> {
    execute_with_bindings(
        plan,
        tables,
        &Bindings {
            positional: params.to_vec(),
            named: BTreeMap::new(),
        },
    )
}

/// Execute a plan with named `:name`/`@name`/`$name` parameter bindings.
pub fn execute_with_named(
    plan: &Plan,
    tables: &[Table],
    named: &[(&str, Value)],
) -> Result<Vec<Vec<Value>>, ExecError> {
    let mut map = BTreeMap::new();
    for (key, value) in named {
        map.insert((*key).to_string(), value.clone());
    }
    execute_with_bindings(
        plan,
        tables,
        &Bindings {
            positional: Vec::new(),
            named: map,
        },
    )
}

fn execute_with_bindings(
    plan: &Plan,
    tables: &[Table],
    bindings: &Bindings,
) -> Result<Vec<Vec<Value>>, ExecError> {
    let _cache = SubqueryCacheScope::enter();
    Ok(execute_inner(plan, tables.tables(), bindings, None)?.0)
}

fn find_table<'a>(tables: &'a [Table], name: &str) -> Result<&'a Table, ExecError> {
    tables
        .iter()
        .find(|table| &table.name == name)
        .ok_or_else(|| ExecError::UnknownTable(name.to_string()))
}

/// Recognise a scan with an optional single filter and return its table name
/// and predicate.
fn scan_filter<'a>(plan: &'a Plan) -> Option<(&'a str, Option<&'a Expr>)> {
    match plan {
        Plan::Scan(name) => Some((name.as_str(), None)),
        Plan::Filter { input, predicate } => match input.as_ref() {
            Plan::Scan(name) => Some((name.as_str(), Some(predicate))),
            _ => None,
        },
        _ => None,
    }
}

/// Lock a Table's seek cache, recovering from poisoning (the cache
/// is derived state; a panicked builder leaves it merely incomplete).
fn seek_cache_lock(
    table: &Table,
) -> std::sync::MutexGuard<'_, std::collections::BTreeMap<usize, std::sync::Arc<Vec<(Value, usize)>>>>
{
    table
        .seek_cache
        .lock()
        .unwrap_or_else(|poisoned| poisoned.into_inner())
}

type SeekIndex = std::sync::Arc<Vec<(Value, usize)>>;

/// The sorted seek index for one column: (key value, row index) entries
/// sorted by the SQLite comparison order then row index, NULL keys
/// excluded (no comparison with a non-null literal is ever true for a
/// NULL key). Built once per table+column and cached in the table.
fn column_seek_index(
    table: &Table,
    col: usize,
) -> Result<SeekIndex, ExecError> {
    if let Some(index) = seek_cache_lock(table).get(&col) {
        return Ok(std::sync::Arc::clone(index));
    }
    let mut entries: Vec<(Value, usize)> = Vec::new();
    for (idx, row) in table.rows.iter().enumerate() {
        let key = column(row, col)?;
        if !key.is_null() {
            entries.push((key, idx));
        }
    }
    entries.sort_unstable_by(|a, b| cmp_values(&a.0, &b.0).then_with(|| a.1.cmp(&b.1)));
    let index: SeekIndex = std::sync::Arc::new(entries);
    seek_cache_lock(table).insert(col, std::sync::Arc::clone(&index));
    Ok(index)
}

/// One seekable comparison key: a literal value, or an index into the
/// enclosing query's row for a correlated column-to-outer-column comparison.
enum SeekKey<'a> {
    Literal(&'a Value),
    Outer(usize),
}

/// Collect the OR trees of `column = literal` equalities on one column that
/// are conjuncts of the predicate's AND tree — the expression shape an
/// `IN (literal, ...)` list lowers to (job 00001249), beside other filters
/// such as `lower(source) IN (...) AND (type = 'start' OR type = 'record')`.
/// Each conjunct is an independent complete superset seek, so the caller
/// can intersect them (job 00001279).
fn collect_in_list_conjuncts<'a>(predicate: &'a Expr, out: &mut Vec<(usize, Vec<&'a Value>)>) {
    match predicate {
        Expr::Binary(left, BinOp::And, right) => {
            collect_in_list_conjuncts(left, out);
            collect_in_list_conjuncts(right, out);
        }
        Expr::Binary(_, BinOp::Or, _) => {
            let mut col = None;
            let mut values = Vec::new();
            if in_list_equalities(predicate, &mut col, &mut values) {
                if let Some(col) = col {
                    out.push((col, values));
                }
            }
        }
        _ => {}
    }
}

/// Collect the non-negated `column IN (uncorrelated subquery)` conjuncts of
/// the predicate's AND tree. The subquery's rows are cached per execution
/// (job 00001199), and their first-column values are an equality list over
/// `column`, so the subquery feeds the same column seek as a literal list
/// (job 00001279). `NOT IN` matches almost every row and is left to the
/// scan.
fn collect_in_subqueries<'a>(predicate: &'a Expr, out: &mut Vec<(usize, &'a Plan)>) {
    match predicate {
        Expr::Binary(left, BinOp::And, right) => {
            collect_in_subqueries(left, out);
            collect_in_subqueries(right, out);
        }
        Expr::InSubquery {
            expr,
            plan,
            negated,
        } => {
            if !*negated && !plan_uses_outer(plan) {
                if let Expr::Column(col) = expr.as_ref() {
                    out.push((*col, plan.as_ref()));
                }
            }
        }
        _ => {}
    }
}

/// Seek subset for `column = literal1 OR ...`: the union of each literal's
/// equality positions in the column's sorted seek index, row-ordered and
/// deduplicated. `None` when the majority check prefers a plain scan (ordered
/// callers).
fn equality_list_subset(
    table: &Table,
    col: usize,
    values: &[&Value],
    ordered: bool,
) -> Result<Option<Vec<usize>>, ExecError> {
    let entries = column_seek_index(table, col)?;
    let mut subset: Vec<usize> = Vec::new();
    for literal in values {
        if literal.is_null() {
            continue;
        }
        let coerced = if table.column_affinities.is_empty() {
            (*literal).clone()
        } else {
            apply_affinity(table.column_affinity(col), literal)
        };
        let lower = entries.partition_point(|e| cmp_values(&e.0, &coerced) == Ordering::Less);
        let upper = entries.partition_point(|e| cmp_values(&e.0, &coerced) != Ordering::Greater);
        subset.extend(entries[lower..upper].iter().map(|e| e.1));
    }
    subset.sort_unstable();
    subset.dedup();
    if ordered && subset.len() * 2 > table.rows.len() {
        return Ok(None);
    }
    Ok(Some(subset))
}

/// Collect the column-vs-literal and column-vs-outer-column comparisons in a
/// predicate's AND tree, flipping the operator when the value is on the left.
fn collect_seek_comparisons<'a>(
    predicate: &'a Expr,
    out: &mut Vec<(usize, BinOp, SeekKey<'a>)>,
) {
    match predicate {
        Expr::Binary(left, BinOp::And, right) => {
            collect_seek_comparisons(left, out);
            collect_seek_comparisons(right, out);
        }
        Expr::Binary(left, op, right) => {
            let flipped = match op {
                BinOp::Lt => BinOp::Gt,
                BinOp::Le => BinOp::Ge,
                BinOp::Gt => BinOp::Lt,
                BinOp::Ge => BinOp::Le,
                other => *other,
            };
            match (left.as_ref(), right.as_ref()) {
                (Expr::Column(idx), Expr::Literal(value)) => {
                    out.push((*idx, *op, SeekKey::Literal(value)))
                }
                (Expr::Literal(value), Expr::Column(idx)) => {
                    out.push((*idx, flipped, SeekKey::Literal(value)))
                }
                (Expr::Column(idx), Expr::Outer(index)) => {
                    out.push((*idx, *op, SeekKey::Outer(*index)))
                }
                (Expr::Outer(index), Expr::Column(idx)) => {
                    out.push((*idx, flipped, SeekKey::Outer(*index)))
                }
                _ => {}
            }
        }
        _ => {}
    }
}

/// Collect a pure OR tree of `column = literal` equality comparisons on one
/// column — the expression shape an `IN (...)` list lowers to (job 00001249).
/// Returns false when any leaf is something else or the columns differ, so
/// callers only use the result as a superset seek.
fn in_list_equalities<'a>(
    predicate: &'a Expr,
    col: &mut Option<usize>,
    values: &mut Vec<&'a Value>,
) -> bool {
    match predicate {
        Expr::Binary(left, BinOp::Or, right) => {
            in_list_equalities(left, col, values) && in_list_equalities(right, col, values)
        }
        Expr::Binary(left, BinOp::Eq, right) => match (left.as_ref(), right.as_ref()) {
            (Expr::Column(idx), Expr::Literal(value))
            | (Expr::Literal(value), Expr::Column(idx)) => {
                if let Some(existing) = *col {
                    if existing != *idx {
                        return false;
                    }
                } else {
                    *col = Some(*idx);
                }
                values.push(value);
                true
            }
            _ => false,
        },
        _ => false,
    }
}

/// True when the predicate is exactly an `IN (literal, ...)` list: the pure
/// OR tree of `column = literal` equalities on one column. Its equality seek
/// compares the same affine-coerced literal the tree's leaves compare, so the
/// seek subset is exact and its length is the row count (job 00001279).
fn is_pure_in_list(predicate: &Expr) -> bool {
    matches!(predicate, Expr::Binary(_, BinOp::Or, _)) && {
        let mut col = None;
        let mut values = Vec::new();
        in_list_equalities(predicate, &mut col, &mut values) && col.is_some()
    }
}

/// Intersect row-ordered subsets so the tightest equality conjunct drives
/// the scan. Each subset is a sorted superset of the matching rows, so an
/// intersection is a superset too (an empty one matches no row).
fn intersect_subsets(mut subsets: Vec<Vec<usize>>) -> Option<Vec<usize>> {
    subsets.sort_by_key(Vec::len);
    let mut iter = subsets.into_iter();
    let mut acc = iter.next()?;
    for other in iter {
        let mut next = Vec::new();
        let (mut i, mut j) = (0, 0);
        while i < acc.len() && j < other.len() {
            match acc[i].cmp(&other[j]) {
                Ordering::Less => i += 1,
                Ordering::Greater => j += 1,
                Ordering::Equal => {
                    next.push(acc[i]);
                    i += 1;
                    j += 1;
                }
            }
        }
        acc = next;
        if acc.is_empty() {
            break;
        }
    }
    Some(acc)
}

/// Resolve a scan predicate to a seek subset of row indexes via a cached
/// sorted single-column index, when the predicate contains a seekable
/// column-vs-literal comparison (equality preferred, else a range
/// bound). The full predicate is still evaluated for every candidate
/// row by callers, so the subset only needs to be a superset of the
/// matches. Equality-family conjuncts are the `column = literal`/`outer`
/// comparisons, the `column IN (literal, ...)` OR tree (job 00001249) and
/// `column IN (uncorrelated subquery)` whose cached rows feed the same
/// equality list (job 00001279); every one of them is its own superset, so
/// they are intersected and the tightest conjunct drives the scan. With
/// `ordered`, only equality seeks are used and indexes are restored to row
/// order (results that must preserve scan order); without it, range bounds
/// are used and indexes come back in key order (callers whose result order
/// does not depend on scan order, such as top-N selection). `None` means
/// "fall back to the full scan".
fn seek_subset(
    table: &Table,
    predicate: Option<&Expr>,
    ordered: bool,
    outer: Option<&[Value]>,
    tables: &[Table],
    bindings: &Bindings,
) -> Result<Option<Vec<usize>>, ExecError> {
    let Some(predicate) = predicate else {
        return Ok(None);
    };
    // IN-list predicate (an OR tree of `column = literal` equalities on one
    // column): the union of the equality seeks is a complete superset of the
    // matching rows and avoids a full scan (job 00001249).
    if matches!(predicate, Expr::Binary(_, BinOp::Or, _)) {
        let mut col = None;
        let mut values = Vec::new();
        if in_list_equalities(predicate, &mut col, &mut values) {
            if let Some(col) = col {
                return equality_list_subset(table, col, &values, ordered);
            }
        }
    }
    let mut comparisons: Vec<(usize, BinOp, SeekKey<'_>)> = Vec::new();
    collect_seek_comparisons(predicate, &mut comparisons);
    let mut subsets: Vec<Vec<usize>> = Vec::new();
    for (col, op, key) in &comparisons {
        if *op != BinOp::Eq {
            continue;
        }
        let literal: Value = match key {
            SeekKey::Literal(value) => (*value).clone(),
            SeekKey::Outer(index) => match outer.and_then(|row| row.get(*index)) {
                Some(value) => value.clone(),
                // A missing or NULL outer operand makes the comparison never
                // true, so the AND matches no row.
                None => return Ok(Some(Vec::new())),
            },
        };
        if literal.is_null() {
            // No comparison against NULL is ever true, so an AND containing
            // this comparison matches no row.
            return Ok(Some(Vec::new()));
        }
        if let Some(subset) = equality_list_subset(table, *col, &[&literal], ordered)? {
            subsets.push(subset);
        }
    }
    let mut in_lists: Vec<(usize, Vec<&Value>)> = Vec::new();
    collect_in_list_conjuncts(predicate, &mut in_lists);
    for (col, values) in &in_lists {
        if let Some(subset) = equality_list_subset(table, *col, values, ordered)? {
            subsets.push(subset);
        }
    }
    let mut in_subqueries: Vec<(usize, &Plan)> = Vec::new();
    collect_in_subqueries(predicate, &mut in_subqueries);
    for (col, plan) in in_subqueries {
        let key = (plan as *const Plan as usize, 3u8);
        let subset = cached_subquery(
            key,
            || {
                execute_inner(plan, tables, bindings, None)
                    .map(|(rows, _)| SubqueryCacheEntry::Rows(rows))
            },
            |entry| match entry {
                SubqueryCacheEntry::Rows(rows) => {
                    let values: Vec<&Value> = rows.iter().filter_map(|row| row.first()).collect();
                    equality_list_subset(table, col, &values, ordered)
                }
                _ => Ok(None),
            },
        )?;
        if let Some(subset) = subset {
            subsets.push(subset);
        }
    }
    if !subsets.is_empty() {
        return Ok(intersect_subsets(subsets));
    }
    // No equality-family seek: prefer a range bound, which ordered callers
    // skip because their result must stay in scan order.
    let Some((col, op, key)) = comparisons
        .iter()
        .find(|(_, op, _)| matches!(op, BinOp::Gt | BinOp::Ge | BinOp::Lt | BinOp::Le))
    else {
        return Ok(None);
    };
    let (col, op, key) = (*col, *op, key);
    let owned: Value;
    let literal: &Value = match key {
        SeekKey::Literal(value) => value,
        SeekKey::Outer(index) => match outer.and_then(|row| row.get(*index)) {
            Some(value) => {
                owned = value.clone();
                &owned
            }
            // A missing or NULL outer operand makes the comparison never true.
            None => return Ok(Some(Vec::new())),
        },
    };
    if literal.is_null() {
        // No comparison against NULL is ever true, so an AND containing
        // this comparison matches no row.
        return Ok(Some(Vec::new()));
    }
    if ordered {
        return Ok(None);
    }
    let probe = if table.column_affinities.is_empty() { literal.clone() } else { apply_affinity(table.column_affinity(col), literal) };
    let entries = column_seek_index(table, col)?;
    let lower = entries.partition_point(|e| cmp_values(&e.0, &probe) == Ordering::Less);
    let upper = entries.partition_point(|e| cmp_values(&e.0, &probe) != Ordering::Greater);
    let (start, end) = match op {
        BinOp::Eq => (lower, upper),
        BinOp::Gt => (upper, entries.len()),
        BinOp::Ge => (lower, entries.len()),
        BinOp::Lt => (0, lower),
        BinOp::Le => (0, upper),
        _ => return Ok(None),
    };
    let mut subset: Vec<usize> = entries[start..end].iter().map(|e| e.1).collect();
    if ordered {
        if subset.len() * 2 > table.rows.len() {
            // A majority class is cheaper to find by scanning than by
            // restoring row order over the seek result.
            return Ok(None);
        }
        subset.sort_unstable();
    }
    Ok(Some(subset))
}

/// `lower(col) <op> literal` / `upper(col) <op> literal` (either operand
/// order) for Eq/Ne over a Text cell: SQLite's built-ins fold ASCII letters
/// only, so the column bytes are ASCII-folded in place and compared with the
/// literal exactly. `None` falls back to the general evaluator.
fn case_folded_compare(
    left: &Expr,
    op: &BinOp,
    right: &Expr,
    row: &[Value],
) -> Result<Option<bool>, ExecError> {
    let op = *op;
    let flipped = match op {
        BinOp::Lt => BinOp::Gt,
        BinOp::Le => BinOp::Ge,
        BinOp::Gt => BinOp::Lt,
        BinOp::Ge => BinOp::Le,
        other => other,
    };
    let (func_expr, literal, op) = match (left, right) {
        (func @ Expr::Func(_, _), Expr::Literal(value)) => (func, value, op),
        (Expr::Literal(value), func @ Expr::Func(_, _)) => (func, value, flipped),
        _ => return Ok(None),
    };
    if !matches!(op, BinOp::Eq | BinOp::Ne) {
        return Ok(None);
    }
    let Expr::Func(name, args) = func_expr else {
        return Ok(None);
    };
    if args.len() != 1 {
        return Ok(None);
    }
    let upper = if name.eq_ignore_ascii_case("lower") {
        false
    } else if name.eq_ignore_ascii_case("upper") {
        true
    } else {
        return Ok(None);
    };
    let Expr::Column(idx) = &args[0] else {
        return Ok(None);
    };
    let Value::Text(pattern) = literal else {
        return Ok(None);
    };
    let actual = row.get(*idx).ok_or(ExecError::ColumnOutOfRange(*idx))?;
    let Value::Text(text) = actual else {
        // NULL and non-text operands go through the general evaluator.
        return Ok(None);
    };
    let bytes = text.as_bytes();
    let pattern_bytes = pattern.as_bytes();
    let equal = bytes.len() == pattern_bytes.len()
        && bytes.iter().zip(pattern_bytes).all(|(a, b)| {
            let folded = if upper {
                a.to_ascii_uppercase()
            } else {
                a.to_ascii_lowercase()
            };
            folded == *b
        });
    Ok(Some(if op == BinOp::Eq { equal } else { !equal }))
}

/// `CAST(col AS type) <op> literal` (either operand order): cast the borrowed
/// cell and compare with SQLite storage-class semantics (a cast result has no
/// affinity), matching the general evaluator's path (job 00001278).
fn cast_column_compare(
    left: &Expr,
    op: &BinOp,
    right: &Expr,
    row: &[Value],
) -> Result<Option<bool>, ExecError> {
    let op = *op;
    let reversed = match op {
        BinOp::Lt => BinOp::Gt,
        BinOp::Le => BinOp::Ge,
        BinOp::Gt => BinOp::Lt,
        BinOp::Ge => BinOp::Le,
        other => other,
    };
    let (cast_expr, literal, op) = match (left, right) {
        (cast @ Expr::Cast(_, _), Expr::Literal(value)) => (cast, value, op),
        (Expr::Literal(value), cast @ Expr::Cast(_, _)) => (cast, value, reversed),
        _ => return Ok(None),
    };
    if !matches!(
        op,
        BinOp::Eq | BinOp::Ne | BinOp::Lt | BinOp::Le | BinOp::Gt | BinOp::Ge
    ) {
        return Ok(None);
    }
    let Expr::Cast(inner, type_name) = cast_expr else {
        return Ok(None);
    };
    let Expr::Column(idx) = inner.as_ref() else {
        return Ok(None);
    };
    let actual = row.get(*idx).ok_or(ExecError::ColumnOutOfRange(*idx))?;
    if actual.is_null() {
        // A comparison with NULL is SQL NULL; fall back to the general
        // evaluator so a NOT above it stays NULL (three-valued logic).
        return Ok(None);
    }
    let casted = cast_value(actual, type_name.as_str()).map_err(ExecError::Function)?;
    match fast_compare(&casted, op, literal, None, None) {
        Some(result) => Ok(Some(result)),
        None => Ok(None),
    }
}

/// Compare a row value with a literal using SQLite comparison semantics; the
/// caller has already resolved the column operand. `None` means the operator
/// needs the general expression evaluator.
fn fast_compare(
    left: &Value,
    op: BinOp,
    right: &Value,
    left_affinity: Option<Affinity>,
    right_affinity: Option<Affinity>,
) -> Option<bool> {
    if left.is_null() || right.is_null() {
        return match op {
            BinOp::Eq | BinOp::Ne | BinOp::Lt | BinOp::Le | BinOp::Gt | BinOp::Ge => Some(false),
            _ => None,
        };
    }
    let ordering = compare_affine(left, right, left_affinity, right_affinity);
    match op {
        BinOp::Eq => Some(ordering == Ordering::Equal),
        BinOp::Ne => Some(ordering != Ordering::Equal),
        BinOp::Lt => Some(ordering == Ordering::Less),
        BinOp::Le => Some(ordering != Ordering::Greater),
        BinOp::Gt => Some(ordering == Ordering::Greater),
        BinOp::Ge => Some(ordering != Ordering::Less),
        _ => None,
    }
}

/// Byte-wise literal-prefix test for the LIKE/GLOB fast reject: ASCII
/// case-insensitive for LIKE, exact for GLOB.
fn like_prefix_matches(text: &str, prefix: &[u8], case_insensitive: bool) -> bool {
    let bytes = text.as_bytes();
    bytes.len() >= prefix.len()
        && bytes
            .iter()
            .zip(prefix.iter())
            .all(|(a, p)| if case_insensitive { a.eq_ignore_ascii_case(p) } else { a == p })
}

/// Evaluate a scan predicate directly over a borrowed row. Column-vs-literal
/// comparisons and their AND/OR/NOT chains avoid the general expression
/// evaluator; every other shape falls back to it unchanged. WHERE truthiness
/// keeps only rows whose three-valued result is TRUE.
fn eval_scan_predicate(
    predicate: &Expr,
    row: &[Value],
    table: &Table,
    tables: &[Table],
    bindings: &Bindings,
    outer: Option<&[Value]>,
) -> Result<bool, ExecError> {
    Ok(eval_scan_predicate_3v(predicate, row, table, tables, bindings, outer)? == Some(true))
}

/// Three-valued scan predicate: `Some(true)` is TRUE, `Some(false)` FALSE and
/// `None` SQL NULL. The AND/OR/NOT arms follow SQLite's three-valued logic so
/// a NOT over a NULL comparison stays NULL instead of turning true.
fn eval_scan_predicate_3v(
    predicate: &Expr,
    row: &[Value],
    table: &Table,
    tables: &[Table],
    bindings: &Bindings,
    outer: Option<&[Value]>,
) -> Result<Option<bool>, ExecError> {
    match predicate {
        Expr::Binary(left, BinOp::And, right) => {
            let left = eval_scan_predicate_3v(left, row, table, tables, bindings, outer)?;
            if left == Some(false) {
                return Ok(Some(false));
            }
            let right = eval_scan_predicate_3v(right, row, table, tables, bindings, outer)?;
            Ok(match (left, right) {
                (_, Some(false)) => Some(false),
                (Some(true), Some(true)) => Some(true),
                _ => None,
            })
        }
        Expr::Binary(left, BinOp::Or, right) => {
            let left = eval_scan_predicate_3v(left, row, table, tables, bindings, outer)?;
            if left == Some(true) {
                return Ok(Some(true));
            }
            let right = eval_scan_predicate_3v(right, row, table, tables, bindings, outer)?;
            Ok(match (left, right) {
                (_, Some(true)) => Some(true),
                (Some(false), Some(false)) => Some(false),
                _ => None,
            })
        }
        Expr::Not(inner) => Ok(
            eval_scan_predicate_3v(inner, row, table, tables, bindings, outer)?.map(|flag| !flag),
        ),
        Expr::Binary(left, op, right) => {
            // LIKE/GLOB column-vs-literal: reject on the literal prefix
            // (the bytes before the first wildcard) without invoking the
            // general matcher per row; a prefix match still falls through
            // to full evaluation below.
            if matches!(op, BinOp::Like | BinOp::Glob) {
                if let (Expr::Column(idx), Expr::Literal(Value::Text(pattern))) =
                    (left.as_ref(), right.as_ref())
                {
                    let actual = row.get(*idx).ok_or(ExecError::ColumnOutOfRange(*idx))?;
                    if let Value::Text(text) = actual {
                        let prefix: Vec<u8> = pattern
                            .bytes()
                            .take_while(|b| !matches!(b, b'%' | b'_' | b'*' | b'?' | b'['))
                            .collect();
                        if !prefix.is_empty()
                            && !like_prefix_matches(text, &prefix, *op == BinOp::Like)
                        {
                            return Ok(Some(false));
                        }
                    }
                }
            }
            let affinity_at = |idx: usize| -> Option<Affinity> {
                // The predicate row is this scanned table's own base layout, so
                // its declared column affinity applies even when the executor
                // was handed more loaded tables than the row spans (the bench
                // passes every loaded table; a TEXT-affinity comparison like
                // `timestamp <= 0` must still coerce the literal like SQLite).
                if table.column_affinities.is_empty() || idx >= table.columns.len() {
                    return None;
                }
                Some(table.column_affinity(idx))
            };
            // lower(col)/upper(col) against a literal: ASCII-folded byte
            // compare with no per-row String allocation (job 00001278).
            if let Some(result) = case_folded_compare(left, op, right, row)? {
                return Ok(Some(result));
            }
            // CAST(col AS type) against a literal: cast the borrowed cell and
            // compare directly instead of walking the general evaluator
            // (job 00001278).
            if let Some(result) = cast_column_compare(left, op, right, row)? {
                return Ok(Some(result));
            }
            // length(col) against a literal: SQLite's length of the borrowed
            // cell, without cloning the value text (job 00001281).
            if let Some(result) = length_column_compare(left, op, right, row)? {
                return Ok(result);
            }
            let resolved = match (left.as_ref(), right.as_ref()) {
                (Expr::Column(idx), Expr::Literal(value)) => row
                    .get(*idx)
                    .map(|actual| (actual, *op, value, affinity_at(*idx)))
                    .ok_or(ExecError::ColumnOutOfRange(*idx))?,
                (Expr::Literal(value), Expr::Column(idx)) => {
                    let actual = row.get(*idx).ok_or(ExecError::ColumnOutOfRange(*idx))?;
                    let reversed = match op {
                        BinOp::Lt => BinOp::Gt,
                        BinOp::Le => BinOp::Ge,
                        BinOp::Gt => BinOp::Lt,
                        BinOp::Ge => BinOp::Le,
                        other => *other,
                    };
                    (actual, reversed, value, affinity_at(*idx))
                }
                _ => {
                    return Ok(eval_expr_scan(predicate, row, table, tables, bindings, outer)?
                        .truthy());
                }
            };
            let (actual, op, value, affinity) = resolved;
            if matches!(
                op,
                BinOp::Eq | BinOp::Ne | BinOp::Lt | BinOp::Le | BinOp::Gt | BinOp::Ge
            ) && (actual.is_null() || value.is_null())
            {
                // A comparison with NULL is SQL NULL, not FALSE: a NOT above
                // it must stay NULL.
                return Ok(None);
            }
            match fast_compare(actual, op, value, affinity, None) {
                Some(result) => Ok(Some(result)),
                None => Ok(eval_expr_scan(predicate, row, table, tables, bindings, outer)?
                    .truthy()),
            }
        }
        _ => Ok(eval_expr_scan(predicate, row, table, tables, bindings, outer)?.truthy()),
    }
}

/// SQLite's `length(value)` for a borrowed cell (characters for TEXT, bytes
/// for BLOB, the text length for numbers, NULL for NULL).
fn sqlite_length(value: &Value) -> Option<i64> {
    match value {
        Value::Null => None,
        Value::Blob(bytes) => Some(bytes.len() as i64),
        Value::Text(text) => Some(text.chars().count() as i64),
        Value::RawText(bytes) => {
            Some(bytes.iter().filter(|b| (**b & 0xC0) != 0x80).count() as i64)
        }
        other => Some(other.to_text().chars().count() as i64),
    }
}

/// `length(column) <op> literal`: compare SQLite's length of the borrowed cell
/// against the literal without cloning the value text (job 00001281). The
/// outer `None` means another expression shape (fall back); `Some(None)` is a
/// SQL NULL comparison and `Some(Some(flag))` the boolean result.
fn length_column_compare(
    left: &Expr,
    op: &BinOp,
    right: &Expr,
    row: &[Value],
) -> Result<Option<Option<bool>>, ExecError> {
    let op = *op;
    let flipped = match op {
        BinOp::Lt => BinOp::Gt,
        BinOp::Le => BinOp::Ge,
        BinOp::Gt => BinOp::Lt,
        BinOp::Ge => BinOp::Le,
        other => other,
    };
    let (func, literal, op) = match (left, right) {
        (func @ Expr::Func(_, _), Expr::Literal(value)) => (func, value, op),
        (Expr::Literal(value), func @ Expr::Func(_, _)) => (func, value, flipped),
        _ => return Ok(None),
    };
    if !matches!(
        op,
        BinOp::Eq | BinOp::Ne | BinOp::Lt | BinOp::Le | BinOp::Gt | BinOp::Ge
    ) {
        return Ok(None);
    }
    let Expr::Func(name, args) = func else {
        return Ok(None);
    };
    if args.len() != 1 || !name.eq_ignore_ascii_case("length") {
        return Ok(None);
    }
    let Expr::Column(idx) = &args[0] else {
        return Ok(None);
    };
    if matches!(literal, Value::Null) {
        return Ok(Some(None));
    }
    let actual = row.get(*idx).ok_or(ExecError::ColumnOutOfRange(*idx))?;
    let Some(length) = sqlite_length(actual) else {
        return Ok(Some(None));
    };
    Ok(Some(fast_compare(&Value::Int(length), op, literal, None, None)))
}

/// Materialize a scan/filter/project chain while borrowing the table rows, so
/// rejected rows are never cloned.
fn materialize_borrowed(
    plan: &Plan,
    tables: &[Table],
    bindings: &Bindings,
    outer: Option<&[Value]>,
) -> Result<Option<(Vec<Vec<Value>>, usize)>, ExecError> {
    match plan {
        Plan::Scan(name) => {
            let table = find_table(tables, name)?;
            Ok(Some((table.rows.clone(), table.columns.len())))
        }
        Plan::Filter { input, predicate } => {
            let Plan::Scan(name) = input.as_ref() else {
                return Ok(None);
            };
            let table = find_table(tables, name)?;
            let candidates = seek_subset(table, Some(predicate), true, outer, tables, bindings)?;
            let mut out = Vec::new();
            match candidates {
                Some(idxs) => {
                    for idx in idxs {
                        let row = &table.rows[idx];
                        if eval_scan_predicate(predicate, row, table, tables, bindings, outer)? {
                            out.push(row.clone());
                        }
                    }
                }
                None => {
                    for row in &table.rows {
                        if eval_scan_predicate(predicate, row, table, tables, bindings, outer)? {
                            out.push(row.clone());
                        }
                    }
                }
            }
            Ok(Some((out, table.columns.len())))
        }
        Plan::Project { input, exprs } => {
            let Some((name, predicate)) = scan_filter(input) else {
                return Ok(None);
            };
            let table = find_table(tables, name)?;
            let candidates = seek_subset(table, predicate, true, outer, tables, bindings)?;
            let mut out = Vec::new();
            match candidates {
                Some(idxs) => {
                    for idx in idxs {
                        let row = &table.rows[idx];
                        if let Some(predicate) = predicate {
                            if !eval_scan_predicate(predicate, row, table, tables, bindings, outer)? {
                                continue;
                            }
                        }
                        let mut projected = Vec::with_capacity(exprs.len());
                        for expr in exprs {
                            projected.push(eval_expr_scan(expr, row, table, tables, bindings, outer)?);
                        }
                        out.push(projected);
                    }
                }
                None => {
                    for row in &table.rows {
                        if let Some(predicate) = predicate {
                            if !eval_scan_predicate(predicate, row, table, tables, bindings, outer)? {
                                continue;
                            }
                        }
                        let mut projected = Vec::with_capacity(exprs.len());
                        for expr in exprs {
                            projected.push(eval_expr_scan(expr, row, table, tables, bindings, outer)?);
                        }
                        out.push(projected);
                    }
                }
            }
            Ok(Some((out, exprs.len())))
        }
        _ => Ok(None),
    }
}

/// Compare two candidate key rows under sort keys (column, descending).
fn sort_key_cmp(keys: &[(usize, bool)], a: &[Value], b: &[Value]) -> Ordering {
    for (pos, (_, descending)) in keys.iter().enumerate() {
        let ordering = cmp_values(&a[pos], &b[pos]);
        let ordering = if *descending { ordering.reverse() } else { ordering };
        if ordering != Ordering::Equal {
            return ordering;
        }
    }
    Ordering::Equal
}

/// One retained top-N candidate. The heap orders by the desired sort
/// order (then scan sequence), so the heap top is the worst retained
/// row: the first candidate a better row evicts.
struct TopCand<'a> {
    key_spec: &'a [(usize, bool)],
    values: Vec<Value>,
    seq: usize,
}

impl PartialEq for TopCand<'_> {
    fn eq(&self, other: &Self) -> bool {
        self.cmp(other) == Ordering::Equal
    }
}
impl Eq for TopCand<'_> {}
impl PartialOrd for TopCand<'_> {
    fn partial_cmp(&self, other: &Self) -> Option<Ordering> {
        Some(self.cmp(other))
    }
}
impl Ord for TopCand<'_> {
    fn cmp(&self, other: &Self) -> Ordering {
        sort_key_cmp(self.key_spec, &self.values, &other.values)
            .then_with(|| self.seq.cmp(&other.seq))
    }
}

/// Streaming top-N row indexes for a sort over a scan/filter: evaluates
/// the predicate over borrowed rows, compares borrowed sort keys against
/// the worst retained candidate, and clones keys only for rows that
/// enter the retained set. Row order breaks ties, matching the stable
/// sort. `sort_exprs` is the projection the planner inserts for an
/// expression sort key (base columns plus the computed key expressions), so
/// the heap evaluates the key expression per row instead of projecting and
/// sorting every row (job 00001254). `None` when the sorted input is not a
/// plain scan/filter chain (caller falls back to the generic path).
fn topn_row_indexes(
    sorted_input: &Plan,
    sort_exprs: Option<&Vec<Expr>>,
    keys: &[(usize, bool)],
    offset: usize,
    count: usize,
    tables: &[Table],
    bindings: &Bindings,
    outer: Option<&[Value]>,
) -> Result<Option<Vec<usize>>, ExecError> {
    let Some((name, predicate)) = scan_filter(sorted_input) else {
        return Ok(None);
    };
    let table = find_table(tables, name)?;
    let key_width = match sort_exprs {
        Some(exprs) => exprs.len(),
        None => table.columns.len(),
    };
    for (col, _) in keys {
        if key_width > 0 && *col >= key_width {
            return Err(ExecError::ColumnOutOfRange(*col));
        }
    }
    let need = offset.saturating_add(count);
    if need == 0 {
        return Ok(Some(Vec::new()));
    }
    use std::collections::BinaryHeap;
    let mut heap: BinaryHeap<TopCand<'_>> = BinaryHeap::with_capacity(need.min(1024));
    // Seek first when the predicate has a seekable comparison: the heap
    // only ever sees candidate rows, and its result order does not
    // depend on scan order (ties break on the row index itself).
    let candidates = seek_subset(table, predicate, false, outer, tables, bindings)?;
    let key_value = |row: &[Value], col: usize| -> Result<Value, ExecError> {
        match sort_exprs {
            Some(exprs) => {
                let expr = exprs.get(col).ok_or(ExecError::ColumnOutOfRange(col))?;
                eval_expr_scan(expr, row, table, tables, bindings, outer)
            }
            None => column(row, col),
        }
    };
    {
        let mut consider = |idx: usize, row: &[Value]| -> Result<(), ExecError> {
            if let Some(predicate) = predicate {
                if !eval_scan_predicate(predicate, row, table, tables, bindings, outer)? {
                    return Ok(());
                }
            }
            let enters = if heap.len() < need {
                true
            } else {
                let worst = heap.peek().expect("heap is at need");
                let mut ordering = Ordering::Equal;
                for (pos, (col, descending)) in keys.iter().enumerate() {
                    let actual = key_value(row, *col)?;
                    ordering = cmp_values(&actual, &worst.values[pos]);
                    if *descending {
                        ordering = ordering.reverse();
                    }
                    if ordering != Ordering::Equal {
                        break;
                    }
                }
                if ordering == Ordering::Equal {
                    ordering = idx.cmp(&worst.seq);
                }
                ordering == Ordering::Less
            };
            if enters {
                let mut key_values = Vec::with_capacity(keys.len());
                for (col, _) in keys {
                    key_values.push(key_value(row, *col)?);
                }
                heap.push(TopCand {
                    key_spec: keys,
                    values: key_values,
                    seq: idx,
                });
                if heap.len() > need {
                    heap.pop();
                }
            }
            Ok(())
        };
        match candidates {
            Some(idxs) => {
                for idx in idxs {
                    consider(idx, &table.rows[idx])?;
                }
            }
            None => {
                for (idx, row) in table.rows.iter().enumerate() {
                    consider(idx, row)?;
                }
            }
        }
    }
    let mut winners: Vec<TopCand<'_>> = heap.into_iter().collect();
    winners.sort_unstable_by(|a, b| {
        sort_key_cmp(keys, &a.values, &b.values).then_with(|| a.seq.cmp(&b.seq))
    });
    Ok(Some(
        winners
            .into_iter()
            .skip(offset)
            .take(count)
            .map(|cand| cand.seq)
            .collect(),
    ))
}

/// Count the rows a whole-table COUNT(*) aggregate sees: without a
/// predicate the scan's row count is returned directly (no per-row visit),
/// and with a predicate the seekable candidates are checked row by row.
fn whole_scan_count(
    table: &Table,
    predicate: Option<&Expr>,
    candidates: Option<&[usize]>,
    tables: &[Table],
    bindings: &Bindings,
    outer: Option<&[Value]>,
) -> Result<i64, ExecError> {
    let Some(predicate) = predicate else {
        return Ok(table.rows.len() as i64);
    };
    let mut count = 0i64;
    match candidates {
        Some(idxs) => {
            // A pure IN-list predicate: the equality seek subset is exact, so
            // counting its candidates skips re-walking the OR tree of
            // equalities for every row (job 00001279).
            if is_pure_in_list(predicate) {
                return Ok(idxs.len() as i64);
            }
            for idx in idxs {
                if eval_scan_predicate(predicate, &table.rows[*idx], table, tables, bindings, outer)? {
                    count += 1;
                }
            }
        }
        None => {
            for row in &table.rows {
                if eval_scan_predicate(predicate, row, table, tables, bindings, outer)? {
                    count += 1;
                }
            }
        }
    }
    Ok(count)
}

/// Compare two GROUP BY key vectors with SQLite's value ordering
/// (`cmp_values`, NULL first); GROUP BY output is sorted by this key to
/// match SQLite's grouping b-tree order when no ORDER BY is present.
pub(crate) fn cmp_key_slices(a: &[Value], b: &[Value]) -> Ordering {
    for (left, right) in a.iter().zip(b.iter()) {
        let ordering = cmp_values(left, right);
        if ordering != Ordering::Equal {
            return ordering;
        }
    }
    a.len().cmp(&b.len())
}

/// Streaming aggregate over a borrowed scan/filter source: group keys and
/// aggregate argument values are evaluated per borrowed row and only those
/// values are kept per group, instead of materializing and cloning every
/// input row. Grouping (numeric-unifying keys, NULLs together, key-sorted
/// output order to match SQLite, one empty group for a whole-table aggregate
/// over no rows) and the final `eval_aggregate` calls match
/// `aggregate_rows_ctx`.
fn streaming_aggregate<F, G>(
    table: &Table,
    predicate: Option<&Expr>,
    candidates: Option<&[usize]>,
    tables: &[Table],
    bindings: &Bindings,
    outer: Option<&[Value]>,
    group_by_empty: bool,
    funcs: &[String],
    is_count_star: &[bool],
    mut key_of: F,
    mut arg_of: G,
) -> Result<Vec<Vec<Value>>, ExecError>
where
    F: FnMut(&[Value], &mut Vec<Value>) -> Result<(), ExecError>,
    G: FnMut(&[Value], usize) -> Result<Value, ExecError>,
{
    struct Group {
        key: Vec<Value>,
        counts: Vec<i64>,
        values: Vec<Vec<Value>>,
        // count(distinct expr) accumulators: one canonical hash set per
        // group instead of buffering every input value (job 00001249).
        distincts: Vec<Option<DistinctCounter>>,
        // first(expr): the SQLite bare-column rule keeps the first row's
        // value per group (job 00001255); None until a row is seen.
        firsts: Vec<Option<Value>>,
    }
    let new_distincts = || -> Vec<Option<DistinctCounter>> {
        funcs
            .iter()
            .map(|func| {
                if func.eq_ignore_ascii_case("count_distinct") {
                    Some(DistinctCounter::new())
                } else {
                    None
                }
            })
            .collect()
    };
    let mut groups: Vec<Group> = Vec::new();
    // Group index bucketed by the canonical key hash: no per-row join_key
    // String encoding (job 00001271), one bucket per hash with exact key
    // comparison on collision, and a reusable key buffer so a per-row key
    // does not allocate its Vec either.
    let mut group_buckets: std::collections::HashMap<u64, Vec<usize>> =
        std::collections::HashMap::new();
    let mut key_buf: Vec<Value> = Vec::with_capacity(2);
    {
        let mut visit = |row: &[Value]| -> Result<(), ExecError> {
            if let Some(predicate) = predicate {
                if !eval_scan_predicate(predicate, row, table, tables, bindings, outer)? {
                    return Ok(());
                }
            }
            key_buf.clear();
            key_of(row, &mut key_buf)?;
            let mut hash: u64 = 0xcbf29ce484222325;
            for value in &key_buf {
                group_key_value_hash(value, &mut hash);
            }
            let found = group_buckets.get(&hash).and_then(|bucket| {
                bucket.iter().copied().find(|&idx| {
                    let existing = &groups[idx].key;
                    existing.len() == key_buf.len()
                        && existing
                            .iter()
                            .zip(key_buf.iter())
                            .all(|(a, b)| group_key_value_eq(a, b))
                })
            });
            let pos = match found {
                Some(pos) => pos,
                None => {
                    let pos = groups.len();
                    groups.push(Group {
                        key: key_buf.clone(),
                        counts: vec![0; funcs.len()],
                        values: vec![Vec::new(); funcs.len()],
                        distincts: new_distincts(),
                        firsts: vec![None; funcs.len()],
                    });
                    group_buckets.entry(hash).or_default().push(pos);
                    pos
                }
            };
            for (i, is_star) in is_count_star.iter().enumerate() {
                if *is_star {
                    groups[pos].counts[i] += 1;
                } else if let Some(counter) = groups[pos].distincts[i].as_mut() {
                    let value = arg_of(row, i)?;
                    counter.insert(&value);
                } else if funcs[i].eq_ignore_ascii_case("first") {
                    if groups[pos].firsts[i].is_none() {
                        let value = arg_of(row, i)?;
                        groups[pos].firsts[i] = Some(value);
                    }
                } else {
                    let value = arg_of(row, i)?;
                    groups[pos].values[i].push(value);
                }
            }
            Ok(())
        };
        match candidates {
            Some(idxs) => {
                for idx in idxs {
                    visit(&table.rows[*idx])?;
                }
            }
            None => {
                for row in &table.rows {
                    visit(row)?;
                }
            }
        }
    }
    if group_by_empty && groups.is_empty() {
        groups.push(Group {
            key: Vec::new(),
            counts: vec![0; funcs.len()],
            values: vec![Vec::new(); funcs.len()],
            distincts: new_distincts(),
            firsts: vec![None; funcs.len()],
        });
    }
    // SQLite returns GROUP BY groups sorted by the group key (its grouping
    // b-tree), even with no ORDER BY; match that so LIMIT subsets and the
    // scorecard's canonical hash agree.
    groups.sort_by(|a, b| cmp_key_slices(&a.key, &b.key));
    let mut out = Vec::with_capacity(groups.len());
    for group in groups {
        let mut row = group.key;
        for (i, func) in funcs.iter().enumerate() {
            row.push(if is_count_star[i] {
                Value::Int(group.counts[i])
            } else if let Some(counter) = group.distincts[i].as_ref() {
                Value::Int(counter.len() as i64)
            } else if func.eq_ignore_ascii_case("first") {
                group.firsts[i].clone().unwrap_or(Value::Null)
            } else {
                eval_aggregate(func, &group.values[i]).map_err(ExecError::Function)?
            });
        }
        out.push(row);
    }
    Ok(out)
}

/// Borrowed join key with the same equality classes as
/// [`join_key`] (numeric unification: an integral REAL equals the same
/// INTEGER) without allocating a String per row.
#[derive(Debug, Hash, PartialEq, Eq)]
enum JoinKeyRef<'a> {
    Int(i64),
    Real(u64),
    Text(&'a str),
    RawText(&'a [u8]),
    Blob(&'a [u8]),
}

impl<'a> JoinKeyRef<'a> {
    /// NULL keys never match in a join, so they yield `None`.
    fn of(value: &'a Value) -> Option<JoinKeyRef<'a>> {
        match value {
            Value::Null => None,
            Value::Int(number) => Some(JoinKeyRef::Int(*number)),
            Value::Real(number) => {
                if number.fract() == 0.0
                    && *number >= i64::MIN as f64
                    && *number <= i64::MAX as f64
                {
                    Some(JoinKeyRef::Int(*number as i64))
                } else {
                    Some(JoinKeyRef::Real(number.to_bits()))
                }
            }
            Value::Text(text) => Some(JoinKeyRef::Text(text.as_str())),
            Value::RawText(bytes) => Some(JoinKeyRef::RawText(bytes.as_slice())),
            Value::Blob(bytes) => Some(JoinKeyRef::Blob(bytes.as_slice())),
        }
    }
}

/// One input side of a hash join, read without materializing projected rows
/// when the side is a plain table scan or a fixed column projection of a scan.
enum JoinSide<'a> {
    /// Rows borrowed from a loaded table, all columns.
    Scan {
        rows: &'a [Vec<Value>],
        width: usize,
    },
    /// Rows borrowed from a loaded table with a fixed column projection
    /// (projected column index into the source row for each output column).
    Projected {
        rows: &'a [Vec<Value>],
        picks: Vec<usize>,
    },
    /// Rows borrowed from a loaded table with its implicit rowid column
    /// appended (`Plan::Rowid { input: Plan::Scan }`).
    Rowid {
        rows: &'a [Vec<Value>],
        width: usize,
        rowids: &'a Option<Vec<i64>>,
    },
    /// Materialized rows (any other subplan).
    Owned {
        rows: Vec<Vec<Value>>,
        width: usize,
    },
}

impl<'a> JoinSide<'a> {
    fn len(&self) -> usize {
        match self {
            JoinSide::Scan { rows, .. }
            | JoinSide::Projected { rows, .. }
            | JoinSide::Rowid { rows, .. } => rows.len(),
            JoinSide::Owned { rows, .. } => rows.len(),
        }
    }

    fn width(&self) -> usize {
        match self {
            JoinSide::Scan { width, .. } => *width,
            JoinSide::Projected { picks, .. } => picks.len(),
            JoinSide::Rowid { width, .. } => width + 1,
            JoinSide::Owned { width, .. } => *width,
        }
    }

    fn rowid_at(&self, idx: usize) -> i64 {
        match self {
            JoinSide::Rowid { rowids, .. } => rowids
                .as_ref()
                .and_then(|ids| ids.get(idx).copied())
                .unwrap_or(idx as i64 + 1),
            _ => idx as i64 + 1,
        }
    }

    fn is_borrowed(&self) -> bool {
        !matches!(self, JoinSide::Owned { .. })
    }

    /// The join key of one cell, borrowed from the table row without
    /// allocation. `None` means the cell is SQL NULL (a join key that never
    /// matches) or the side is owned (not tied to the table lifetime).
    fn key_ref(&self, idx: usize, col: usize) -> Result<Option<JoinKeyRef<'a>>, ExecError> {
        match self {
            JoinSide::Scan { rows, .. } => {
                let row = rows.get(idx).ok_or(ExecError::ColumnOutOfRange(col))?;
                let cell = row.get(col).ok_or(ExecError::ColumnOutOfRange(col))?;
                Ok(JoinKeyRef::of(cell))
            }
            JoinSide::Projected { rows, picks } => {
                let source = *picks.get(col).ok_or(ExecError::ColumnOutOfRange(col))?;
                let row = rows.get(idx).ok_or(ExecError::ColumnOutOfRange(source))?;
                let cell = row.get(source).ok_or(ExecError::ColumnOutOfRange(source))?;
                Ok(JoinKeyRef::of(cell))
            }
            JoinSide::Rowid {
                rows,
                width,
                rowids,
            } => {
                if col == *width {
                    let rowid = rowids
                        .as_ref()
                        .and_then(|ids| ids.get(idx).copied())
                        .unwrap_or(idx as i64 + 1);
                    Ok(Some(JoinKeyRef::Int(rowid)))
                } else {
                    let row = rows.get(idx).ok_or(ExecError::ColumnOutOfRange(col))?;
                    let cell = row.get(col).ok_or(ExecError::ColumnOutOfRange(col))?;
                    Ok(JoinKeyRef::of(cell))
                }
            }
            JoinSide::Owned { .. } => Ok(None),
        }
    }

    /// All rows as owned vectors (the fallback when a side is not borrowed).
    fn all_rows(&self) -> Vec<Vec<Value>> {
        match self {
            JoinSide::Scan { rows, .. } => rows.to_vec(),
            JoinSide::Owned { rows, .. } => rows.clone(),
            JoinSide::Projected { rows, picks } => rows
                .iter()
                .map(|row| picks.iter().map(|&source| row[source].clone()).collect())
                .collect(),
            JoinSide::Rowid { rows, .. } => rows
                .iter()
                .enumerate()
                .map(|(idx, row)| {
                    let mut out = row.clone();
                    out.push(Value::Int(self.rowid_at(idx)));
                    out
                })
                .collect(),
        }
    }

    fn materialize(&self, idx: usize, out: &mut Vec<Value>) {
        match self {
            JoinSide::Scan { rows, .. } => out.extend(rows[idx].iter().cloned()),
            JoinSide::Projected { rows, picks } => {
                let row = &rows[idx];
                for source in picks {
                    out.push(row[*source].clone());
                }
            }
            JoinSide::Rowid { rows, .. } => {
                out.extend(rows[idx].iter().cloned());
                out.push(Value::Int(self.rowid_at(idx)));
            }
            JoinSide::Owned { rows, .. } => out.extend(rows[idx].iter().cloned()),
        }
    }
}

fn join_side<'a>(
    plan: &'a Plan,
    tables: &'a [Table],
    bindings: &Bindings,
    outer: Option<&[Value]>,
) -> Result<JoinSide<'a>, ExecError> {
    match plan {
        Plan::Scan(name) => {
            let table = find_table(tables, name)?;
            Ok(JoinSide::Scan {
                rows: &table.rows,
                width: table.columns.len(),
            })
        }
        Plan::Rowid { input } => {
            if let Plan::Scan(name) = input.as_ref() {
                let table = find_table(tables, name)?;
                return Ok(JoinSide::Rowid {
                    rows: &table.rows,
                    width: table.columns.len(),
                    rowids: &table.rowids,
                });
            }
            let (rows, width) = execute_inner(plan, tables, bindings, outer)?;
            Ok(JoinSide::Owned { rows, width })
        }
        Plan::Project { input, exprs } => {
            if let Plan::Scan(name) = input.as_ref() {
                let mut picks = Vec::with_capacity(exprs.len());
                let mut pure = true;
                for expr in exprs {
                    match expr {
                        Expr::Column(idx) => picks.push(*idx),
                        _ => {
                            pure = false;
                            break;
                        }
                    }
                }
                if pure {
                    let table = find_table(tables, name)?;
                    let in_range = picks.iter().all(|idx| *idx < table.columns.len());
                    if in_range {
                        return Ok(JoinSide::Projected {
                            rows: &table.rows,
                            picks,
                        });
                    }
                }
            }
            let (rows, width) = execute_inner(plan, tables, bindings, outer)?;
            Ok(JoinSide::Owned { rows, width })
        }
        other => {
            let (rows, width) = execute_inner(other, tables, bindings, outer)?;
            Ok(JoinSide::Owned { rows, width })
        }
    }
}

fn execute_inner(
    plan: &Plan,
    tables: &[Table],
    bindings: &Bindings,
    outer: Option<&[Value]>,
) -> Result<(Vec<Vec<Value>>, usize), ExecError> {
    match plan {
        Plan::Scan(name) => {
            let table = find_table(tables, name)?;
            Ok((table.rows.clone(), table.columns.len()))
        }
        Plan::Compound { op, left, right } => {
            let (left_rows, left_width) = execute_inner(left, tables, bindings, outer)?;
            let (right_rows, right_width) = execute_inner(right, tables, bindings, outer)?;
            if left_width != right_width {
                return Err(ExecError::UnsupportedPlan(format!(
                    "compound SELECT column count mismatch: {left_width} vs {right_width}"
                )));
            }
            let row_key = |row: &Vec<Value>| -> String {
                row.iter().map(join_key).collect::<Vec<_>>().join("\x1f")
            };
            let out = match op {
                CompoundOp::UnionAll => {
                    let mut rows = left_rows;
                    rows.extend(right_rows);
                    rows
                }
                CompoundOp::Union => {
                    let mut seen = std::collections::BTreeSet::new();
                    let mut rows = Vec::new();
                    for row in left_rows.into_iter().chain(right_rows.into_iter()) {
                        if seen.insert(row_key(&row)) {
                            rows.push(row);
                        }
                    }
                    rows
                }
                CompoundOp::Intersect => {
                    let right_keys: std::collections::BTreeSet<String> =
                        right_rows.iter().map(row_key).collect();
                    let mut seen = std::collections::BTreeSet::new();
                    left_rows
                        .into_iter()
                        .filter(|row| right_keys.contains(&row_key(row)) && seen.insert(row_key(row)))
                        .collect()
                }
                CompoundOp::Except => {
                    let right_keys: std::collections::BTreeSet<String> =
                        right_rows.iter().map(row_key).collect();
                    let mut seen = std::collections::BTreeSet::new();
                    left_rows
                        .into_iter()
                        .filter(|row| !right_keys.contains(&row_key(row)) && seen.insert(row_key(row)))
                        .collect()
                }
            };
            Ok((out, left_width))
        }
        Plan::Filter { input, predicate } => {
            if let Plan::Scan(name) = input.as_ref() {
                let table = find_table(tables, name)?;
                let candidates = seek_subset(table, Some(predicate), true, outer, tables, bindings)?;
                let mut out = Vec::new();
                match candidates {
                    Some(idxs) => {
                        for idx in idxs {
                            let row = &table.rows[idx];
                            if eval_scan_predicate(predicate, row, table, tables, bindings, outer)? {
                                out.push(row.clone());
                            }
                        }
                    }
                    None => {
                        for row in &table.rows {
                            if eval_scan_predicate(predicate, row, table, tables, bindings, outer)? {
                                out.push(row.clone());
                            }
                        }
                    }
                }
                return Ok((out, table.columns.len()));
            }
            let (rows, width) = execute_inner(input, tables, bindings, outer)?;
            // HAVING filters over an aggregate output layout: its columns are
            // computed values, not base-table columns, so base column affinity
            // must not be applied by position.
            let eval_tables: &[Table] = match input.as_ref() {
                Plan::AggregateRows { .. } => &[],
                _ => tables,
            };
            let mut out = Vec::new();
            for row in rows {
                if eval_expr_ctx(predicate, &row, eval_tables, bindings, outer)?.truthy() == Some(true) {
                    out.push(row);
                }
            }
            Ok((out, width))
        }
        Plan::Project { input, exprs } => {
            if let Some((name, predicate)) = scan_filter(input) {
                let table = find_table(tables, name)?;
                let candidates = seek_subset(table, predicate, true, outer, tables, bindings)?;
                let mut out = Vec::new();
                let mut visit = |row: &[Value], out: &mut Vec<Vec<Value>>| -> Result<(), ExecError> {
                    if let Some(predicate) = predicate {
                        if !eval_scan_predicate(predicate, row, table, tables, bindings, outer)? {
                            return Ok(());
                        }
                    }
                    let mut projected = Vec::with_capacity(exprs.len());
                    for expr in exprs {
                        projected.push(eval_expr_scan(expr, row, table, tables, bindings, outer)?);
                    }
                    out.push(projected);
                    Ok(())
                };
                match candidates {
                    Some(idxs) => {
                        for idx in idxs {
                            visit(&table.rows[idx], &mut out)?;
                        }
                    }
                    None => {
                        for row in &table.rows {
                            visit(row, &mut out)?;
                        }
                    }
                }
                return Ok((out, exprs.len()));
            }
            let (rows, _) = execute_inner(input, tables, bindings, outer)?;
            let mut out = Vec::with_capacity(rows.len());
            for row in &rows {
                let mut projected = Vec::with_capacity(exprs.len());
                for expr in exprs {
                    projected.push(eval_expr_ctx(expr, row, tables, bindings, outer)?);
                }
                out.push(projected);
            }
            Ok((out, exprs.len()))
        }
        Plan::Join {
            left,
            right,
            left_key,
            right_key,
            join_type,
        } => {
            // Read both sides without materializing them when they are a plain
            // scan or a fixed column projection of a scan (the bench/projected
            // scan shape): only matched pairs build joined rows, and a borrowed
            // join key avoids a String allocation per row (job 00001280).
            let left_side = join_side(left, tables, bindings, outer)?;
            let right_side = join_side(right, tables, bindings, outer)?;
            let left_width = left_side.width();
            let right_width = right_side.width();
            let mut out = Vec::new();
            if left_side.is_borrowed() && right_side.is_borrowed() {
                let mut index: HashMap<JoinKeyRef<'_>, Vec<usize>> =
                    HashMap::with_capacity(right_side.len());
                for idx in 0..right_side.len() {
                    let Some(key) = right_side.key_ref(idx, *right_key)? else {
                        continue;
                    };
                    match index.entry(key) {
                        std::collections::hash_map::Entry::Vacant(slot) => {
                            slot.insert(vec![idx]);
                        }
                        std::collections::hash_map::Entry::Occupied(mut slot) => {
                            slot.get_mut().push(idx);
                        }
                    }
                }
                for idx in 0..left_side.len() {
                    let matches = match left_side.key_ref(idx, *left_key)? {
                        Some(key) => index.get(&key),
                        None => None,
                    };
                    match matches {
                        Some(matches) => {
                            for match_idx in matches {
                                let mut joined = Vec::with_capacity(left_width + right_width);
                                left_side.materialize(idx, &mut joined);
                                right_side.materialize(*match_idx, &mut joined);
                                out.push(joined);
                            }
                        }
                        None => {
                            if *join_type == JoinType::Left {
                                let mut joined = Vec::with_capacity(left_width + right_width);
                                left_side.materialize(idx, &mut joined);
                                joined.extend(std::iter::repeat(Value::Null).take(right_width));
                                out.push(joined);
                            }
                        }
                    }
                }
                return Ok((out, left_width + right_width));
            }
            // One side is an arbitrary subplan: materialize both and use the
            // String-keyed index.
            let left_rows = left_side.all_rows();
            let right_rows = right_side.all_rows();
            let mut index: HashMap<String, Vec<usize>> =
                HashMap::with_capacity(right_rows.len());
            for (idx, row) in right_rows.iter().enumerate() {
                let key_value = column(row, *right_key)?;
                if key_value.is_null() {
                    continue;
                }
                index.entry(join_key(&key_value)).or_default().push(idx);
            }
            for left_row in &left_rows {
                let key_value = column(left_row, *left_key)?;
                let matches = if key_value.is_null() {
                    None
                } else {
                    index.get(&join_key(&key_value))
                };
                match matches {
                    Some(matches) => {
                        for match_idx in matches {
                            let mut joined = Vec::with_capacity(left_width + right_width);
                            joined.extend(left_row.iter().cloned());
                            joined.extend(right_rows[*match_idx].iter().cloned());
                            out.push(joined);
                        }
                    }
                    None => {
                        if *join_type == JoinType::Left {
                            let mut joined = Vec::with_capacity(left_width + right_width);
                            joined.extend(left_row.iter().cloned());
                            joined.extend(std::iter::repeat(Value::Null).take(right_width));
                            out.push(joined);
                        }
                    }
                }
            }
            Ok((out, left_width + right_width))
        }
        Plan::JsonEach {
            input,
            value,
            path,
        } => {
            let (rows, width) = execute_inner(input, tables, bindings, outer)?;
            let mut out = Vec::new();
            for row in &rows {
                let doc = eval_expr_ctx(value, row, tables, bindings, outer)?;
                if doc.is_null() {
                    continue;
                }
                let path_text = match path {
                    Some(expr) => match eval_expr_ctx(expr, row, tables, bindings, outer)? {
                        Value::Text(text) => text,
                        Value::Null => continue,
                        _ => {
                            return Err(ExecError::UnsupportedValue(
                                "json_each path must be text".to_string(),
                            ))
                        }
                    },
                    None => "$".to_string(),
                };
                let each = match jawnql_functions::json_doc::json_each_sql(&doc, &path_text) {
                    Ok(rows) => rows,
                    // A lateral json_each over a malformed JSON value contributes
                    // no rows (the house views guard with json_valid in WHERE,
                    // which sits above this node).
                    Err(jawnql_functions::FuncError::InvalidJson(_)) => continue,
                    Err(error) => return Err(ExecError::Function(error)),
                };
                for (index, entry) in each.into_iter().enumerate() {
                    let mut joined = row.clone();
                    joined.push(jawnql_functions::json_doc::doc_to_sql(&entry.key));
                    joined.push(jawnql_functions::json_doc::doc_to_sql(&entry.value));
                    joined.push(Value::Text(entry.type_name.to_string()));
                    joined.push(
                        entry
                            .atom
                            .as_ref()
                            .map(jawnql_functions::json_doc::doc_to_sql)
                            .unwrap_or(Value::Null),
                    );
                    joined.push(Value::Int(index as i64));
                    joined.push(Value::Null);
                    joined.push(Value::Text(entry.fullkey));
                    joined.push(Value::Text(entry.path));
                    out.push(joined);
                }
            }
            Ok((out, width + 8))
        }
        Plan::JoinLoop {
            left,
            right,
            join_type,
            predicate,
        } => {
            let (left_rows, left_width) = execute_inner(left, tables, bindings, outer)?;
            let (right_rows, right_width) = execute_inner(right, tables, bindings, outer)?;
            let rows = join::nested_loop_join_ctx(
                &left_rows,
                &right_rows,
                left_width,
                right_width,
                *join_type,
                predicate,
                tables,
                bindings,
                outer,
            )?;
            Ok((rows, left_width + right_width))
        }
        Plan::AggregateRows {
            input,
            group_by,
            aggregates,
        } => {
            if let Some((name, predicate)) = scan_filter(input) {
                let table = find_table(tables, name)?;
                let funcs: Vec<String> = aggregates.iter().map(|spec| spec.func.clone()).collect();
                let is_count_star: Vec<bool> = aggregates
                    .iter()
                    .map(|spec| {
                        // count(*) compiles to a non-null literal argument;
                        // counting it needs no per-row argument values.
                        spec.arg.is_none()
                            || (spec.func == "count"
                                && matches!(&spec.arg, Some(Expr::Literal(v)) if !v.is_null()))
                    })
                    .collect();
                let candidates = seek_subset(table, predicate, !group_by.is_empty(), outer, tables, bindings)?;
                // Single count(distinct column) over a plain scan: feed the
                // borrowed column value straight into the distinct counter,
                // with no per-row Value clone through the aggregate closures
                // (job 00001249).
                if group_by.is_empty()
                    && aggregates.len() == 1
                    && aggregates[0].func.eq_ignore_ascii_case("count_distinct")
                {
                    if let Some(Expr::Column(col)) = aggregates[0].arg.as_ref() {
                        let col = *col;
                        let mut counter = DistinctCounter::new();
                        let mut visit = |row: &[Value]| -> Result<(), ExecError> {
                            if let Some(predicate) = predicate {
                                if !eval_scan_predicate(predicate, row, table, tables, bindings, outer)? {
                                    return Ok(());
                                }
                            }
                            let value = row.get(col).ok_or(ExecError::ColumnOutOfRange(col))?;
                            counter.insert(value);
                            Ok(())
                        };
                        match candidates.as_deref() {
                            Some(idxs) => {
                                for idx in idxs {
                                    visit(&table.rows[*idx])?;
                                }
                            }
                            None => {
                                for row in &table.rows {
                                    visit(row)?;
                                }
                            }
                        }
                        return Ok((vec![vec![Value::Int(counter.len() as i64)]], 1));
                    }
                }
                if group_by.is_empty() && is_count_star.iter().all(|is_star| *is_star) {
                    let out = vec![vec![Value::Int(whole_scan_count(
                        table,
                        predicate,
                        candidates.as_deref(),
                        tables,
                        bindings,
                        outer,
                    )?); aggregates.len()]];
                    return Ok((out, aggregates.len()));
                }
                let out = streaming_aggregate(
                    table,
                    predicate,
                    candidates.as_deref(),
                    tables,
                    bindings,
                    outer,
                    group_by.is_empty(),
                    &funcs,
                    &is_count_star,
                    |row, key| {
                        for expr in group_by {
                            key.push(eval_expr_scan(expr, row, table, tables, bindings, outer)?);
                        }
                        Ok(())
                    },
                    |row, i| {
                        let arg = aggregates[i]
                            .arg
                            .as_ref()
                            .expect("count-star is handled by the caller");
                        eval_expr_scan(arg, row, table, tables, bindings, outer)
                    },
                )?;
                return Ok((out, group_by.len() + aggregates.len()));
            }
            // DISTINCT (an AggregateRows with no aggregate arguments) over a
            // projection of a scan/filter: stream the unique projected rows
            // straight from the borrowed rows instead of materialising every
            // projected input row first (job 00001281).
            if aggregates.is_empty() {
                if let Plan::Project { input: src, exprs } = input.as_ref() {
                    if let Some((name, predicate)) = scan_filter(src) {
                        let table = find_table(tables, name)?;
                        let candidates = seek_subset(
                            table,
                            predicate,
                            // The groups are key-sorted afterwards, so the
                            // candidate order does not matter: range bounds may
                            // drive the scan.
                            false,
                            outer,
                            tables,
                            bindings,
                        )?;
                        let out = streaming_aggregate(
                            table,
                            predicate,
                            candidates.as_deref(),
                            tables,
                            bindings,
                            outer,
                            false,
                            &[],
                            &[],
                            |row, key| {
                                for expr in exprs {
                                    key.push(eval_expr_scan(
                                        expr, row, table, tables, bindings, outer,
                                    )?);
                                }
                                Ok(())
                            },
                            |_row, _i| {
                                Err(ExecError::UnsupportedPlan(
                                    "DISTINCT has no aggregate arguments".to_string(),
                                ))
                            },
                        )?;
                        return Ok((out, exprs.len()));
                    }
                }
            }
            let (rows, _) = execute_inner(input, tables, bindings, outer)?;
            let out = aggregate::aggregate_rows_ctx(&rows, group_by, aggregates, tables, bindings, outer)?;
            Ok((out, group_by.len() + aggregates.len()))
        }
        Plan::Aggregate {
            input,
            group_by,
            aggregates,
        } => {
            if let Some((name, predicate)) = scan_filter(input) {
                let table = find_table(tables, name)?;
                let funcs: Vec<String> = aggregates.iter().map(|spec| spec.func.clone()).collect();
                let is_count_star: Vec<bool> =
                    aggregates.iter().map(|spec| spec.column.is_none()).collect();
                let candidates = seek_subset(table, predicate, !group_by.is_empty(), outer, tables, bindings)?;
                if group_by.is_empty() && is_count_star.iter().all(|is_star| *is_star) {
                    let out = vec![vec![Value::Int(whole_scan_count(
                        table,
                        predicate,
                        candidates.as_deref(),
                        tables,
                        bindings,
                        outer,
                    )?); aggregates.len()]];
                    return Ok((out, aggregates.len()));
                }
                let out = streaming_aggregate(
                    table,
                    predicate,
                    candidates.as_deref(),
                    tables,
                    bindings,
                    outer,
                    group_by.is_empty(),
                    &funcs,
                    &is_count_star,
                    |row, key| {
                        for col in group_by {
                            key.push(column(row, *col)?);
                        }
                        Ok(())
                    },
                    |row, i| {
                        let col = aggregates[i]
                            .column
                            .expect("count-star is handled by the caller");
                        column(row, col)
                    },
                )?;
                return Ok((out, group_by.len() + aggregates.len()));
            }
            let (rows, _) = execute_inner(input, tables, bindings, outer)?;
            // (group key values, member rows); sorted by group key below.
            let mut groups: Vec<(Vec<Value>, Vec<Vec<Value>>)> = Vec::new();
            // Encoded-key index: O(1) per row instead of re-encoding every group.
            let mut group_index: std::collections::HashMap<Vec<String>, usize> =
                std::collections::HashMap::new();
            for row in rows {
                let key: Vec<Value> = group_by
                    .iter()
                    .map(|col| column(&row, *col))
                    .collect::<Result<Vec<_>, _>>()?;
                let encoded: Vec<String> = key.iter().map(join_key).collect();
                if let Some(&pos) = group_index.get(&encoded) {
                    groups[pos].1.push(row);
                } else {
                    let pos = groups.len();
                    groups.push((key, vec![row]));
                    group_index.insert(encoded, pos);
                }
            }
            if group_by.is_empty() && groups.is_empty() {
                groups.push((Vec::new(), Vec::new()));
            }
            groups.sort_by(|a, b| cmp_key_slices(&a.0, &b.0));
            let mut out = Vec::with_capacity(groups.len());
            for (key, members) in groups {
                let mut row = key;
                for spec in aggregates {
                    let value = match spec.column {
                        None => Value::Int(members.len() as i64),
                        Some(col) => {
                            let values: Vec<Value> = members
                                .iter()
                                .map(|member| column(member, col))
                                .collect::<Result<Vec<_>, _>>()?;
                            eval_aggregate(&spec.func, &values).map_err(ExecError::Function)?
                        }
                    };
                    row.push(value);
                }
                out.push(row);
            }
            Ok((out, group_by.len() + aggregates.len()))
        }
        Plan::Window { input, windows } => {
            let (rows, width) = execute_inner(input, tables, bindings, outer)?;
            let mut columns: Vec<Vec<Value>> = Vec::with_capacity(windows.len());
            for spec in windows {
                let mut part_keys: Vec<Vec<Value>> = Vec::with_capacity(rows.len());
                let mut order_keys: Vec<Vec<Value>> = Vec::with_capacity(rows.len());
                for row in &rows {
                    let mut pk = Vec::with_capacity(spec.partition_by.len());
                    for expr in &spec.partition_by {
                        pk.push(eval_expr_ctx(expr, row, tables, bindings, outer)?);
                    }
                    let mut ok = Vec::with_capacity(spec.order_by.len());
                    for (expr, _) in &spec.order_by {
                        ok.push(eval_expr_ctx(expr, row, tables, bindings, outer)?);
                    }
                    part_keys.push(pk);
                    order_keys.push(ok);
                }
                // Group row indexes by partition key (SQLite grouping
                // equality: numeric-unifying keys, NULLs in one partition).
                let mut groups: Vec<Vec<usize>> = Vec::new();
                let mut index: std::collections::HashMap<Vec<String>, usize> =
                    std::collections::HashMap::new();
                for (idx, pk) in part_keys.iter().enumerate() {
                    let encoded: Vec<String> = pk.iter().map(join_key).collect();
                    if let Some(&pos) = index.get(&encoded) {
                        groups[pos].push(idx);
                    } else {
                        index.insert(encoded, groups.len());
                        groups.push(vec![idx]);
                    }
                }
                let mut values = vec![Value::Null; rows.len()];
                for mut members in groups {
                    // Order the partition by its ORDER BY keys (stable: input
                    // order breaks ties), like SQLite's window ordering.
                    members.sort_by(|&a, &b| {
                        for (ki, (_, desc)) in spec.order_by.iter().enumerate() {
                            let ordering = cmp_values(&order_keys[a][ki], &order_keys[b][ki]);
                            let ordering = if *desc { ordering.reverse() } else { ordering };
                            if ordering != Ordering::Equal {
                                return ordering;
                            }
                        }
                        Ordering::Equal
                    });
                    match spec.kind {
                        WindowKind::RowNumber => {
                            for (pos, &idx) in members.iter().enumerate() {
                                values[idx] = Value::Int(pos as i64 + 1);
                            }
                        }
                        WindowKind::CountStar => {
                            if spec.order_by.is_empty() {
                                let count = Value::Int(members.len() as i64);
                                for &idx in &members {
                                    values[idx] = count.clone();
                                }
                            } else {
                                // Default SQLite frame RANGE UNBOUNDED PRECEDING
                                // TO CURRENT ROW: peers share the running count.
                                let mut start = 0usize;
                                while start < members.len() {
                                    let mut end = start + 1;
                                    while end < members.len()
                                        && spec.order_by.iter().enumerate().all(|(ki, _)| {
                                            cmp_values(
                                                &order_keys[members[start]][ki],
                                                &order_keys[members[end]][ki],
                                            ) == Ordering::Equal
                                        })
                                    {
                                        end += 1;
                                    }
                                    let count = Value::Int(end as i64);
                                    for &idx in &members[start..end] {
                                        values[idx] = count.clone();
                                    }
                                    start = end;
                                }
                            }
                        }
                    }
                }
                columns.push(values);
            }
            let mut out = rows;
            for col in columns {
                for (row, value) in out.iter_mut().zip(col) {
                    row.push(value);
                }
            }
            Ok((out, width + windows.len()))
        }
        Plan::Sort { input, keys } => {
            let (mut rows, width) = match materialize_borrowed(input, tables, bindings, outer)? {
                Some(materialized) => materialized,
                None => execute_inner(input, tables, bindings, outer)?,
            };
            for (col, _) in keys {
                if width > 0 && *col >= width {
                    return Err(ExecError::ColumnOutOfRange(*col));
                }
            }
            rows.sort_by(|a, b| {
                for (col, descending) in keys {
                    let ordering = cmp_values(&a[*col], &b[*col]);
                    let ordering = if *descending { ordering.reverse() } else { ordering };
                    if ordering != Ordering::Equal {
                        return ordering;
                    }
                }
                Ordering::Equal
            });
            Ok((rows, width))
        }
        Plan::Limit {
            input,
            count,
            offset,
        } => {
            // Streaming top-N: LIMIT over SORT over a scan/filter keeps
            // only the winning rows, instead of sorting and projecting
            // every matching row first. An unbounded LIMIT (SQLite
            // `LIMIT -1`, `count == usize::MAX`, job 00001282) keeps every
            // row, so fall through to the full sort and skip/take.
            let sorted_limit: Option<(&Plan, &[(usize, bool)], Option<&Vec<Expr>>)> =
                if *count == usize::MAX {
                    None
                } else {
                    match input.as_ref() {
                        Plan::Sort {
                            input: sorted_input,
                            keys,
                        } => Some((sorted_input, keys, None)),
                        Plan::Project {
                            input: inner,
                            exprs,
                        } => match inner.as_ref() {
                            Plan::Sort {
                                input: sorted_input,
                                keys,
                            } => Some((sorted_input, keys, Some(exprs))),
                            _ => None,
                        },
                        _ => None,
                    }
                };
            if let Some((sorted_input, keys, project)) = sorted_limit {
                // An expression sort key compiles to a Project over the scan
                // (base columns plus the computed key expressions); unwrap it
                // so the top-N heap evaluates the key expression per row
                // instead of projecting every row before the sort (job
                // 00001254: ORDER BY cast(...) DESC LIMIT 1).
                let (scan_input, sort_exprs): (&Plan, Option<&Vec<Expr>>) = match sorted_input {
                    Plan::Project { input: inner, exprs } if scan_filter(inner).is_some() => {
                        (inner.as_ref(), Some(exprs))
                    }
                    other => (other, None),
                };
                if let Some(winners) = topn_row_indexes(
                    scan_input,
                    sort_exprs,
                    keys,
                    *offset,
                    *count,
                    tables,
                    bindings,
                    outer,
                )? {
                    let (name, _) = scan_filter(scan_input).expect("topn resolved a scan");
                    let table = find_table(tables, name)?;
                    let mut out = Vec::with_capacity(winners.len());
                    for idx in winners {
                        let row = &table.rows[idx];
                        match project {
                            Some(exprs) => {
                                let mut projected = Vec::with_capacity(exprs.len());
                                for expr in exprs.iter() {
                                    projected.push(eval_expr_scan(
                                        expr,
                                        row,
                                        table,
                                        tables,
                                        bindings,
                                        outer,
                                    )?);
                                }
                                out.push(projected);
                            }
                            None => out.push(row.clone()),
                        }
                    }
                    let width = match project {
                        Some(exprs) => exprs.len(),
                        None => table.columns.len(),
                    };
                    return Ok((out, width));
                }
            }
            match input.as_ref() {
                Plan::Search {
                    table,
                    query,
                    with_rowid,
                    with_rank,
                } => {
                    let table = find_table(tables, table)?;
                    let fetch = offset.saturating_add(*count);
                    let rows = search_matched_rows(table, query, *with_rowid, *with_rank, fetch)?;
                    let out = rows.into_iter().skip(*offset).take(*count).collect();
                    return Ok((
                        out,
                        table.columns.len() + usize::from(*with_rowid) + usize::from(*with_rank),
                    ));
                }
                Plan::Scan(name) => {
                    let table = find_table(tables, name)?;
                    let rows = table.rows.iter().skip(*offset).take(*count).cloned().collect();
                    return Ok((rows, table.columns.len()));
                }
                Plan::Project { input: inner, exprs } => {
                    if let Plan::Search {
                        table,
                        query,
                        with_rowid,
                        with_rank,
                    } = inner.as_ref()
                    {
                        let table = find_table(tables, table)?;
                        let fetch = offset.saturating_add(*count);
                        let rows =
                            search_matched_rows(table, query, *with_rowid, *with_rank, fetch)?;
                        let mut out = Vec::with_capacity((*count).min(rows.len()));
                        for row in rows.into_iter().skip(*offset).take(*count) {
                            let mut projected = Vec::with_capacity(exprs.len());
                            for expr in exprs {
                                projected.push(eval_expr_ctx(expr, &row, tables, bindings, outer)?);
                            }
                            out.push(projected);
                        }
                        return Ok((out, exprs.len()));
                    }
                    if let Some((name, predicate)) = scan_filter(inner) {
                        let table = find_table(tables, name)?;
                        let candidates = seek_subset(table, predicate, true, outer, tables, bindings)?;
                        let mut out = Vec::new();
                        let mut skipped = 0usize;
                        match candidates {
                            Some(idxs) => {
                                for idx in idxs {
                                    let row = &table.rows[idx];
                                    if let Some(predicate) = predicate {
                                        if !eval_scan_predicate(predicate, row, table, tables, bindings, outer)? {
                                            continue;
                                        }
                                    }
                                    if skipped < *offset {
                                        skipped += 1;
                                        continue;
                                    }
                                    if out.len() >= *count {
                                        break;
                                    }
                                    let mut projected = Vec::with_capacity(exprs.len());
                                    for expr in exprs {
                                        projected.push(eval_expr_ctx(expr, row, tables, bindings, outer)?);
                                    }
                                    out.push(projected);
                                }
                            }
                            None => {
                                for row in &table.rows {
                                    if let Some(predicate) = predicate {
                                        if !eval_scan_predicate(predicate, row, table, tables, bindings, outer)? {
                                            continue;
                                        }
                                    }
                                    if skipped < *offset {
                                        skipped += 1;
                                        continue;
                                    }
                                    if out.len() >= *count {
                                        break;
                                    }
                                    let mut projected = Vec::with_capacity(exprs.len());
                                    for expr in exprs {
                                        projected.push(eval_expr_ctx(expr, row, tables, bindings, outer)?);
                                    }
                                    out.push(projected);
                                }
                            }
                        }
                        return Ok((out, exprs.len()));
                    }
                }
                Plan::Filter { input: inner, predicate } => {
                    if let Plan::Scan(name) = inner.as_ref() {
                        let table = find_table(tables, name)?;
                        let candidates = seek_subset(table, Some(predicate), true, outer, tables, bindings)?;
                        let mut out = Vec::new();
                        let mut skipped = 0usize;
                        match candidates {
                            Some(idxs) => {
                                for idx in idxs {
                                    let row = &table.rows[idx];
                                    if !eval_scan_predicate(predicate, row, table, tables, bindings, outer)? {
                                        continue;
                                    }
                                    if skipped < *offset {
                                        skipped += 1;
                                        continue;
                                    }
                                    if out.len() >= *count {
                                        break;
                                    }
                                    out.push(row.clone());
                                }
                            }
                            None => {
                                for row in &table.rows {
                                    if !eval_scan_predicate(predicate, row, table, tables, bindings, outer)? {
                                        continue;
                                    }
                                    if skipped < *offset {
                                        skipped += 1;
                                        continue;
                                    }
                                    if out.len() >= *count {
                                        break;
                                    }
                                    out.push(row.clone());
                                }
                            }
                        }
                        return Ok((out, table.columns.len()));
                    }
                }
                _ => {}
            }
            let (rows, width) = execute_inner(input, tables, bindings, outer)?;
            Ok((
                rows.into_iter().skip(*offset).take(*count).collect(),
                width,
            ))
        }
        Plan::Values { rows, width } => Ok((rows.clone(), *width)),
        Plan::Search {
            table: name,
            query,
            with_rowid,
            with_rank,
        } => {
            let table = find_table(tables, name)?;
            let rows = search_matched_rows(table, query, *with_rowid, *with_rank, table.rows.len())?;
            Ok((
                rows,
                table.columns.len() + usize::from(*with_rowid) + usize::from(*with_rank),
            ))
        }
        Plan::Rowid { input } => {
            // A scanned table carries its real SQLite rowids (the bench loader and
            // store scan keep them on the Table); the implicit rowid column must
            // report those, not the 1-based row position, or joins and
            // predicates on rowid miss rows after any rowid gap (job 00001196).
            let rowids = match input.as_ref() {
                Plan::Scan(name) => find_table(tables, name)?.rowids.clone(),
                _ => None,
            };
            let (rows, width) = execute_inner(input, tables, bindings, outer)?;
            let out = rows
                .into_iter()
                .enumerate()
                .map(|(idx, mut row)| {
                    let rowid = rowids
                        .as_ref()
                        .and_then(|ids| ids.get(idx).copied())
                        .unwrap_or(idx as i64 + 1);
                    row.push(Value::Int(rowid));
                    row
                })
                .collect();
            Ok((out, width + 1))
        }
    }
}

/// Lock the lazily built FTS5 scan index cache of a table.
fn fts_cache_lock(
    table: &Table,
) -> std::sync::MutexGuard<'_, Option<Arc<FtsScanIndex>>> {
    table
        .fts_cache
        .lock()
        .unwrap_or_else(|poisoned| poisoned.into_inner())
}

/// The FTS5 scan index for an FTS5 virtual table's content rows, built once
/// from the table's columns, rows and content rowids and cached on it.
fn table_fts_index(table: &Table) -> Result<Arc<FtsScanIndex>, ExecError> {
    if let Some(index) = fts_cache_lock(table).as_ref() {
        return Ok(index.clone());
    }
    let schema = Fts5Schema {
        name: table.name.clone(),
        columns: table.columns.clone(),
        content: None,
        content_rowid: None,
        tokenize: None,
    };
    let mut rows = Vec::with_capacity(table.rows.len());
    for (idx, row) in table.rows.iter().enumerate() {
        let rowid = match &table.rowids {
            Some(rowids) => rowids.get(idx).copied().unwrap_or(idx as i64 + 1),
            None => idx as i64 + 1,
        };
        rows.push(FtsScanRow {
            rowid: rowid as u64,
            values: row.iter().map(value_fts_text).collect(),
        });
    }
    let index = FtsScanIndex::build(schema, rows)
        .map_err(|error| ExecError::Search(format!("{}: {}", error.code(), error)))?;
    let index = Arc::new(index);
    let mut slot = fts_cache_lock(table);
    if let Some(existing) = slot.as_ref() {
        return Ok(existing.clone());
    }
    *slot = Some(index.clone());
    Ok(index)
}

/// The matched rows of one FTS5 search over `table`, in rowid scan order,
/// materialising at most `max_hits` rows (the query's limit + offset). Each
/// row is the content row's original values, with the content rowid appended
/// when `with_rowid`.
fn search_matched_rows(
    table: &Table,
    query: &str,
    with_rowid: bool,
    with_rank: bool,
    max_hits: usize,
) -> Result<Vec<Vec<Value>>, ExecError> {
    let index = table_fts_index(table)?;
    let hits = index
        .scan(query, max_hits)
        .map_err(|error| ExecError::Search(format!("{}: {}", error.code(), error)))?;
    let scores: Vec<(u64, f64)> = if with_rank {
        let rows = table.rows.len().max(1);
        index
            .ranked(query, rows)
            .map_err(|error| ExecError::Search(format!("{}: {}", error.code(), error)))?
    } else {
        Vec::new()
    };
    let sorted = table.rowids_sorted;
    let mut out = Vec::with_capacity(hits.len());
    for hit in hits {
        let idx = match &table.rowids {
            Some(ids) if sorted => ids.binary_search(&(hit.rowid as i64)).ok(),
            Some(ids) => ids.iter().position(|value| *value == hit.rowid as i64),
            None => {
                if hit.rowid >= 1 && hit.rowid <= table.rows.len() as u64 {
                    Some(hit.rowid as usize - 1)
                } else {
                    None
                }
            }
        };
        let Some(idx) = idx else {
            continue;
        };
        let mut row = table.rows[idx].clone();
        if with_rowid {
            row.push(Value::Int(hit.rowid as i64));
        }
        if with_rank {
            let score = scores
                .iter()
                .find(|(id, _)| *id == hit.rowid)
                .map(|(_, score)| *score)
                .unwrap_or(0.0);
            row.push(Value::Real(-score));
        }
        out.push(row);
    }
    Ok(out)
}

/// Query terms for `snippet()`/`highlight()`: lowercased word tokens with the
/// FTS5 AND/OR/NOT operators and `column:` selectors dropped; a trailing `*`
/// keeps the prefix marker.
fn fts_query_terms(query: &str) -> Vec<String> {
    let mut terms: Vec<String> = Vec::new();
    let mut current = String::new();
    let finish = |current: &mut String, terms: &mut Vec<String>, marker: Option<char>| {
        if current.is_empty() {
            return;
        }
        let mut lower = current.to_lowercase();
        current.clear();
        if marker == Some(':') {
            return;
        }
        if matches!(lower.as_str(), "and" | "or" | "not") {
            return;
        }
        if marker == Some('*') {
            lower.push('*');
        }
        if !terms.contains(&lower) {
            terms.push(lower);
        }
    };
    for ch in query.chars() {
        if ch.is_alphanumeric() || ch == '_' {
            current.push(ch);
        } else {
            let marker = if ch == '*' {
                Some('*')
            } else if ch == ':' {
                Some(':')
            } else {
                None
            };
            finish(&mut current, &mut terms, marker);
        }
    }
    finish(&mut current, &mut terms, None);
    terms
}

/// The text an FTS5 index sees for one column cell.
fn value_fts_text(value: &Value) -> String {
    match value {
        Value::Null => String::new(),
        Value::Int(n) => n.to_string(),
        Value::Real(f) => format!("{f}"),
        Value::Text(text) => text.clone(),
        Value::RawText(bytes) => String::from_utf8_lossy(bytes).into_owned(),
        Value::Blob(bytes) => String::from_utf8_lossy(bytes).into_owned(),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn t(text: &str) -> Value {
        Value::Text(text.to_string())
    }

    fn col(idx: usize) -> Expr {
        Expr::Column(idx)
    }

    fn lit(value: Value) -> Expr {
        Expr::Literal(value)
    }

    fn bin(left: Expr, op: BinOp, right: Expr) -> Expr {
        Expr::Binary(Box::new(left), op, Box::new(right))
    }

    fn users() -> Table {
        Table::new(
            "users",
            &["id", "name", "age", "city"],
            vec![
                vec![Value::Int(1), t("amy"), Value::Int(34), t("lyon")],
                vec![Value::Int(2), t("bo"), Value::Int(17), t("lyon")],
                vec![Value::Int(3), t("cy"), Value::Int(52), t("oslo")],
                vec![Value::Int(4), t("di"), Value::Null, t("oslo")],
            ],
        )
        .unwrap()
    }

    fn orders() -> Table {
        Table::new(
            "orders",
            &["oid", "user_id", "total"],
            vec![
                vec![Value::Int(10), Value::Int(1), Value::Int(50)],
                vec![Value::Int(11), Value::Int(1), Value::Real(25.0)],
                vec![Value::Int(12), Value::Int(3), Value::Int(9)],
            ],
        )
        .unwrap()
    }

    #[test]
    fn crate_id_and_version_are_set() {
        assert_eq!(CRATE_NAME, "jawnql-exec");
        assert!(!VERSION.is_empty());
        assert_eq!(jawnql_types::CRATE_NAME, "jawnql-types");
    }

    #[test]
    fn streaming_filter_project_limit_matches_generic_plans() {
        let plan = Plan::Limit {
            count: 2,
            offset: 1,
            input: Box::new(Plan::Project {
                exprs: vec![col(1), bin(col(2), BinOp::Gt, lit(Value::Int(20)))],
                input: Box::new(Plan::Filter {
                    input: Box::new(Plan::Scan("users".to_string())),
                    predicate: bin(col(2), BinOp::Ge, lit(Value::Int(17))),
                }),
            }),
        };
        let rows = execute(&plan, &[users()]).unwrap();
        assert_eq!(
            rows,
            vec![
                vec![t("bo"), Value::Int(0)],
                vec![t("cy"), Value::Int(1)],
            ]
        );

        let filtered = Plan::Filter {
            input: Box::new(Plan::Scan("users".to_string())),
            predicate: bin(col(2), BinOp::Gt, lit(Value::Int(30))),
        };
        let rows = execute(&filtered, &[users()]).unwrap();
        assert_eq!(
            rows,
            vec![
                vec![Value::Int(1), t("amy"), Value::Int(34), t("lyon")],
                vec![Value::Int(3), t("cy"), Value::Int(52), t("oslo")],
            ]
        );
    }

    #[test]
    fn filter_project_with_function_and_arithmetic() {
        let plan = Plan::Project {
            input: Box::new(Plan::Filter {
                input: Box::new(Plan::Scan("users".to_string())),
                predicate: bin(col(2), BinOp::Gt, lit(Value::Int(30))),
            }),
            exprs: vec![
                Expr::Func("upper".to_string(), vec![col(1)]),
                bin(col(2), BinOp::Add, lit(Value::Int(1))),
                bin(col(1), BinOp::Concat, lit(t("!"))),
            ],
        };
        let rows = execute(&plan, &[users()]).unwrap();
        assert_eq!(
            rows,
            vec![
                vec![t("AMY"), Value::Int(35), t("amy!")],
                vec![t("CY"), Value::Int(53), t("cy!")],
            ]
        );
    }

    #[test]
    fn null_logic_div_zero_and_case() {
        let plan = Plan::Project {
            input: Box::new(Plan::Scan("users".to_string())),
            exprs: vec![
                bin(col(2), BinOp::Div, lit(Value::Int(0))),
                Expr::IsNull(Box::new(col(2))),
                Expr::Case {
                    when: Box::new(bin(col(2), BinOp::Gt, lit(Value::Int(40)))),
                    then: Box::new(lit(t("senior"))),
                    otherwise: Box::new(lit(t("junior"))),
                },
                bin(lit(Value::Int(0)), BinOp::And, col(2)),
                bin(lit(Value::Int(1)), BinOp::Or, col(2)),
            ],
        };
        let rows = execute(&plan, &[users()]).unwrap();
        assert_eq!(rows[0][0], Value::Null, "x/0 is NULL");
        assert_eq!(rows[3][1], Value::Int(1));
        assert_eq!(rows[0][1], Value::Int(0));
        assert_eq!(rows[2][2], t("senior"));
        assert_eq!(rows[3][2], t("junior"), "NULL condition takes ELSE");
        assert_eq!(rows[3][3], Value::Int(0), "FALSE AND NULL is FALSE");
        assert_eq!(rows[3][4], Value::Int(1), "TRUE OR NULL is TRUE");
    }

    #[test]
    fn bitwise_and_shift_match_sqlite_cast_semantics() {
        // Expected values are SQLite's (verified against sqlite3): operands
        // CAST to INTEGER, NULL propagates, negative shifts reverse
        // direction, |shift| >= 64 saturates and left overflow wraps.
        let cases: Vec<(Expr, Value)> = vec![
            (bin(lit(Value::Int(5)), BinOp::BitAnd, lit(Value::Int(3))), Value::Int(1)),
            (bin(lit(Value::Int(5)), BinOp::BitOr, lit(Value::Int(3))), Value::Int(7)),
            (Expr::BitNot(Box::new(lit(Value::Int(5)))), Value::Int(-6)),
            (Expr::BitNot(Box::new(lit(Value::Int(-1)))), Value::Int(0)),
            (bin(lit(Value::Int(1)), BinOp::ShiftLeft, lit(Value::Int(3))), Value::Int(8)),
            (bin(lit(Value::Int(256)), BinOp::ShiftRight, lit(Value::Int(2))), Value::Int(64)),
            (bin(lit(Value::Int(1)), BinOp::ShiftLeft, lit(Value::Int(63))), Value::Int(i64::MIN)),
            (bin(lit(Value::Int(1)), BinOp::ShiftLeft, lit(Value::Int(64))), Value::Int(0)),
            (bin(lit(Value::Int(8)), BinOp::ShiftRight, lit(Value::Int(64))), Value::Int(0)),
            (bin(lit(Value::Int(-8)), BinOp::ShiftRight, lit(Value::Int(64))), Value::Int(-1)),
            (bin(lit(Value::Int(1)), BinOp::ShiftLeft, lit(Value::Int(-1))), Value::Int(0)),
            (bin(lit(Value::Int(8)), BinOp::ShiftRight, lit(Value::Int(-1))), Value::Int(16)),
            (bin(lit(Value::Int(-8)), BinOp::ShiftRight, lit(Value::Int(1))), Value::Int(-4)),
            (bin(lit(Value::Real(5.9)), BinOp::BitAnd, lit(Value::Int(3))), Value::Int(1)),
            (bin(lit(t("5")), BinOp::BitAnd, lit(Value::Int(3))), Value::Int(1)),
            (bin(lit(t("abc")), BinOp::BitAnd, lit(Value::Int(1))), Value::Int(0)),
            (bin(lit(t("5abc")), BinOp::BitOr, lit(Value::Int(0))), Value::Int(5)),
            (bin(lit(Value::Blob(vec![1, 2])), BinOp::BitAnd, lit(Value::Int(255))), Value::Int(0)),
            (bin(lit(Value::Int(i64::MAX)), BinOp::ShiftLeft, lit(Value::Int(1))), Value::Int(-2)),
            (bin(lit(Value::Int(20)), BinOp::ShiftRight, lit(Value::Real(2.9))), Value::Int(5)),
            (bin(lit(Value::Null), BinOp::BitAnd, lit(Value::Int(1))), Value::Null),
            (bin(lit(Value::Int(1)), BinOp::BitOr, lit(Value::Null)), Value::Null),
            (Expr::BitNot(Box::new(lit(Value::Null))), Value::Null),
            (bin(lit(Value::Int(8)), BinOp::ShiftLeft, lit(Value::Int(i64::MIN))), Value::Int(0)),
            (bin(lit(Value::Int(-8)), BinOp::ShiftRight, lit(Value::Int(i64::MIN))), Value::Int(0)),
        ];
        for (expr, expected) in cases {
            assert_eq!(eval_expr(&expr, &[]).unwrap(), expected, "{expr:?}");
        }
    }

    #[test]
    fn inner_and_left_hash_joins() {
        let make = |join_type: JoinType| Plan::Join {
            left: Box::new(Plan::Scan("users".to_string())),
            right: Box::new(Plan::Scan("orders".to_string())),
            left_key: 0,
            right_key: 1,
            join_type,
        };
        let inner = execute(&make(JoinType::Inner), &[users(), orders()]).unwrap();
        assert_eq!(inner.len(), 3);
        assert_eq!(inner[0][6], Value::Int(50));

        let left = execute(&make(JoinType::Left), &[users(), orders()]).unwrap();
        assert_eq!(left.len(), 5);
        let bo = left.iter().find(|r| r[1] == t("bo")).unwrap();
        assert_eq!(bo[4], Value::Null, "unmatched left row pads NULLs");
        assert_eq!(bo.len(), 7);
    }

    #[test]
    fn streaming_group_keys_unify_numeric_and_null_keys() {
        // The hash-bucketed group index (no join_key String encoding) must
        // keep join_key's numeric-unifying equality: 1 and 1.0 share a group,
        // NULLs group together, and text '1' stays separate (job 00001271).
        let keys = Table::new(
            "keys2",
            &["k"],
            vec![
                vec![Value::Int(1)],
                vec![Value::Real(1.0)],
                vec![Value::Text("1".to_string())],
                vec![Value::Null],
                vec![Value::Null],
                vec![Value::Int(2)],
            ],
        )
        .unwrap();
        let plan = Plan::AggregateRows {
            input: Box::new(Plan::Scan("keys2".to_string())),
            group_by: vec![col(0)],
            aggregates: vec![AggArg {
                func: "count".to_string(),
                arg: None,
            }],
        };
        let rows = execute(&plan, &[keys]).unwrap();
        assert_eq!(
            rows,
            vec![
                vec![Value::Null, Value::Int(2)],
                vec![Value::Int(1), Value::Int(2)],
                vec![Value::Int(2), Value::Int(1)],
                vec![Value::Text("1".to_string()), Value::Int(1)],
            ]
        );
    }

    #[test]
    fn group_by_without_order_by_is_key_sorted_in_both_engines() {
        let keys = Table::new(
            "keys",
            &["k", "v"],
            vec![
                vec![Value::Text("zeta".to_string()), Value::Int(1)],
                vec![Value::Text("alpha".to_string()), Value::Int(2)],
                vec![Value::Null, Value::Int(4)],
                vec![Value::Text("zeta".to_string()), Value::Int(3)],
            ],
        )
        .unwrap();
        let legacy = Plan::Aggregate {
            input: Box::new(Plan::Scan("keys".to_string())),
            group_by: vec![0],
            aggregates: vec![AggSpec { func: "sum".to_string(), column: Some(1) }],
        };
        let expected = vec![
            vec![Value::Null, Value::Int(4)],
            vec![Value::Text("alpha".to_string()), Value::Int(2)],
            vec![Value::Text("zeta".to_string()), Value::Int(4)],
        ];
        let rows = execute(&legacy, &[keys.clone()]).unwrap();
        assert_eq!(rows, expected, "GROUP BY without ORDER BY is key-sorted");
        let expr_plan = Plan::AggregateRows {
            input: Box::new(Plan::Scan("keys".to_string())),
            group_by: vec![Expr::Column(0)],
            aggregates: vec![AggArg { func: "sum".to_string(), arg: Some(Expr::Column(1)) }],
        };
        let rows = execute(&expr_plan, &[keys]).unwrap();
        assert_eq!(rows, expected, "AggregateRows without ORDER BY is key-sorted");
    }

    #[test]
    fn group_by_aggregates_count_sum_avg() {
        let plan = Plan::Aggregate {
            input: Box::new(Plan::Scan("users".to_string())),
            group_by: vec![3],
            aggregates: vec![
                AggSpec { func: "count".to_string(), column: None },
                AggSpec { func: "count".to_string(), column: Some(2) },
                AggSpec { func: "sum".to_string(), column: Some(2) },
                AggSpec { func: "avg".to_string(), column: Some(2) },
            ],
        };
        let rows = execute(&plan, &[users()]).unwrap();
        assert_eq!(
            rows,
            vec![
                vec![t("lyon"), Value::Int(2), Value::Int(2), Value::Int(51), Value::Real(25.5)],
                vec![t("oslo"), Value::Int(2), Value::Int(1), Value::Int(52), Value::Real(52.0)],
            ]
        );

        let whole = Plan::Aggregate {
            input: Box::new(Plan::Scan("users".to_string())),
            group_by: vec![],
            aggregates: vec![AggSpec { func: "count".to_string(), column: None }],
        };
        assert_eq!(
            execute(&whole, &[users()]).unwrap(),
            vec![vec![Value::Int(4)]]
        );
    }

    #[test]
    fn whole_table_count_star_fast_path() {
        // A whole-table COUNT(*) returns the scan's row count directly, and a
        // filtered whole-table count still evaluates the predicate per row.
        let unfiltered = Plan::AggregateRows {
            input: Box::new(Plan::Scan("users".to_string())),
            group_by: vec![],
            aggregates: vec![
                AggArg { func: "count".to_string(), arg: None },
                AggArg { func: "count".to_string(), arg: Some(lit(Value::Int(1))) },
            ],
        };
        assert_eq!(
            execute(&unfiltered, &[users()]).unwrap(),
            vec![vec![Value::Int(4), Value::Int(4)]]
        );
        let filtered = Plan::AggregateRows {
            input: Box::new(Plan::Filter {
                input: Box::new(Plan::Scan("users".to_string())),
                predicate: bin(col(1), BinOp::Like, lit(t("a%"))),
            }),
            group_by: vec![],
            aggregates: vec![
                AggArg { func: "count".to_string(), arg: None },
                AggArg { func: "count".to_string(), arg: Some(lit(Value::Int(1))) },
            ],
        };
        assert_eq!(
            execute(&filtered, &[users()]).unwrap(),
            vec![vec![Value::Int(1), Value::Int(1)]]
        );
        let legacy = Plan::Aggregate {
            input: Box::new(Plan::Scan("users".to_string())),
            group_by: vec![],
            aggregates: vec![AggSpec { func: "count".to_string(), column: None }],
        };
        assert_eq!(
            execute(&legacy, &[users()]).unwrap(),
            vec![vec![Value::Int(4)]]
        );
    }

    #[test]
    fn computed_predicates_use_case_and_cast_fast_arms() {
        let table = Table::new(
            "events",
            &["source", "ts"],
            vec![
                vec![t("Internet"), t("-5000000000000001")],
                vec![t("GAME"), t("10")],
                vec![t("music"), t("5")],
                vec![Value::Null, t("0")],
            ],
        )
        .unwrap();
        let lower_source = Expr::Func("lower".to_string(), vec![col(0)]);
        let upper_source = Expr::Func("upper".to_string(), vec![col(0)]);
        let cast_ts = Expr::Cast(Box::new(col(1)), "INTEGER".to_string());
        let run = |predicate: Expr| -> Vec<Vec<Value>> {
            let plan = Plan::Filter {
                input: Box::new(Plan::Scan("events".to_string())),
                predicate,
            };
            execute(&plan, &[table.clone()]).unwrap()
        };
        // lower(col) = 'internet' (and the reversed literal = lower(col)).
        assert_eq!(run(bin(lower_source.clone(), BinOp::Eq, lit(t("internet")))).len(), 1);
        assert_eq!(run(bin(lit(t("internet")), BinOp::Eq, lower_source.clone())).len(), 1);
        // lower(col) IN (...) lowers to an OR of equalities.
        let in_list = Expr::Binary(
            Box::new(bin(lower_source.clone(), BinOp::Eq, lit(t("internet")))),
            BinOp::Or,
            Box::new(bin(lower_source.clone(), BinOp::Eq, lit(t("game")))),
        );
        assert_eq!(run(in_list).len(), 2);
        // upper(col) = 'MUSIC'; <> rejects NULL like SQLite.
        assert_eq!(run(bin(upper_source.clone(), BinOp::Eq, lit(t("MUSIC")))).len(), 1);
        assert_eq!(run(bin(upper_source, BinOp::Ne, lit(t("MUSIC")))).len(), 2);
        // CAST(col AS INTEGER) against a literal, both operand orders.
        assert_eq!(
            run(bin(cast_ts.clone(), BinOp::Lt, lit(Value::Int(-1_000_000_000_000_000))))
                .len(),
            1
        );
        assert_eq!(
            run(bin(lit(Value::Int(-1_000_000_000_000_000)), BinOp::Gt, cast_ts)).len(),
            1
        );
        // A folded literal with uppercase bytes does not match a lowered value.
        assert_eq!(run(bin(lower_source, BinOp::Eq, lit(t("INTERNET")))).len(), 0);
    }

    #[test]
    fn or_equality_conjunct_drives_seek() {
        let table = Table::new(
            "kinds",
            &["kind", "n"],
            vec![
                vec![t("a"), Value::Int(1)],
                vec![t("b"), Value::Int(0)],
                vec![t("c"), Value::Int(3)],
                vec![t("a"), Value::Int(5)],
                vec![t("d"), Value::Int(9)],
                vec![t("e"), Value::Int(2)],
                vec![t("f"), Value::Int(7)],
                vec![t("g"), Value::Int(4)],
            ],
        )
        .unwrap();
        // (kind = 'a' OR kind = 'b') AND n > 0: the OR tree beside another
        // filter still drives the equality seek (superset [0, 1, 3]).
        let kinds_or = Expr::Binary(
            Box::new(bin(col(0), BinOp::Eq, lit(t("a")))),
            BinOp::Or,
            Box::new(bin(col(0), BinOp::Eq, lit(t("b")))),
        );
        let predicate = Expr::Binary(
            Box::new(kinds_or),
            BinOp::And,
            Box::new(bin(col(1), BinOp::Gt, lit(Value::Int(0)))),
        );
        let subset =
            seek_subset(&table, Some(&predicate), true, None, &[table.clone()], &Bindings::default()).unwrap();
        assert_eq!(subset, Some(vec![0, 1, 3]));
        let plan = Plan::Filter {
            input: Box::new(Plan::Scan("kinds".to_string())),
            predicate,
        };
        assert_eq!(execute(&plan, &[table]).unwrap().len(), 2);
    }

    #[test]
    fn in_list_conjuncts_intersect_and_subquery_in_seeks() {
        let settings = Table::new(
            "settings",
            &["setting", "value"],
            vec![
                vec![t("pos"), t("person")],
                vec![t("pos"), t("x")],
                vec![t("mab"), t("vendor")],
                vec![t("phone"), t("y")],
                vec![t("mab"), t("person")],
                vec![t("pos"), t("corporation")],
            ],
        )
        .unwrap();
        // setting IN (...) AND value IN (...) (the Phone.pm shape): both OR
        // lists are equality seek conjuncts, so their intersection drives the
        // scan instead of the first list alone.
        let settings_or = Expr::Binary(
            Box::new(bin(col(0), BinOp::Eq, lit(t("pos")))),
            BinOp::Or,
            Box::new(bin(col(0), BinOp::Eq, lit(t("mab")))),
        );
        let values_or = Expr::Binary(
            Box::new(bin(col(1), BinOp::Eq, lit(t("person")))),
            BinOp::Or,
            Box::new(Expr::Binary(
                Box::new(bin(col(1), BinOp::Eq, lit(t("vendor")))),
                BinOp::Or,
                Box::new(bin(col(1), BinOp::Eq, lit(t("corporation")))),
            )),
        );
        let predicate = Expr::Binary(Box::new(settings_or), BinOp::And, Box::new(values_or));
        let subset = seek_subset(
            &settings,
            Some(&predicate),
            false,
            None,
            &[settings.clone()],
            &Bindings::default(),
        )
        .unwrap();
        assert_eq!(subset, Some(vec![0, 2, 4, 5]));
        let plan = Plan::Filter {
            input: Box::new(Plan::Scan("settings".to_string())),
            predicate,
        };
        let rows = execute(&plan, &[settings]).unwrap();
        assert_eq!(rows.len(), 4);
        assert!(
            rows.iter().all(|row| row[1] != t("x")),
            "the pos/x row is rejected by the intersected conjunct"
        );

        // app IN (SELECT app FROM wanted): the uncorrelated subquery's cached
        // rows are an equality list over `app`, so the seek drives the scan.
        let apps = Table::new(
            "apps",
            &["app", "n"],
            vec![
                vec![t("a"), Value::Int(1)],
                vec![t("b"), Value::Int(2)],
                vec![t("c"), Value::Int(3)],
                vec![t("d"), Value::Int(4)],
            ],
        )
        .unwrap();
        let wanted = Table::new("wanted", &["app"], vec![vec![t("a")], vec![t("c")]]).unwrap();
        let subquery_plan = Plan::Project {
            input: Box::new(Plan::Scan("wanted".to_string())),
            exprs: vec![col(0)],
        };
        let in_subquery = Expr::InSubquery {
            expr: Box::new(col(0)),
            plan: Box::new(subquery_plan),
            negated: false,
        };
        let tables = vec![apps.clone(), wanted];
        let subset = seek_subset(
            &apps,
            Some(&in_subquery),
            true,
            None,
            &tables,
            &Bindings::default(),
        )
        .unwrap();
        assert_eq!(subset, Some(vec![0, 2]));
        let plan = Plan::Filter {
            input: Box::new(Plan::Scan("apps".to_string())),
            predicate: in_subquery,
        };
        let rows = execute(&plan, &tables).unwrap();
        assert_eq!(rows.len(), 2);
        assert_eq!(rows[0][0], t("a"));
        assert_eq!(rows[1][0], t("c"));

        // NOT IN (subquery) matches almost every row: no seek, scan results.
        let not_in = Expr::InSubquery {
            expr: Box::new(col(0)),
            plan: Box::new(Plan::Project {
                input: Box::new(Plan::Scan("wanted".to_string())),
                exprs: vec![col(0)],
            }),
            negated: true,
        };
        assert!(seek_subset(&apps, Some(&not_in), true, None, &tables, &Bindings::default())
            .unwrap()
            .is_none());
        let plan = Plan::Filter {
            input: Box::new(Plan::Scan("apps".to_string())),
            predicate: not_in,
        };
        assert_eq!(execute(&plan, &tables).unwrap().len(), 2);
    }

    #[test]
    fn in_list_count_uses_the_exact_seek_subset() {
        let kinds = Table::new(
            "kinds",
            &["kind", "n"],
            vec![
                vec![t("a"), Value::Int(1)],
                vec![t("b"), Value::Int(0)],
                vec![t("c"), Value::Int(3)],
                vec![t("a"), Value::Int(5)],
                vec![Value::Null, Value::Int(9)],
            ],
        )
        .unwrap();
        // count(*) WHERE kind IN ('a', 'b', 'a', NULL): duplicates and NULL
        // literals neither double-count nor match the NULL row.
        let in_list = Expr::Binary(
            Box::new(Expr::Binary(
                Box::new(Expr::Binary(
                    Box::new(bin(col(0), BinOp::Eq, lit(t("a")))),
                    BinOp::Or,
                    Box::new(bin(col(0), BinOp::Eq, lit(t("b")))),
                )),
                BinOp::Or,
                Box::new(bin(col(0), BinOp::Eq, lit(t("a")))),
            )),
            BinOp::Or,
            Box::new(bin(col(0), BinOp::Eq, lit(Value::Null))),
        );
        let plan = Plan::AggregateRows {
            input: Box::new(Plan::Filter {
                input: Box::new(Plan::Scan("kinds".to_string())),
                predicate: in_list,
            }),
            group_by: vec![],
            aggregates: vec![AggArg {
                func: "count".to_string(),
                arg: None,
            }],
        };
        assert_eq!(
            execute(&plan, &[kinds]).unwrap(),
            vec![vec![Value::Int(3)]],
            "'a' twice and 'b' once; NULL literal and NULL row do not match"
        );
    }

    #[test]
    fn in_list_count_matches_scan_on_mixed_affinity_literals() {
        let mut nums = Table::new(
            "nums",
            &["n", "label"],
            vec![
                vec![Value::Int(1), t("one")],
                vec![Value::Int(2), t("two")],
                // An unnormalized text cell in an INTEGER-affinity column:
                // TEXT vs INTEGER rank makes it unequal on both paths.
                vec![t("01"), t("text")],
                vec![Value::Null, t("null")],
                vec![Value::Int(1), t("dup")],
            ],
        )
        .unwrap();
        nums.set_column_affinities(vec![Affinity::Integer, Affinity::Text]);
        // n IN ('1', '01', 1, NULL, '1'): INTEGER affinity coerces both text
        // literals to Int(1) in the leaf comparison and in the seek key, the
        // duplicate literal dedups and NULL never matches.
        let eq_lit = |value: Value| bin(col(0), BinOp::Eq, lit(value));
        let in_list = Expr::Binary(
            Box::new(Expr::Binary(
                Box::new(Expr::Binary(
                    Box::new(Expr::Binary(
                        Box::new(eq_lit(t("1"))),
                        BinOp::Or,
                        Box::new(eq_lit(t("01"))),
                    )),
                    BinOp::Or,
                    Box::new(eq_lit(Value::Int(1))),
                )),
                BinOp::Or,
                Box::new(eq_lit(Value::Null)),
            )),
            BinOp::Or,
            Box::new(eq_lit(t("1"))),
        );
        let filter = Plan::Filter {
            input: Box::new(Plan::Scan("nums".to_string())),
            predicate: in_list,
        };
        let count_plan = Plan::AggregateRows {
            input: Box::new(filter.clone()),
            group_by: vec![],
            aggregates: vec![AggArg {
                func: "count".to_string(),
                arg: None,
            }],
        };
        // The exact seek-count shortcut (whole_scan_count) must agree with the
        // generic per-row scan of the same predicate.
        let scanned = execute(&filter, &[nums.clone()]).unwrap();
        let counted = execute(&count_plan, &[nums]).unwrap();
        assert_eq!(
            counted,
            vec![vec![Value::Int(scanned.len() as i64)]],
            "the seek-count shortcut equals the scan count"
        );
        assert_eq!(scanned.len(), 2, "Int(1) twice; Text('01'), Int(2) and NULL do not match");
    }

    #[test]
    fn text_column_affinity_coerces_numeric_literal_like_sqlite() {
        let mut tbl = users();
        tbl.columns = vec![
            "id".to_string(),
            "timestamp".to_string(),
            "stop_seen".to_string(),
            "note".to_string(),
        ];
        tbl.rows = vec![
            vec![Value::Int(1), t("-137921505368"), Value::Text("yes".to_string()), t("a")],
            vec![Value::Int(2), t("0"), Value::Null, t("b")],
            vec![Value::Int(3), t("250"), Value::Null, t("c")],
        ];
        tbl.set_column_affinities(vec![
            Affinity::Integer,
            Affinity::Text,
            Affinity::Text,
            Affinity::Text,
        ]);

        // `timestamp <= 0`: TEXT affinity coerces 0 to '0'; '-137...' <= '0'.
        let le_zero = Plan::Filter {
            input: Box::new(Plan::Scan("users".to_string())),
            predicate: bin(col(1), BinOp::Le, lit(Value::Int(0))),
        };
        let rows = execute(&le_zero, &[tbl.clone()]).unwrap();
        assert_eq!(rows.len(), 2, "'-137...' and '0' are both <= '0'");
        let ids: Vec<&Value> = rows.iter().map(|row| &row[0]).collect();
        assert!(ids.contains(&&Value::Int(1)) && ids.contains(&&Value::Int(2)));

        // `stop_seen is null and timestamp <= 0` -> the null stop_seen '0' row.
        let null_and_le = Plan::Filter {
            input: Box::new(Plan::Scan("users".to_string())),
            predicate: bin(
                Expr::IsNull(Box::new(col(2))),
                BinOp::And,
                bin(col(1), BinOp::Le, lit(Value::Int(0))),
            ),
        };
        let rows = execute(&null_and_le, &[tbl.clone()]).unwrap();
        assert_eq!(rows.len(), 1);
        assert_eq!(rows[0][0], Value::Int(2));

        // `timestamp >= 0` counts '0' and '250' (2), not the negative text.
        let ge_zero_count = Plan::AggregateRows {
            input: Box::new(Plan::Filter {
                input: Box::new(Plan::Scan("users".to_string())),
                predicate: bin(col(1), BinOp::Ge, lit(Value::Int(0))),
            }),
            group_by: vec![],
            aggregates: vec![AggArg {
                func: "count".to_string(),
                arg: None,
            }],
        };
        assert_eq!(
            execute(&ge_zero_count, &[tbl.clone()]).unwrap(),
            vec![vec![Value::Int(2)]]
        );

        // A text literal matches without coercion; explicit CAST still works.
        let text_lit = Plan::Filter {
            input: Box::new(Plan::Scan("users".to_string())),
            predicate: bin(col(1), BinOp::Le, lit(t("0"))),
        };
        assert_eq!(execute(&text_lit, &[tbl.clone()]).unwrap().len(), 2);
        let cast_le = Plan::Filter {
            input: Box::new(Plan::Scan("users".to_string())),
            predicate: bin(
                Expr::Cast(Box::new(col(1)), "INTEGER".to_string()),
                BinOp::Le,
                lit(Value::Int(0)),
            ),
        };
        assert_eq!(execute(&cast_le, &[tbl.clone()]).unwrap().len(), 2);

        // An OR falls through to eval_expr_ctx; the affinity still applies.
        let or_plan = Plan::Filter {
            input: Box::new(Plan::Scan("users".to_string())),
            predicate: bin(
                bin(col(1), BinOp::Le, lit(Value::Int(0))),
                BinOp::Or,
                bin(col(3), BinOp::Eq, lit(t("zzz"))),
            ),
        };
        assert_eq!(execute(&or_plan, &[tbl.clone()]).unwrap().len(), 2);

        // INTEGER column vs numeric text literal applies numeric affinity.
        let mut nums = users();
        nums.rows = vec![vec![
            Value::Int(1),
            t("a"),
            Value::Int(5),
            t("x"),
        ]];
        nums.set_column_affinities(vec![
            Affinity::Integer,
            Affinity::Text,
            Affinity::Integer,
            Affinity::Text,
        ]);
        let text_eq = Plan::Filter {
            input: Box::new(Plan::Scan("users".to_string())),
            predicate: bin(col(2), BinOp::Eq, lit(t("5"))),
        };
        assert_eq!(execute(&text_eq, &[nums.clone()]).unwrap().len(), 1);

        // No declared affinities keeps the old type-rank behaviour.
        let mut untyped = tbl;
        untyped.column_affinities.clear();
        assert_eq!(execute(&le_zero, &[untyped]).unwrap().len(), 0);
    }

    #[test]
    fn eval_expr_affinity_survives_extra_loaded_tables_for_scan_rows() {
        // Follow-up to scan_predicate_affinity_survives_extra_loaded_tables
        // (job 00001238): a projection expression and an OR predicate that
        // falls through to eval_expr_ctx still see the scanned table's TEXT
        // affinity when the executor holds more loaded tables than the row
        // spans. Derived rows (aggregate output / HAVING) keep the strict guard.
        let mut tbl = Table::new(
            "events",
            &["id", "timestamp", "stop_seen"],
            vec![
                vec![Value::Int(1), t("-137921505368"), t("yes")],
                vec![Value::Int(2), t("0"), Value::Null],
                vec![Value::Int(3), t("250"), Value::Null],
            ],
        )
        .unwrap();
        tbl.set_column_affinities(vec![Affinity::Integer, Affinity::Text, Affinity::Text]);
        let extra = Table::new("other", &["a", "b"], vec![vec![Value::Int(1), t("x")]]).unwrap();
        let tables = vec![extra, tbl];

        // `select (timestamp <= 0) from events`: projection over a scan row.
        let projected = Plan::Project {
            input: Box::new(Plan::Scan("events".to_string())),
            exprs: vec![bin(col(1), BinOp::Le, lit(Value::Int(0)))],
        };
        let rows = execute(&projected, &tables).unwrap();
        assert_eq!(
            rows,
            vec![
                vec![Value::Int(1)],
                vec![Value::Int(1)],
                vec![Value::Int(0)],
            ],
            "'-137...' and '0' are <= '0' under TEXT affinity; '250' is not"
        );

        // `where timestamp <= 0 or stop_seen = 'zzz'`: the OR falls through to
        // eval_expr_ctx and must still coerce with the scan row's affinity.
        let or_plan = Plan::Filter {
            input: Box::new(Plan::Scan("events".to_string())),
            predicate: bin(
                bin(col(1), BinOp::Le, lit(Value::Int(0))),
                BinOp::Or,
                bin(col(2), BinOp::Eq, lit(t("zzz"))),
            ),
        };
        assert_eq!(execute(&or_plan, &tables).unwrap().len(), 2);

        // A streaming aggregate key expression over the scan row keeps it too.
        let grouped = Plan::AggregateRows {
            input: Box::new(Plan::Scan("events".to_string())),
            group_by: vec![bin(col(1), BinOp::Le, lit(Value::Int(0)))],
            aggregates: vec![AggArg {
                func: "count".to_string(),
                arg: None,
            }],
        };
        assert_eq!(
            execute(&grouped, &tables).unwrap(),
            vec![
                vec![Value::Int(0), Value::Int(1)],
                vec![Value::Int(1), Value::Int(2)],
            ],
            "the streaming key coerces with the scan row's TEXT affinity"
        );

        // Derived rows keep the strict guard: an aggregate output row as wide
        // as the scanned table must not borrow its column affinity by position.
        let having = Plan::Filter {
            input: Box::new(Plan::AggregateRows {
                input: Box::new(Plan::Scan("events".to_string())),
                group_by: vec![col(1)],
                aggregates: vec![
                    AggArg {
                        func: "count".to_string(),
                        arg: None,
                    },
                    AggArg {
                        func: "count".to_string(),
                        arg: None,
                    },
                ],
            }),
            predicate: bin(col(0), BinOp::Le, lit(Value::Int(0))),
        };
        assert_eq!(
            execute(&having, &tables).unwrap().len(),
            0,
            "HAVING over aggregate output applies no base-table affinity"
        );
    }

    #[test]
    fn topn_expression_order_by_uses_heap_without_full_sort() {
        // job 00001254: `select hash from hangs order by cast(timestamp as
        // integer) desc limit 1` compiles to Limit -> Project -> Sort ->
        // Project(scan, [base columns..., cast]); the streaming top-N heap
        // evaluates the sort expression per row instead of projecting and
        // sorting every row.
        let mut tbl = Table::new(
            "hangs",
            &["id", "hash", "timestamp"],
            vec![
                vec![Value::Int(1), t("h1"), t("250")],
                vec![Value::Int(2), t("h2"), t("1000")],
                vec![Value::Int(3), t("h3"), t("-5")],
                vec![Value::Int(4), t("h4"), Value::Null],
                vec![Value::Int(5), t("h5"), t("999")],
            ],
        )
        .unwrap();
        tbl.set_column_affinities(vec![Affinity::Integer, Affinity::Text, Affinity::Text]);
        let tables = vec![tbl];
        let cast_ts = Expr::Cast(Box::new(col(2)), "integer".to_string());
        let sorted = Plan::Sort {
            input: Box::new(Plan::Project {
                input: Box::new(Plan::Scan("hangs".to_string())),
                exprs: vec![col(0), col(1), col(2), cast_ts],
            }),
            keys: vec![(3, true)],
        };
        // select hash ... order by cast(timestamp as integer) desc limit 1
        let select_hash = Plan::Limit {
            input: Box::new(Plan::Project {
                input: Box::new(sorted.clone()),
                exprs: vec![col(1)],
            }),
            count: 1,
            offset: 0,
        };
        assert_eq!(execute(&select_hash, &tables).unwrap(), vec![vec![t("h2")]]);
        // LIMIT 1 OFFSET 1: the second-highest cast is 999 (h5), and the
        // NULL timestamp sorts last under DESC just like SQLite.
        let second = Plan::Limit {
            input: Box::new(Plan::Project {
                input: Box::new(sorted),
                exprs: vec![col(1)],
            }),
            count: 1,
            offset: 1,
        };
        assert_eq!(execute(&second, &tables).unwrap(), vec![vec![t("h5")]]);
    }

    #[test]
    fn distinct_over_a_projected_filter_streams_borrowed_rows() {
        // job 00001281: `select distinct app from apps where app is not null
        // and app != '' order by app` streams the unique projected rows straight
        // from the borrowed rows (AggregateRows with no aggregates over
        // Project(Filter(Scan))) instead of materialising every projected row;
        // NULL and '' are dropped by the filter, duplicates collapse, output
        // is key-sorted.
        let mut tbl = Table::new(
            "apps",
            &["app", "n", "body"],
            vec![
                vec![t("b"), Value::Int(1), t("x")],
                vec![t("a"), Value::Int(2), Value::Int(0)],
                vec![t("b"), Value::Int(3), t("")],
                vec![Value::Null, Value::Int(4), t("z")],
                vec![t("a"), Value::Int(5), Value::Null],
                vec![t(""), Value::Int(6), t("w")],
            ],
        )
        .unwrap();
        tbl.set_column_affinities(vec![Affinity::Text, Affinity::Integer, Affinity::Text]);
        let tables = vec![tbl];

        let filtered = Plan::AggregateRows {
            input: Box::new(Plan::Project {
                input: Box::new(Plan::Filter {
                    input: Box::new(Plan::Scan("apps".to_string())),
                    predicate: Expr::Binary(
                        Box::new(Expr::Not(Box::new(Expr::IsNull(Box::new(col(0)))))),
                        BinOp::And,
                        Box::new(Expr::Binary(
                            Box::new(col(0)),
                            BinOp::Ne,
                            Box::new(Expr::Literal(t(""))),
                        )),
                    ),
                }),
                exprs: vec![col(0)],
            }),
            group_by: vec![col(0)],
            aggregates: vec![],
        };
        let sorted = Plan::Sort {
            input: Box::new(filtered),
            keys: vec![(0, false)],
        };
        assert_eq!(
            execute(&sorted, &tables).unwrap(),
            vec![vec![t("a")], vec![t("b")]]
        );

        // DISTINCT over the raw projection keeps NULL as one distinct value,
        // first in SQLite's key order.
        let all = Plan::AggregateRows {
            input: Box::new(Plan::Project {
                input: Box::new(Plan::Scan("apps".to_string())),
                exprs: vec![col(0)],
            }),
            group_by: vec![col(0)],
            aggregates: vec![],
        };
        assert_eq!(
            execute(&all, &tables).unwrap(),
            vec![
                vec![Value::Null],
                vec![t("")],
                vec![t("a")],
                vec![t("b")],
            ]
        );
    }

    #[test]
    fn length_predicate_and_not_use_three_valued_logic_without_cloning() {
        // job 00001281: `length(body) > 0` compares the borrowed cell's SQLite
        // length without cloning the text, and a NOT over a NULL comparison
        // stays NULL (not TRUE), as SQLite's three-valued logic requires.
        let tbl = Table::new(
            "notes",
            &["id", "body"],
            vec![
                vec![Value::Int(1), t("abc")],
                vec![Value::Int(2), t("")],
                vec![Value::Int(3), Value::Null],
                vec![Value::Int(4), Value::Blob(vec![1, 2, 3, 4])],
            ],
        )
        .unwrap();
        let tables = vec![tbl];

        let length_gt_zero = Plan::Filter {
            input: Box::new(Plan::Scan("notes".to_string())),
            predicate: Expr::Binary(
                Box::new(Expr::Func("length".to_string(), vec![col(1)])),
                BinOp::Gt,
                Box::new(Expr::Literal(Value::Int(0))),
            ),
        };
        assert_eq!(
            execute(&length_gt_zero, &tables).unwrap(),
            vec![
                vec![Value::Int(1), t("abc")],
                vec![Value::Int(4), Value::Blob(vec![1, 2, 3, 4])],
            ]
        );

        let not_length = Plan::Filter {
            input: Box::new(Plan::Scan("notes".to_string())),
            predicate: Expr::Not(Box::new(Expr::Binary(
                Box::new(Expr::Func("length".to_string(), vec![col(1)])),
                BinOp::Gt,
                Box::new(Expr::Literal(Value::Int(0))),
            ))),
        };
        // Only the empty text: row 3's NULL length is NULL, and NOT NULL is
        // NULL (not a match).
        assert_eq!(
            execute(&not_length, &tables).unwrap(),
            vec![vec![Value::Int(2), t("")]]
        );

        // NOT over a NULL column comparison also stays NULL: `not (body = '')`
        // matches nothing for the NULL body row.
        let not_eq = Plan::Filter {
            input: Box::new(Plan::Scan("notes".to_string())),
            predicate: Expr::Not(Box::new(Expr::Binary(
                Box::new(col(1)),
                BinOp::Eq,
                Box::new(Expr::Literal(t(""))),
            ))),
        };
        assert_eq!(
            execute(&not_eq, &tables).unwrap(),
            vec![
                vec![Value::Int(1), t("abc")],
                vec![Value::Int(4), Value::Blob(vec![1, 2, 3, 4])],
            ]
        );
    }

    #[test]
    fn count_distinct_streams_a_hash_set_and_in_list_seeks() {
        // job 00001249: count(distinct expr) accumulates canonical values in a
        // per-group hash set (not a Vec of every value), and an IN-list (OR of
        // equalities on one column) seeks candidates from the column index.
        let mut tbl = Table::new(
            "apps",
            &["id", "app", "n"],
            vec![
                vec![Value::Int(1), t("a"), Value::Int(1)],
                vec![Value::Int(2), t("b"), Value::Int(1)],
                vec![Value::Int(3), t("a"), Value::Int(2)],
                vec![Value::Int(4), Value::Null, Value::Int(1)],
                vec![Value::Int(5), t("c"), Value::Int(2)],
                vec![Value::Int(6), t("b"), Value::Real(1.0)],
            ],
        )
        .unwrap();
        tbl.set_column_affinities(vec![Affinity::Integer, Affinity::Text, Affinity::Integer]);
        let tables = vec![tbl];

        // Whole-table count(distinct app): a, b, c = 3 (NULL excluded).
        let all = Plan::AggregateRows {
            input: Box::new(Plan::Scan("apps".to_string())),
            group_by: vec![],
            aggregates: vec![AggArg {
                func: "count_distinct".to_string(),
                arg: Some(col(1)),
            }],
        };
        assert_eq!(execute(&all, &tables).unwrap(), vec![vec![Value::Int(3)]]);

        // Grouped count(distinct app) per n: n=1 -> a,b (2), n=2 -> a,c (2);
        // the integer 1 and real 1.0 group keys unify like SQLite.
        let grouped = Plan::AggregateRows {
            input: Box::new(Plan::Scan("apps".to_string())),
            group_by: vec![col(2)],
            aggregates: vec![AggArg {
                func: "count_distinct".to_string(),
                arg: Some(col(1)),
            }],
        };
        assert_eq!(
            execute(&grouped, &tables).unwrap(),
            vec![
                vec![Value::Int(1), Value::Int(2)],
                vec![Value::Int(2), Value::Int(2)],
            ]
        );

        // IN-list predicate (OR of equalities on app): seeks the union of the
        // equality subsets, then count(distinct app) = 2 (a, c).
        let in_list = Plan::AggregateRows {
            input: Box::new(Plan::Filter {
                input: Box::new(Plan::Scan("apps".to_string())),
                predicate: Expr::Binary(
                    Box::new(bin(col(1), BinOp::Eq, lit(t("a")))),
                    BinOp::Or,
                    Box::new(Expr::Binary(
                        Box::new(bin(col(1), BinOp::Eq, lit(t("c")))),
                        BinOp::Or,
                        Box::new(bin(col(1), BinOp::Eq, lit(t("z")))),
                    )),
                ),
            }),
            group_by: vec![],
            aggregates: vec![
                AggArg {
                    func: "count".to_string(),
                    arg: None,
                },
                AggArg {
                    func: "count_distinct".to_string(),
                    arg: Some(col(1)),
                },
            ],
        };
        assert_eq!(
            execute(&in_list, &tables).unwrap(),
            vec![vec![Value::Int(3), Value::Int(2)]],
            "IN-list seek: 3 matching rows (a, a, c), 2 distinct apps"
        );
        // The IN-list filter alone returns rows 1, 3 and 5 in row order.
        let filtered = Plan::Filter {
            input: Box::new(Plan::Scan("apps".to_string())),
            predicate: Expr::Binary(
                Box::new(bin(col(1), BinOp::Eq, lit(t("a")))),
                BinOp::Or,
                Box::new(bin(col(1), BinOp::Eq, lit(t("c")))),
            ),
        };
        let ids: Vec<Value> = execute(&filtered, &tables)
            .unwrap()
            .into_iter()
            .map(|row| row[0].clone())
            .collect();
        assert_eq!(ids, vec![Value::Int(1), Value::Int(3), Value::Int(5)]);
    }

    #[test]
    fn scan_predicate_affinity_survives_extra_loaded_tables() {
        // The executor can be handed more loaded tables than a scan row spans
        // (the bench passes every loaded table). A single-table scan row keeps
        // its declared TEXT affinity, so `timestamp <= 0` coerces the literal
        // to '0' like SQLite instead of comparing text against an integer.
        let mut tbl = Table::new(
            "events",
            &["id", "timestamp", "stop_seen"],
            vec![
                vec![Value::Int(1), t("-137921505368"), t("yes")],
                vec![Value::Int(2), t("0"), Value::Null],
                vec![Value::Int(3), t("250"), Value::Null],
            ],
        )
        .unwrap();
        tbl.set_column_affinities(vec![Affinity::Integer, Affinity::Text, Affinity::Text]);
        let extra =
            Table::new("other", &["a", "b"], vec![vec![Value::Int(1), t("x")]]).unwrap();
        let tables = vec![extra, tbl];

        let le_zero = Plan::Filter {
            input: Box::new(Plan::Scan("events".to_string())),
            predicate: bin(col(1), BinOp::Le, lit(Value::Int(0))),
        };
        let rows = execute(&le_zero, &tables).unwrap();
        assert_eq!(rows.len(), 2, "'-137...' and '0' are both <= '0'");

        let null_and_le = Plan::Filter {
            input: Box::new(Plan::Scan("events".to_string())),
            predicate: bin(
                Expr::IsNull(Box::new(col(2))),
                BinOp::And,
                bin(col(1), BinOp::Le, lit(Value::Int(0))),
            ),
        };
        let rows = execute(&null_and_le, &tables).unwrap();
        assert_eq!(rows.len(), 1);
        assert_eq!(rows[0][0], Value::Int(2));

        let count_le_zero = Plan::AggregateRows {
            input: Box::new(le_zero),
            group_by: vec![],
            aggregates: vec![AggArg {
                func: "count".to_string(),
                arg: None,
            }],
        };
        assert_eq!(
            execute(&count_le_zero, &tables).unwrap(),
            vec![vec![Value::Int(2)]]
        );
    }

    #[test]
    fn sort_desc_limit_offset_and_like() {
        let plan = Plan::Limit {
            input: Box::new(Plan::Sort {
                input: Box::new(Plan::Scan("users".to_string())),
                keys: vec![(2, true)],
            }),
            count: 2,
            offset: 1,
        };
        let rows = execute(&plan, &[users()]).unwrap();
        // Ages desc: 52(cy), 34(amy), 17(bo), NULL(di) — offset 1 take 2.
        assert_eq!(rows[0][1], t("amy"));
        assert_eq!(rows[1][1], t("bo"));

        let like_plan = Plan::Filter {
            input: Box::new(Plan::Scan("users".to_string())),
            predicate: bin(col(1), BinOp::Like, lit(t("a%"))),
        };
        let rows = execute(&like_plan, &[users()]).unwrap();
        assert_eq!(rows.len(), 1);
        assert_eq!(rows[0][1], t("amy"));
    }

    #[test]
    fn join_key_ref_matches_join_key_equality() {
        let cases = [
            Value::Int(1),
            Value::Real(1.0),
            Value::Real(1.5),
            Value::Int(2),
            Value::Text("x".to_string()),
            Value::Text("y".to_string()),
            Value::Blob(vec![1, 2]),
            Value::Null,
        ];
        for (i, a) in cases.iter().enumerate() {
            for (j, b) in cases.iter().enumerate() {
                let by_ref = match (JoinKeyRef::of(a), JoinKeyRef::of(b)) {
                    (None, None) => true,
                    (Some(x), Some(y)) => x == y,
                    _ => false,
                };
                let by_key = match (JoinKeyRef::of(a), JoinKeyRef::of(b)) {
                    (None, None) => true,
                    (Some(_), Some(_)) => join_key(a) == join_key(b),
                    _ => false,
                };
                assert_eq!(by_ref, by_key, "case {i} vs {j}");
            }
        }
        // Integral REAL and INTEGER unify, and hash alike.
        let int = JoinKeyRef::of(&Value::Int(1)).unwrap();
        let real = JoinKeyRef::of(&Value::Real(1.0)).unwrap();
        assert_eq!(int, real);
        use std::hash::{Hash, Hasher};
        let hash = |key: &JoinKeyRef<'_>| {
            let mut hasher = std::collections::hash_map::DefaultHasher::new();
            key.hash(&mut hasher);
            hasher.finish()
        };
        assert_eq!(hash(&int), hash(&real));
    }

    #[test]
    fn cast_and_unknown_errors() {
        let plan = Plan::Project {
            input: Box::new(Plan::Scan("users".to_string())),
            exprs: vec![Expr::Cast(Box::new(col(2)), "TEXT".to_string())],
        };
        let rows = execute(&plan, &[users()]).unwrap();
        assert_eq!(rows[0][0], t("34"));
        assert_eq!(rows[3][0], Value::Null);

        let missing = Plan::Scan("nope".to_string());
        assert_eq!(
            execute(&missing, &[users()]).unwrap_err().code(),
            "EXEC_UNKNOWN_TABLE"
        );
        let bad_col = Plan::Project {
            input: Box::new(Plan::Scan("users".to_string())),
            exprs: vec![col(9)],
        };
        assert_eq!(
            execute(&bad_col, &[users()]).unwrap_err().code(),
            "EXEC_COLUMN_OUT_OF_RANGE"
        );
        assert!(Table::new("bad", &["a", "b"], vec![vec![Value::Int(1)]]).is_err());
    }
}
