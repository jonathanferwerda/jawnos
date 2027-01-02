//! jawnql-planner: catalog, DDL, index selection and the typed logical plan.
//!
//! Slice 0d modular-workspace skeleton (docs/jawnql.md decisions 16 and 23).
//! The planner works on the typed query IR shared with the SQL front-end; the
//! real execution/storage integration lands with the query-core slice. This
//! crate fixes the boundary and the dep-free plan/expr/catalog vocabulary plus
//! small builders, depending only on [`jawnql_types`].

/// Package/crate name for per-crate `-p` test selection and build_jawnql.pl.
pub const CRATE_NAME: &str = "jawnql-planner";

/// Crate version from the package manifest.
pub const VERSION: &str = env!("CARGO_PKG_VERSION");

use jawnql_types::Value;

pub mod catalog;
pub mod lowering;
pub mod path_index;

// ---------------------------------------------------------------------------
// Typed logical query IR (query-core foundation, slice 703 / part 1).
//
// Decision 23: the typed logical plan tree is the only thing storage, planner
// and executor see; the SQL subset and DataQuery lower to this same IR, direct
// CRUD bypasses SQL, and JDoc/FTS/Guide/jawncode are native IR operators. This
// module is data + constructors plus SQL AST lowering; no execution or storage.
// ---------------------------------------------------------------------------

/// Binary operator in a scalar expression.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum BinOp {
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
    And,
    Or,
    Like,
    Glob,
    Regexp,
}

/// Unary operator in a scalar expression.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum UnOp {
    Not,
    Neg,
    BitNot,
    IsNull,
    IsNotNull,
}

/// Aggregate kind for an Aggregate expression / plan node.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum AggKind {
    Count,
    Sum,
    Avg,
    Min,
    Max,
    /// `group_concat(expr)` (comma separator).
    GroupConcat,
    /// `count(DISTINCT expr)`.
    CountDistinct,
}

/// Native search operator family (FTS/BM25 or vector).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum SearchKind {
    Fts,
    Vector,
}

/// Join kind for the Join plan node.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum JoinKind {
    Inner,
    Left,
    Cross,
}

/// Conflict resolution for an INSERT/UPDATE (`OR REPLACE` / `OR IGNORE` /
/// default ABORT), job 00001292. SQLite's FAIL and ROLLBACK actions are
/// refused at lowering: they undo the statement or transaction to a point the
/// storage write path does not track.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ConflictPolicy {
    /// Default: a constraint violation aborts the statement with an error.
    Abort,
    /// `OR REPLACE`: delete the rows that conflict on a UNIQUE/PRIMARY KEY
    /// constraint, then apply the row.
    Replace,
    /// `OR IGNORE`: skip the conflicting row and keep going.
    Ignore,
}

/// A scalar/row expression in the logical plan.
#[derive(Debug, Clone, PartialEq)]
pub enum Expr {
    Literal(Value),
    /// A bound parameter (`?`/`?NNN`/`:name`/`@name`/`$name`) kept by its
    /// SQL spelling and resolved against the caller's bindings at execution.
    Param(String),
    /// Uncorrelated `EXISTS (SELECT ...)`.
    Exists { plan: Box<Plan> },
    /// Uncorrelated `expr [NOT] IN (SELECT ...)`.
    InSubquery {
        expr: Box<Expr>,
        plan: Box<Plan>,
        negated: bool,
    },
    /// Uncorrelated `(SELECT ...)` scalar subquery.
    ScalarSubquery(Box<Plan>),
    /// Reference to an enclosing query's column (correlated subquery); the
    /// name keeps its SQL qualifier and the executor compiler resolves it
    /// against the outer scope.
    OuterColumn(String),
    /// Row-valued `(a, b) [NOT] IN (SELECT ...)`.
    RowInSubquery {
        exprs: Vec<Expr>,
        plan: Box<Plan>,
        negated: bool,
    },
    Column(String),
    /// A `*` result-column placeholder in a mixed SELECT list
    /// (`rowid as _rowid, *`). The executor compiler expands it in place to
    /// the input layout's declared columns, so lowering needs no catalog
    /// column list.
    Wildcard,
    /// `doc -> 'a.b'` JSON/JDoc path extraction (native operator, decisions 22/23).
    PathExtract { doc: Box<Expr>, path: String },
    Binary { op: BinOp, left: Box<Expr>, right: Box<Expr> },
    Unary { op: UnOp, expr: Box<Expr> },
    Aggregate { kind: AggKind, expr: Box<Expr> },
    /// FTS/BM25 or vector search native operator (slice 5 / 11).
    Search {
        kind: SearchKind,
        query: String,
        /// The table/alias named on the left of `MATCH` (when lowered from SQL).
        table: Option<String>,
    },
    Case {
        when: Box<Expr>,
        then: Box<Expr>,
        otherwise: Box<Expr>,
    },
    Cast {
        expr: Box<Expr>,
        type_name: String,
    },
    /// `expr COLLATE name` (job 00001283). BINARY stays implicit; NOCASE is
    /// kept so the executor folds text ASCII case-insensitively for the
    /// comparison or ORDER BY key that wraps it.
    Collate {
        expr: Box<Expr>,
        collation: String,
    },
    Function {
        name: String,
        args: Vec<Expr>,
        distinct: bool,
    },
    /// Window function over a partitioned, optionally ordered input
    /// (job 00001286): `row_number()` and `count(*) OVER (...)` are the
    /// executable subset; other window functions are refused by name.
    Window {
        name: String,
        /// True for `count(*)` (the star argument), false otherwise.
        star: bool,
        partition_by: Vec<Expr>,
        order_by: Vec<OrderKey>,
    },
}

/// One sort key in an ORDER BY.
#[derive(Debug, Clone, PartialEq)]
pub struct OrderKey {
    pub expr: Expr,
    pub desc: bool,
}

/// Compound SELECT operator.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum CompoundOp {
    Union,
    UnionAll,
    Intersect,
    Except,
}

/// Logical query plan node. Recursive via `Box<Plan>`; this is the IR only.
#[derive(Debug, Clone, PartialEq)]
pub enum Plan {
    Scan {
        table: String,
        columns: Vec<String>,
    },
    /// Compound SELECT (`left UNION [ALL] right`, INTERSECT, EXCEPT).
    Compound {
        op: CompoundOp,
        left: Box<Plan>,
        right: Box<Plan>,
    },
    IndexLookup {
        table: String,
        index: String,
        keys: Vec<Value>,
        lower: Option<Value>,
        lower_inclusive: bool,
        upper: Option<Value>,
        upper_inclusive: bool,
    },
    Filter {
        input: Box<Plan>,
        predicate: Expr,
    },
    Project {
        input: Box<Plan>,
        columns: Vec<Expr>,
    },
    PathExtract {
        input: Box<Plan>,
        path: String,
        alias: String,
    },
    Join {
        left: Box<Plan>,
        right: Box<Plan>,
        kind: JoinKind,
        on: Expr,
    },
    /// Correlated table-valued `json_each(value[, path])` lateral source:
    /// for each `input` row, expands the JSON value into one row per array
    /// element/object member with SQLite's `key`, `value`, `type`, `atom`,
    /// `id`, `parent`, `fullkey` and `path` columns.
    JsonEach {
        input: Box<Plan>,
        value: Expr,
        path: Option<Expr>,
        alias: String,
    },
    Aggregate {
        input: Box<Plan>,
        group_by: Vec<Expr>,
        aggs: Vec<Expr>,
    },
    /// `SELECT DISTINCT`: remove duplicate output rows.
    Distinct { input: Box<Plan> },
    Order {
        input: Box<Plan>,
        keys: Vec<OrderKey>,
    },
    Limit {
        input: Box<Plan>,
        /// Row cap; `u64::MAX` means no upper bound (SQLite `LIMIT -1`,
        /// job 00001282).
        limit: u64,
        offset: u64,
    },
    Search {
        input: Box<Plan>,
        kind: SearchKind,
        query: String,
    },
    /// Path-index lookup over a DOCUMENT column (slice 6b): equality keys for
    /// the matched leading paths, optional range bounds on the next path, and
    /// the index metadata flags. See [`path_index::lower_path_index`].
    PathIndexLookup {
        table: String,
        index: String,
        keys: Vec<Value>,
        lower: Option<Value>,
        lower_inclusive: bool,
        upper: Option<Value>,
        upper_inclusive: bool,
        multi_key: bool,
        unique: bool,
    },
    Insert {
        table: String,
        columns: Vec<String>,
        /// Where the inserted rows come from (job 00001295).
        source: InsertSource,
        /// `OR REPLACE` / `OR IGNORE` / default ABORT (job 00001292).
        conflict: ConflictPolicy,
        /// `RETURNING` output expressions over the table row, in order.
        returning: Vec<Expr>,
    },
    Update {
        table: String,
        assignments: Vec<(String, Expr)>,
        predicate: Option<Expr>,
        /// `OR REPLACE` / `OR IGNORE` / default ABORT (job 00001292).
        conflict: ConflictPolicy,
        /// `RETURNING` output expressions over the row, in order.
        returning: Vec<Expr>,
    },
    Delete {
        table: String,
        predicate: Option<Expr>,
        /// `RETURNING` output expressions over the deleted row, in order.
        returning: Vec<Expr>,
    },
    /// `WITH` non-recursive common table expressions. Each CTE is
    /// `(name, optional column aliases, plan)`; later CTEs may scan earlier ones
    /// and the body may scan any of them. Resolved by the executor compiler.
    With {
        ctes: Vec<(String, Option<Vec<String>>, Plan)>,
        body: Box<Plan>,
    },
    /// Constant result rows (the `sqlite_master` and `PRAGMA` shims).
    Values {
        columns: Vec<String>,
        rows: Vec<Vec<Value>>,
    },
    /// Standalone `VALUES (...), (...)` rows: like `Values`, but each cell is
    /// an expression evaluated per row (parameters, constants, scalar
    /// functions) with SQLite's `column1`, `column2`, ... output names.
    ValueRows {
        columns: Vec<String>,
        rows: Vec<Vec<Expr>>,
    },
    /// `PRAGMA table_info(...)` / `PRAGMA table_list` named metadata shim,
    /// resolved against the catalog by the executor compiler. Arguments keep
    /// their lowered expression shape so bound parameters and literals both
    /// work (table-valued `pragma_table_info(?)` uses the same node).
    Pragma {
        name: String,
        args: Vec<Expr>,
    },
}

/// Row source for an `INSERT` statement (job 00001295): literal `VALUES`
/// rows, a lowered `SELECT` query, or the single row of catalog defaults
/// from `INSERT ... DEFAULT VALUES`.
#[derive(Debug, Clone, PartialEq)]
pub enum InsertSource {
    /// Literal `VALUES (...), (...)` rows.
    Values(Vec<Vec<Expr>>),
    /// `INSERT ... SELECT`: rows produced by the lowered query plan.
    Select(Box<Plan>),
    /// `INSERT ... DEFAULT VALUES`: one row of the catalog's column defaults.
    DefaultValues,
}

/// A recorded view: its name, optional column aliases and the lowered plan of
/// its SELECT body.
#[derive(Debug, Clone, PartialEq)]
pub struct ViewDef {
    pub name: String,
    pub temporary: bool,
    pub columns: Vec<String>,
    /// Output column names derived from the view's SELECT list (an explicit
    /// alias, or the plain column name); empty when the SELECT has a wildcard
    /// so the compiled query layout names the view's columns instead
    /// (job 00001334).
    pub output_names: Vec<Option<String>>,
    pub plan: Plan,
}

/// Catalog column definition (DDL metadata).
#[derive(Debug, Clone, PartialEq)]
pub struct ColumnDef {
    pub name: String,
    pub ty: String,
    pub nullable: bool,
}

/// Catalog table definition.
#[derive(Debug, Clone, PartialEq)]
pub struct TableDef {
    pub name: String,
    pub columns: Vec<ColumnDef>,
}

/// Table-level DDL options recorded from CREATE TABLE.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub struct TableOptions {
    pub temporary: bool,
    pub without_rowid: bool,
    pub strict: bool,
}

/// A foreign-key REFERENCES clause recorded from DDL metadata.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ForeignKeyRefDef {
    pub table: String,
    pub columns: Vec<String>,
    pub on_delete: Option<String>,
    pub on_update: Option<String>,
}

/// A generated column (GENERATED ALWAYS AS ... [STORED]) recorded as text.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct GeneratedColumn {
    pub expr: String,
    pub stored: bool,
}

/// Column constraints recorded beyond NOT NULL/NULL (DDL metadata).
/// `default`, `check` and `generated` keep their SQL text until the
/// constant-expression evaluator and data-definition engine consume them.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct ColumnConstraintMeta {
    pub primary_key: bool,
    pub primary_key_desc: bool,
    pub autoincrement: bool,
    pub unique: bool,
    pub default: Option<String>,
    pub collate: Option<String>,
    pub check: Option<String>,
    pub references: Option<ForeignKeyRefDef>,
    pub generated: Option<GeneratedColumn>,
}

impl ColumnConstraintMeta {
    /// True when no constraint beyond NOT NULL/NULL was recorded.
    pub fn is_default(&self) -> bool {
        *self == ColumnConstraintMeta::default()
    }
}

/// One key of a table-level PRIMARY KEY/UNIQUE constraint.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct IndexedKeyDef {
    pub column: String,
    pub collate: Option<String>,
    pub descending: bool,
}

/// A table-level constraint recorded from CREATE TABLE.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum TableConstraintDef {
    PrimaryKey(Vec<IndexedKeyDef>),
    Unique(Vec<IndexedKeyDef>),
    Check(String),
    ForeignKey {
        columns: Vec<String>,
        references: ForeignKeyRefDef,
    },
    Named {
        name: String,
        inner: Box<TableConstraintDef>,
    },
}

/// DDL metadata stored beside a [`TableDef`]'s columns.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct TableSchema {
    pub options: TableOptions,
    pub constraints: Vec<TableConstraintDef>,
}

/// Index family for catalog metadata.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum IndexKind {
    BTree,
    Unique,
    Partial,
    Expression,
    FullText,
    Vector,
}

/// Catalog index definition; `predicate` is the partial-index WHERE (text for now).
/// `descending` and `collations` are parallel to `columns` (one entry per key,
/// `None` collation = the default binary collation).
#[derive(Debug, Clone, PartialEq)]
pub struct IndexDef {
    pub name: String,
    pub table: String,
    pub columns: Vec<String>,
    pub descending: Vec<bool>,
    pub collations: Vec<Option<String>>,
    pub kind: IndexKind,
    pub predicate: Option<String>,
}

impl Expr {
    pub fn col(name: &str) -> Expr {
        Expr::Column(name.to_string())
    }

    pub fn lit(v: impl Into<Value>) -> Expr {
        Expr::Literal(v.into())
    }

    pub fn path(doc: Expr, p: &str) -> Expr {
        Expr::PathExtract {
            doc: Box::new(doc),
            path: p.to_string(),
        }
    }

    pub fn eq(l: Expr, r: Expr) -> Expr {
        Expr::Binary {
            op: BinOp::Eq,
            left: Box::new(l),
            right: Box::new(r),
        }
    }
}

impl Plan {
    pub fn scan(table: &str) -> Plan {
        Plan::Scan {
            table: table.to_string(),
            columns: Vec::new(),
        }
    }

    pub fn filter(self, predicate: Expr) -> Plan {
        Plan::Filter {
            input: Box::new(self),
            predicate,
        }
    }

    pub fn project(self, columns: Vec<Expr>) -> Plan {
        Plan::Project {
            input: Box::new(self),
            columns,
        }
    }

    pub fn order(self, keys: Vec<OrderKey>) -> Plan {
        Plan::Order {
            input: Box::new(self),
            keys,
        }
    }

    pub fn limit(self, n: u64) -> Plan {
        Plan::Limit {
            input: Box::new(self),
            limit: n,
            offset: 0,
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn crate_id_and_version_are_set() {
        assert_eq!(CRATE_NAME, "jawnql-planner");
        assert!(!VERSION.is_empty());
    }

    #[test]
    fn shares_types_vocabulary() {
        assert_eq!(jawnql_types::CRATE_NAME, "jawnql-types");
    }
}

#[cfg(test)]
mod ir_tests {
    use super::*;
    use jawnql_types::Value;

    #[test]
    fn select_scan_filter_order_limit_builds_nested_plan() {
        let pred = Expr::eq(Expr::col("active"), Expr::lit(Value::Bool(true)));
        let plan = Plan::scan("appointments")
            .filter(pred)
            .order(vec![OrderKey {
                expr: Expr::col("id"),
                desc: true,
            }])
            .limit(20);

        // Limit -> Order -> Filter -> Scan nesting.
        let limit = match &plan {
            Plan::Limit { input, limit, offset } => {
                assert_eq!(*limit, 20);
                assert_eq!(*offset, 0);
                input
            }
            other => panic!("expected Limit, got {other:?}"),
        };
        let order = &**limit;
        let order_in = match order {
            Plan::Order { input, keys } => {
                assert_eq!(keys.len(), 1);
                assert!(keys[0].desc);
                input
            }
            other => panic!("expected Order, got {other:?}"),
        };
        let filter = &**order_in;
        let scan_in = match filter {
            Plan::Filter { input, predicate } => {
                assert!(matches!(
                    predicate,
                    Expr::Binary { op: BinOp::Eq, .. }
                ));
                input
            }
            other => panic!("expected Filter, got {other:?}"),
        };
        match &**scan_in {
            Plan::Scan { table, .. } => assert_eq!(table.as_str(), "appointments"),
            other => panic!("expected Scan, got {other:?}"),
        }
    }

    #[test]
    fn insert_path_extract_and_search_variants() {
        let ins = Plan::Insert {
            table: "t".to_string(),
            columns: vec!["a".to_string()],
            source: InsertSource::Values(vec![vec![Expr::Literal(Value::Int(1))]]),
            conflict: ConflictPolicy::Abort,
            returning: Vec::new(),
        };
        match ins {
            Plan::Insert { table, source: InsertSource::Values(rows), .. } => {
                assert_eq!(table, "t");
                assert_eq!(rows.len(), 1);
            }
            other => panic!("expected Insert, got {other:?}"),
        }

        let pe = Expr::path(Expr::col("doc"), "a.b");
        assert!(matches!(pe, Expr::PathExtract { path, .. } if path == "a.b"));

        let search = Plan::Search {
            input: Box::new(Plan::scan("docs")),
            kind: SearchKind::Fts,
            query: "needle".to_string(),
        };
        assert!(matches!(
            search,
            Plan::Search { kind: SearchKind::Fts, query, .. } if query == "needle"
        ));
    }

    #[test]
    fn catalog_defs_hold_metadata() {
        let t = TableDef {
            name: "t".to_string(),
            columns: vec![ColumnDef {
                name: "id".to_string(),
                ty: "INTEGER".to_string(),
                nullable: false,
            }],
        };
        assert_eq!(t.columns[0].name, "id");
        assert!(!t.columns[0].nullable);

        let idx = IndexDef {
            name: "i".to_string(),
            table: "t".to_string(),
            columns: vec!["a".to_string(), "b".to_string()],
            descending: vec![false, true],
            collations: vec![None, Some("nocase".to_string())],
            kind: IndexKind::Unique,
            predicate: None,
        };
        assert_eq!(idx.kind, IndexKind::Unique);
        assert_eq!(idx.columns.len(), 2);
    }

    #[test]
    fn object_literal_round_trips_through_expr() {
        let v = Value::object_from(vec![("k".to_string(), Value::Int(5))]);
        let e = Expr::lit(v);
        match e {
            Expr::Literal(Value::Object(o)) => {
                assert_eq!(o[0].0, "k");
                assert_eq!(o[0].1.as_i64(), Some(5));
            }
            other => panic!("expected object literal, got {other:?}"),
        }
    }
}
