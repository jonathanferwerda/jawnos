//! Path-index metadata, matching and lowering for native DOCUMENT/JDoc values
//! (docs/jawnql.md decision 22, docs/jawnql-format.md section 12.5/12.7, slice
//! 6b seam 1 in job 00000719).
//!
//! A path index stores the typed keys of one or more JDoc paths of a DOCUMENT
//! column (`doc -> '$.a.b'`, `json_extract(doc, '$.a')`) as ordinary B-tree
//! entries. This module is the planner half:
//!
//! * [`PathIndexSpec`] is the catalog metadata of one path index: the document
//!   column, the ordered paths (single or compound), `multi_key` (one entry
//!   per element of an array path, `json_each` semantics), `unique` and an
//!   optional partial-index condition;
//! * [`extract_path_predicate`] pulls `doc -> path <op> literal` comparisons
//!   (either operand order) out of an expression and [`match_path_index`]
//!   chooses the best matching index by equality prefix, a range bound on the
//!   next path, partial-condition implication and multi-key expansion;
//! * [`lower_path_index`] turns a predicate into a [`Plan::PathIndexLookup`]
//!   (wrapped in a residual `Filter` for the conjuncts the index does not
//!   cover); [`match_order_index`] and [`match_group_index`] match ORDER BY /
//!   GROUP BY path prefixes onto the same indexes;
//! * [`PathIndexSpec::entries`] extracts the typed key entries for one
//!   document (`jawnql_types::Value::doc_index_entries`), the keys the
//!   storage/writer encodes with `jawnql_codec::jdoc_ops::encode_index_key`.
//!
//! The module is additive and depends only on `jawnql_types`; it does not
//! change the existing catalog structs, so existing callers stay compatible.

use jawnql_types::{parse_path, Value};

use crate::{BinOp, Expr, IndexDef, IndexKind, OrderKey, Plan, Plan as Ir};

// ---------------------------------------------------------------------------
// Metadata
// ---------------------------------------------------------------------------

/// The condition under which a partial path index contains a row.
#[derive(Debug, Clone, PartialEq)]
pub enum PartialCondition {
    /// The path exists and is not null (`json_extract(doc, path) IS NOT NULL`).
    Exists { column: String, path: String },
    /// The path equals a specific value (SQLite equality semantics).
    Eq {
        column: String,
        path: String,
        value: Value,
    },
}

/// Catalog metadata of a path-expression index over a DOCUMENT column.
#[derive(Debug, Clone, PartialEq)]
pub struct PathIndexSpec {
    pub name: String,
    pub table: String,
    /// The DOCUMENT column whose paths are indexed.
    pub column: String,
    /// Indexed paths in key order: one path (single) or several (compound).
    pub paths: Vec<String>,
    /// Array multi-key: one index entry per element of an array path
    /// (`json_each` semantics); a non-array value keeps one entry.
    pub multi_key: bool,
    /// Entries are unique for this index (a unique constraint on the key).
    pub unique: bool,
    /// Partial-index condition; the planner only uses the index when the
    /// query predicate implies it.
    pub partial: Option<PartialCondition>,
}

/// Why a [`PathIndexSpec`] is invalid.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum PathIndexError {
    EmptyName,
    EmptyTable,
    EmptyColumn,
    NoPaths,
    InvalidPath { path: String, message: String },
    EmptyPath,
}

impl std::fmt::Display for PathIndexError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            PathIndexError::EmptyName => write!(f, "path index name is empty"),
            PathIndexError::EmptyTable => write!(f, "path index table is empty"),
            PathIndexError::EmptyColumn => write!(f, "path index column is empty"),
            PathIndexError::NoPaths => write!(f, "path index has no paths"),
            PathIndexError::InvalidPath { path, message } => {
                write!(f, "invalid path index path {path:?}: {message}")
            }
            PathIndexError::EmptyPath => write!(f, "path index has an empty path"),
        }
    }
}

impl std::error::Error for PathIndexError {}

impl PathIndexSpec {
    /// A single-path index over `column -> path` on `table`.
    pub fn new(
        name: impl Into<String>,
        table: impl Into<String>,
        column: impl Into<String>,
        path: impl Into<String>,
    ) -> Self {
        Self {
            name: name.into(),
            table: table.into(),
            column: column.into(),
            paths: vec![path.into()],
            multi_key: false,
            unique: false,
            partial: None,
        }
    }

    /// A compound index over several paths, in key order.
    pub fn compound(
        name: impl Into<String>,
        table: impl Into<String>,
        column: impl Into<String>,
        paths: &[&str],
    ) -> Self {
        Self {
            name: name.into(),
            table: table.into(),
            column: column.into(),
            paths: paths.iter().map(|path| path.to_string()).collect(),
            multi_key: false,
            unique: false,
            partial: None,
        }
    }

    pub fn with_multi_key(mut self, multi_key: bool) -> Self {
        self.multi_key = multi_key;
        self
    }

    pub fn with_unique(mut self, unique: bool) -> Self {
        self.unique = unique;
        self
    }

    pub fn with_partial(mut self, partial: PartialCondition) -> Self {
        self.partial = Some(partial);
        self
    }

    /// Validate the metadata: names, at least one non-empty parseable path and
    /// a parseable partial condition path.
    pub fn validate(&self) -> Result<(), PathIndexError> {
        if self.name.is_empty() {
            return Err(PathIndexError::EmptyName);
        }
        if self.table.is_empty() {
            return Err(PathIndexError::EmptyTable);
        }
        if self.column.is_empty() {
            return Err(PathIndexError::EmptyColumn);
        }
        if self.paths.is_empty() {
            return Err(PathIndexError::NoPaths);
        }
        for path in &self.paths {
            if path.is_empty() {
                return Err(PathIndexError::EmptyPath);
            }
            parse_path(path).map_err(|err| PathIndexError::InvalidPath {
                path: path.clone(),
                message: err.to_string(),
            })?;
        }
        if let Some(partial) = &self.partial {
            let path = match partial {
                PartialCondition::Exists { path, .. } | PartialCondition::Eq { path, .. } => path,
            };
            if path.is_empty() {
                return Err(PathIndexError::EmptyPath);
            }
            parse_path(path).map_err(|err| PathIndexError::InvalidPath {
                path: path.clone(),
                message: err.to_string(),
            })?;
        }
        Ok(())
    }

    /// The catalog [`IndexKind`] for this path index: `Unique` for a unique
    /// path index, `Partial` for a partial one, `Expression` otherwise.
    pub fn index_kind(&self) -> IndexKind {
        if self.unique {
            IndexKind::Unique
        } else if self.partial.is_some() {
            IndexKind::Partial
        } else {
            IndexKind::Expression
        }
    }

    /// Render the path index as the existing catalog [`IndexDef`], so a catalog
    /// registry can list it alongside ordinary indexes: `columns` are
    /// `column->path` expressions and `predicate` is the partial condition in
    /// SQL-ish text (`json_extract(doc, '$.a') = ...`).
    pub fn to_index_def(&self) -> IndexDef {
        IndexDef {
            name: self.name.clone(),
            table: self.table.clone(),
            columns: self
                .paths
                .iter()
                .map(|path| format!("{}->{}", self.column, path))
                .collect(),
            descending: vec![false; self.paths.len()],
            collations: vec![None; self.paths.len()],
            kind: self.index_kind(),
            predicate: self.partial.as_ref().map(|partial| match partial {
                PartialCondition::Exists { column, path } => {
                    format!("json_extract({column}, '{path}') IS NOT NULL")
                }
                PartialCondition::Eq {
                    column,
                    path,
                    value,
                } => format!(
                    "json_extract({column}, '{path}') = {}",
                    render_literal(value)
                ),
            }),
        }
    }

    /// Extract the typed key entries this index would store for `document`
    /// (the value of the indexed DOCUMENT column): one entry per index key,
    /// each a `Vec<Value>` in path order. With `multi_key` each array-valued
    /// path expands to one entry per element, so an empty result means the
    /// document has no entry for this partial/multi-key index.
    pub fn entries(&self, document: &Value) -> Vec<Vec<Value>> {
        let paths: Vec<&str> = self.paths.iter().map(|path| path.as_str()).collect();
        document.doc_index_entries(&paths, self.multi_key)
    }
}

fn render_literal(value: &Value) -> String {
    match value {
        Value::Null => "NULL".to_string(),
        Value::Bool(true) => "1".to_string(),
        Value::Bool(false) => "0".to_string(),
        Value::Int(number) => number.to_string(),
        Value::Float(number) => format!("{number}"),
        Value::Decimal(decimal) => format!("{decimal:?}"),
        Value::Text(text) => format!("'{}'", text.replace('\'', "''")),
        Value::Bytes(bytes) => format!(
            "X'{}'",
            bytes.iter().map(|b| format!("{b:02x}")).collect::<String>()
        ),
        Value::Uuid(uuid) => format!("uuid{:02x?}", uuid),
        Value::Time(time) => time.to_string(),
        Value::Array(_) | Value::Object(_) => format!("{value:?}"),
    }
}

// ---------------------------------------------------------------------------
// Predicate extraction
// ---------------------------------------------------------------------------

/// A comparison operator a path predicate can carry (the ordered subset of
/// [`BinOp`] that an index lookup can use).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ComparisonOp {
    Eq,
    Lt,
    Le,
    Gt,
    Ge,
}

impl ComparisonOp {
    fn from_binop(op: BinOp) -> Option<Self> {
        match op {
            BinOp::Eq => Some(ComparisonOp::Eq),
            BinOp::Lt => Some(ComparisonOp::Lt),
            BinOp::Le => Some(ComparisonOp::Le),
            BinOp::Gt => Some(ComparisonOp::Gt),
            BinOp::Ge => Some(ComparisonOp::Ge),
            _ => None,
        }
    }

    /// Flip the operator for `literal <op> path` (the mirrored operand order).
    fn flip(self) -> Self {
        match self {
            ComparisonOp::Eq => ComparisonOp::Eq,
            ComparisonOp::Lt => ComparisonOp::Gt,
            ComparisonOp::Le => ComparisonOp::Ge,
            ComparisonOp::Gt => ComparisonOp::Lt,
            ComparisonOp::Ge => ComparisonOp::Le,
        }
    }

    fn is_equality(self) -> bool {
        matches!(self, ComparisonOp::Eq)
    }
}

/// One `document_column -> path <op> literal` comparison pulled out of a
/// predicate.
#[derive(Debug, Clone, PartialEq)]
pub struct PathPredicate {
    pub column: String,
    pub path: String,
    pub op: ComparisonOp,
    pub value: Value,
}

/// Pull a single path comparison out of an expression, accepting both
/// `doc -> path OP literal` and `literal OP doc -> path` (operator flipped).
/// The document side must be a plain [`Expr::Column`] (the DOCUMENT column).
pub fn extract_path_predicate(expr: &Expr) -> Option<PathPredicate> {
    let Expr::Binary { op, left, right } = expr else {
        return None;
    };
    let op = ComparisonOp::from_binop(*op)?;
    match (left.as_ref(), right.as_ref()) {
        (path_expr, Expr::Literal(value)) => {
            let (column, path) = path_column_and_path(path_expr)?;
            Some(PathPredicate {
                column,
                path,
                op,
                value: value.clone(),
            })
        }
        (Expr::Literal(value), path_expr) => {
            let (column, path) = path_column_and_path(path_expr)?;
            Some(PathPredicate {
                column,
                path,
                op: op.flip(),
                value: value.clone(),
            })
        }
        _ => None,
    }
}

fn path_column_and_path(expr: &Expr) -> Option<(String, String)> {
    let Expr::PathExtract { doc, path } = expr else {
        return None;
    };
    let Expr::Column(column) = doc.as_ref() else {
        return None;
    };
    Some((column.clone(), path.clone()))
}

/// The AND-ed conjuncts of an expression (`a AND b AND c` -> `[a, b, c]`).
pub fn conjuncts(expr: &Expr) -> Vec<&Expr> {
    let mut out = Vec::new();
    collect_conjuncts(expr, &mut out);
    out
}

fn collect_conjuncts<'a>(expr: &'a Expr, out: &mut Vec<&'a Expr>) {
    match expr {
        Expr::Binary {
            op: BinOp::And,
            left,
            right,
        } => {
            collect_conjuncts(left, out);
            collect_conjuncts(right, out);
        }
        other => out.push(other),
    }
}

fn combine_and(exprs: &[Expr]) -> Option<Expr> {
    let mut iter = exprs.iter().cloned();
    let first = iter.next()?;
    Some(iter.fold(first, |left, right| Expr::Binary {
        op: BinOp::And,
        left: Box::new(left),
        right: Box::new(right),
    }))
}

// ---------------------------------------------------------------------------
// Partial-condition implication
// ---------------------------------------------------------------------------

fn predicate_implies(partial: &PartialCondition, preds: &[&PathPredicate]) -> bool {
    match partial {
        PartialCondition::Exists { column, path } => preds
            .iter()
            .any(|pred| pred.column == *column && pred.path == *path),
        PartialCondition::Eq {
            column,
            path,
            value,
        } => preds.iter().any(|pred| {
            pred.column == *column
                && pred.path == *path
                && pred.op.is_equality()
                && pred.value == *value
        }),
    }
}

// ---------------------------------------------------------------------------
// Matching and lowering
// ---------------------------------------------------------------------------

/// One matched path index lookup: which index was chosen, the equality prefix
/// keys, an optional range on the next path, the metadata flags and the
/// residual predicate the index does not cover.
#[derive(Debug, Clone, PartialEq)]
pub struct PathIndexMatch {
    pub index: String,
    pub table: String,
    pub column: String,
    pub paths: Vec<String>,
    /// Equality key values for the matched leading paths, in index order.
    pub keys: Vec<Value>,
    /// Exclusive/inclusive lower bound on the first unmatched path.
    pub lower: Option<Value>,
    pub lower_inclusive: bool,
    /// Exclusive/inclusive upper bound on the first unmatched path.
    pub upper: Option<Value>,
    pub upper_inclusive: bool,
    /// Paths the lookup constrains (equality prefix plus a range path).
    pub matched_paths: Vec<String>,
    pub multi_key: bool,
    pub unique: bool,
    /// The conjuncts the index does not cover, AND-ed; `None` when the index
    /// covers the whole predicate.
    pub residual: Option<Expr>,
}

/// Find the best path index for `predicate` over `table`'s DOCUMENT `column`.
///
/// Candidate indexes must be valid, match `table`/`column`, and have a partial
/// condition implied by the query predicates. An index matches when the query
/// provides equality predicates for a non-empty leading prefix of its paths,
/// or a range predicate on its first path; when several match, the longest
/// equality prefix wins (the first index in catalog order on a tie). The
/// returned [`PathIndexMatch::residual`] keeps every conjunct the lookup does
/// not cover. Returns `None` when no index matches (the planner falls back to
/// a full scan).
pub fn match_path_index(
    predicate: &Expr,
    table: &str,
    column: &str,
    indexes: &[PathIndexSpec],
) -> Option<PathIndexMatch> {
    let predicates = conjuncts(predicate);
    let extracted: Vec<Option<PathPredicate>> = predicates
        .iter()
        .map(|expr| extract_path_predicate(expr))
        .collect();
    let all_preds: Vec<&PathPredicate> = extracted.iter().flatten().collect();
    let candidates: Vec<(usize, &PathPredicate)> = extracted
        .iter()
        .enumerate()
        .filter_map(|(i, pred)| {
            pred.as_ref()
                .filter(|pred| pred.column == column)
                .map(|pred| (i, pred))
        })
        .collect();

    let mut best: Option<PathIndexMatch> = None;
    for spec in indexes {
        if spec.table != table || spec.column != column {
            continue;
        }
        if spec.validate().is_err() {
            continue;
        }
        if let Some(partial) = &spec.partial {
            if !predicate_implies(partial, &all_preds) {
                continue;
            }
        }
        let Some(candidate) = match_candidate(spec, &candidates, &predicates, &extracted) else {
            continue;
        };
        let better = match &best {
            None => true,
            Some(current) => candidate.keys.len() > current.keys.len(),
        };
        if better {
            best = Some(candidate);
        }
    }
    best
}

fn match_candidate(
    spec: &PathIndexSpec,
    candidates: &[(usize, &PathPredicate)],
    _predicates: &[&Expr],
    extracted: &[Option<PathPredicate>],
) -> Option<PathIndexMatch> {
    let mut used = vec![false; extracted.len()];
    let mut keys: Vec<Value> = Vec::new();
    let mut matched_paths: Vec<String> = Vec::new();
    let mut lower: Option<Value> = None;
    let mut lower_inclusive = false;
    let mut upper: Option<Value> = None;
    let mut upper_inclusive = false;

    for path in &spec.paths {
        // Equality on this path first (prefix key).
        let equality = candidates
            .iter()
            .find(|(index, pred)| !used[*index] && pred.path == *path && pred.op.is_equality());
        if let Some((index, pred)) = equality {
            used[*index] = true;
            keys.push(pred.value.clone());
            matched_paths.push(path.clone());
            continue;
        }
        // Otherwise a range on the first uncovered path gives scan bounds.
        if keys.len() == matched_paths.len() {
            let range = candidates.iter().find(|(index, pred)| {
                !used[*index] && pred.path == *path && !pred.op.is_equality()
            });
            if let Some((index, pred)) = range {
                used[*index] = true;
                match pred.op {
                    ComparisonOp::Lt => {
                        upper = Some(pred.value.clone());
                        upper_inclusive = false;
                    }
                    ComparisonOp::Le => {
                        upper = Some(pred.value.clone());
                        upper_inclusive = true;
                    }
                    ComparisonOp::Gt => {
                        lower = Some(pred.value.clone());
                        lower_inclusive = false;
                    }
                    ComparisonOp::Ge => {
                        lower = Some(pred.value.clone());
                        lower_inclusive = true;
                    }
                    ComparisonOp::Eq => unreachable!("equality handled above"),
                }
                matched_paths.push(path.clone());
            }
        }
        // A compound index needs an equality prefix; after the first
        // non-equality path no later path can be a key.
        break;
    }

    if keys.is_empty() && lower.is_none() && upper.is_none() {
        return None;
    }

    let mut residual_exprs = Vec::new();
    for (i, expr) in _predicates.iter().enumerate() {
        if !used[i] {
            residual_exprs.push((*expr).clone());
        }
    }
    let residual = combine_and(&residual_exprs);

    Some(PathIndexMatch {
        index: spec.name.clone(),
        table: spec.table.clone(),
        column: spec.column.clone(),
        paths: spec.paths.clone(),
        keys,
        lower,
        lower_inclusive,
        upper,
        upper_inclusive,
        matched_paths,
        multi_key: spec.multi_key,
        unique: spec.unique,
        residual,
    })
}

/// Lower a predicate to a plan that uses a matching path index, or `None` when
/// no index matches (leaving a full scan / existing plan in place). The
/// lookup is wrapped in a residual `Filter` when the index only covers part of
/// the predicate.
pub fn lower_path_index(
    predicate: &Expr,
    table: &str,
    column: &str,
    indexes: &[PathIndexSpec],
) -> Option<Plan> {
    let matched = match_path_index(predicate, table, column, indexes)?;
    let lookup = Ir::PathIndexLookup {
        table: matched.table.clone(),
        index: matched.index.clone(),
        keys: matched.keys.clone(),
        lower: matched.lower.clone(),
        lower_inclusive: matched.lower_inclusive,
        upper: matched.upper.clone(),
        upper_inclusive: matched.upper_inclusive,
        multi_key: matched.multi_key,
        unique: matched.unique,
    };
    Some(match matched.residual {
        Some(residual) => Plan::Filter {
            input: Box::new(lookup),
            predicate: residual,
        },
        None => lookup,
    })
}

// ---------------------------------------------------------------------------
// ORDER BY / GROUP BY matching
// ---------------------------------------------------------------------------

/// An ORDER BY match: the index that provides the order and whether it is
/// scanned backward (all keys descending).
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct OrderIndexMatch {
    pub index: String,
    pub reverse: bool,
    pub matched_paths: Vec<String>,
}

/// Match an ORDER BY list of path expressions onto a path index: every order
/// key must be `column -> path`, all directions identical (ascending or
/// descending; descending scans the index backward), and the paths must be a
/// prefix of a non-multi-key, non-partial path index's paths. A partial or
/// multi-key index does not order the whole table and is skipped.
pub fn match_order_index(
    order: &[OrderKey],
    table: &str,
    column: &str,
    indexes: &[PathIndexSpec],
) -> Option<OrderIndexMatch> {
    if order.is_empty() {
        return None;
    }
    let mut order_paths = Vec::with_capacity(order.len());
    let first_desc = order[0].desc;
    for key in order {
        let Expr::PathExtract { doc, path } = &key.expr else {
            return None;
        };
        let Expr::Column(col) = doc.as_ref() else {
            return None;
        };
        if col != column || key.desc != first_desc {
            return None;
        }
        order_paths.push(path.clone());
    }
    for spec in indexes {
        if spec.table != table
            || spec.column != column
            || spec.multi_key
            || spec.partial.is_some()
            || spec.validate().is_err()
        {
            continue;
        }
        if order_paths.len() <= spec.paths.len()
            && spec.paths[..order_paths.len()] == order_paths[..]
        {
            return Some(OrderIndexMatch {
                index: spec.name.clone(),
                reverse: first_desc,
                matched_paths: order_paths,
            });
        }
    }
    None
}

/// Match a GROUP BY list of path expressions onto a non-multi-key,
/// non-partial path index whose paths start with the group paths (the index
/// groups rows without a sort). Returns the index name.
pub fn match_group_index(
    group_by: &[Expr],
    table: &str,
    column: &str,
    indexes: &[PathIndexSpec],
) -> Option<String> {
    if group_by.is_empty() {
        return None;
    }
    let mut group_paths = Vec::with_capacity(group_by.len());
    for expr in group_by {
        let Expr::PathExtract { doc, path } = expr else {
            return None;
        };
        let Expr::Column(col) = doc.as_ref() else {
            return None;
        };
        if col != column {
            return None;
        }
        group_paths.push(path.clone());
    }
    for spec in indexes {
        if spec.table != table
            || spec.column != column
            || spec.multi_key
            || spec.partial.is_some()
            || spec.validate().is_err()
        {
            continue;
        }
        if group_paths.len() <= spec.paths.len()
            && spec.paths[..group_paths.len()] == group_paths[..]
        {
            return Some(spec.name.clone());
        }
    }
    None
}

#[cfg(test)]
mod tests {
    use super::*;

    fn doc(entries: Vec<(&str, Value)>) -> Value {
        Value::object_from(
            entries
                .into_iter()
                .map(|(key, value)| (key.to_string(), value))
                .collect(),
        )
    }

    fn path_col(path: &str) -> Expr {
        Expr::path(Expr::col("doc"), path)
    }

    #[test]
    fn slice3_index_coverage_acceptance() {
        // 703 acceptance index list: composite/unique/partial/expression
        // metadata, prefix (leading-key) matching, equality/range/order/covering.
        let composite = PathIndexSpec::compound("idx_comp", "t", "doc", &["a", "b"]);
        let unique = PathIndexSpec::new("idx_u", "t", "doc", "a").with_unique(true);
        let partial = PathIndexSpec::new("idx_p", "t", "doc", "a").with_partial(
            PartialCondition::Exists {
                column: "doc".to_string(),
                path: "a".to_string(),
            },
        );
        let expression = PathIndexSpec::new("idx_e", "t", "doc", "a");
        assert_eq!(composite.index_kind(), IndexKind::Expression);
        assert_eq!(unique.index_kind(), IndexKind::Unique);
        assert_eq!(partial.index_kind(), IndexKind::Partial);
        assert_eq!(expression.index_kind(), IndexKind::Expression);
        assert_eq!(
            composite.to_index_def().columns,
            vec!["doc->a".to_string(), "doc->b".to_string()]
        );
        for spec in [&composite, &unique, &partial, &expression] {
            assert!(spec.validate().is_ok());
        }

        // Equality and range on the single-path index.
        let eq = Expr::Binary {
            op: BinOp::Eq,
            left: Box::new(path_col("a")),
            right: Box::new(Expr::Literal(Value::Text("x".to_string()))),
        };
        let matched = match_path_index(&eq, "t", "doc", &[expression.clone()]).expect("equality matches");
        assert_eq!(matched.keys.len(), 1);
        assert!(matched.residual.is_none());
        let range = Expr::Binary {
            op: BinOp::Ge,
            left: Box::new(path_col("a")),
            right: Box::new(Expr::Literal(Value::Int(10))),
        };
        let matched = match_path_index(&range, "t", "doc", &[expression.clone()]).expect("range matches");
        assert_eq!(matched.lower, Some(Value::Int(10)));
        assert!(matched.lower_inclusive);

        // Compound leading (prefix) key matches and a full composite key.
        let eq_a = Expr::Binary {
            op: BinOp::Eq,
            left: Box::new(path_col("a")),
            right: Box::new(Expr::Literal(Value::Int(1))),
        };
        let eq_b = Expr::Binary {
            op: BinOp::Eq,
            left: Box::new(path_col("b")),
            right: Box::new(Expr::Literal(Value::Int(2))),
        };
        let both = Expr::Binary {
            op: BinOp::And,
            left: Box::new(eq_a.clone()),
            right: Box::new(eq_b),
        };
        let matched = match_path_index(&both, "t", "doc", &[composite.clone()]).expect("compound matches");
        assert_eq!(matched.keys.len(), 2);
        assert!(matched.residual.is_none());
        let leading = match_path_index(&eq_a, "t", "doc", &[composite.clone()]).expect("leading prefix matches");
        assert_eq!(leading.keys.len(), 1);

        // Order and covering (group) matches.
        let order = vec![OrderKey {
            expr: path_col("a"),
            desc: false,
        }];
        let order_match = match_order_index(&order, "t", "doc", &[composite.clone()])
            .expect("order matches");
        assert_eq!(order_match.index, "idx_comp");
        assert!(!order_match.reverse);
        let group = vec![path_col("a")];
        assert_eq!(
            match_group_index(&group, "t", "doc", &[composite.clone()]),
            Some("idx_comp".to_string())
        );
    }

    #[test]
    fn metadata_validation_kind_and_index_def() {
        let spec = PathIndexSpec::new("idx_a", "appointments", "doc", "a.b");
        assert!(spec.validate().is_ok());
        assert_eq!(spec.index_kind(), IndexKind::Expression);
        assert_eq!(spec.paths, vec!["a.b".to_string()]);
        let def = spec.to_index_def();
        assert_eq!(def.name, "idx_a");
        assert_eq!(def.columns, vec!["doc->a.b".to_string()]);
        assert_eq!(def.kind, IndexKind::Expression);
        assert!(def.predicate.is_none());

        let unique = spec.clone().with_unique(true);
        assert_eq!(unique.index_kind(), IndexKind::Unique);
        let partial = spec.clone().with_partial(PartialCondition::Exists {
            column: "doc".to_string(),
            path: "a.b".to_string(),
        });
        assert_eq!(partial.index_kind(), IndexKind::Partial);
        assert_eq!(
            partial.to_index_def().predicate.as_deref(),
            Some("json_extract(doc, 'a.b') IS NOT NULL")
        );
        let eq_partial = spec.clone().with_partial(PartialCondition::Eq {
            column: "doc".to_string(),
            path: "kind".to_string(),
            value: Value::from("note"),
        });
        assert_eq!(
            eq_partial.to_index_def().predicate.as_deref(),
            Some("json_extract(doc, 'kind') = 'note'")
        );

        assert_eq!(
            PathIndexSpec::new("", "t", "doc", "a").validate(),
            Err(PathIndexError::EmptyName)
        );
        assert_eq!(
            PathIndexSpec::new("i", "", "doc", "a").validate(),
            Err(PathIndexError::EmptyTable)
        );
        assert_eq!(
            PathIndexSpec::compound("i", "t", "doc", &[]).validate(),
            Err(PathIndexError::NoPaths)
        );
        assert_eq!(
            PathIndexSpec::new("i", "t", "doc", "").validate(),
            Err(PathIndexError::EmptyPath)
        );
        assert!(matches!(
            PathIndexSpec::new("i", "t", "doc", "$[").validate(),
            Err(PathIndexError::InvalidPath { .. })
        ));
    }

    #[test]
    fn extracts_path_predicates_in_both_operand_orders() {
        let eq = Expr::eq(path_col("a.b"), Expr::lit(Value::Int(1)));
        let pred = extract_path_predicate(&eq).expect("path predicate");
        assert_eq!(pred.column, "doc");
        assert_eq!(pred.path, "a.b");
        assert_eq!(pred.op, ComparisonOp::Eq);
        assert_eq!(pred.value, Value::Int(1));

        // literal < path flips to path > literal.
        let mirrored = Expr::Binary {
            op: BinOp::Lt,
            left: Box::new(Expr::lit(Value::Int(5))),
            right: Box::new(path_col("n")),
        };
        let pred = extract_path_predicate(&mirrored).expect("mirrored predicate");
        assert_eq!(pred.path, "n");
        assert_eq!(pred.op, ComparisonOp::Gt);
        assert_eq!(pred.value, Value::Int(5));

        // Non-path and non-comparison expressions are ignored.
        let column_eq = Expr::eq(Expr::col("a"), Expr::lit(Value::Int(1)));
        assert_eq!(extract_path_predicate(&column_eq), None);
        let like = Expr::Binary {
            op: BinOp::Like,
            left: Box::new(path_col("a")),
            right: Box::new(Expr::lit(Value::from("x%"))),
        };
        assert_eq!(extract_path_predicate(&like), None);
        let nested_doc = Expr::path(path_col("a"), "b");
        let nested = Expr::eq(nested_doc, Expr::lit(Value::Int(1)));
        assert_eq!(extract_path_predicate(&nested), None);
    }

    #[test]
    fn single_path_index_lowers_equality_range_and_residual() {
        let indexes = vec![PathIndexSpec::new("idx_a", "appointments", "doc", "a")];

        let predicate = Expr::eq(path_col("a"), Expr::lit(Value::Int(7)));
        let matched = match_path_index(&predicate, "appointments", "doc", &indexes)
            .expect("single index match");
        assert_eq!(matched.index, "idx_a");
        assert_eq!(matched.keys, vec![Value::Int(7)]);
        assert_eq!(matched.lower, None);
        assert_eq!(matched.upper, None);
        assert_eq!(matched.matched_paths, vec!["a".to_string()]);
        assert!(matched.residual.is_none());
        assert!(!matched.unique);
        assert!(!matched.multi_key);

        match lower_path_index(&predicate, "appointments", "doc", &indexes).expect("plan") {
            Plan::PathIndexLookup {
                table,
                index,
                keys,
                lower,
                upper,
                unique,
                multi_key,
                ..
            } => {
                assert_eq!(table, "appointments");
                assert_eq!(index, "idx_a");
                assert_eq!(keys, vec![Value::Int(7)]);
                assert_eq!((lower, upper), (None, None));
                assert!(!unique && !multi_key);
            }
            other => panic!("expected PathIndexLookup, got {other:?}"),
        }

        // Range predicates become scan bounds (no equality prefix).
        let range = Expr::Binary {
            op: BinOp::Ge,
            left: Box::new(path_col("a")),
            right: Box::new(Expr::lit(Value::Int(10))),
        };
        let matched =
            match_path_index(&range, "appointments", "doc", &indexes).expect("range match");
        assert!(matched.keys.is_empty());
        assert_eq!(matched.lower, Some(Value::Int(10)));
        assert!(matched.lower_inclusive);
        assert_eq!(matched.upper, None);
        assert!(matched.residual.is_none());

        let upper = Expr::Binary {
            op: BinOp::Lt,
            left: Box::new(path_col("a")),
            right: Box::new(Expr::lit(Value::Int(3))),
        };
        let matched =
            match_path_index(&upper, "appointments", "doc", &indexes).expect("upper match");
        assert_eq!(matched.upper, Some(Value::Int(3)));
        assert!(!matched.upper_inclusive);

        // A predicate the index covers plus one it does not leaves a residual.
        let extra = Expr::eq(Expr::col("status"), Expr::lit(Value::from("open")));
        let and = Expr::Binary {
            op: BinOp::And,
            left: Box::new(predicate.clone()),
            right: Box::new(extra.clone()),
        };
        let matched =
            match_path_index(&and, "appointments", "doc", &indexes).expect("partial cover");
        assert_eq!(matched.keys, vec![Value::Int(7)]);
        assert_eq!(matched.residual, Some(extra.clone()));
        match lower_path_index(&and, "appointments", "doc", &indexes).expect("plan") {
            Plan::Filter { input, predicate } => {
                assert_eq!(predicate, extra);
                assert!(matches!(*input, Plan::PathIndexLookup { .. }));
            }
            other => panic!("expected Filter over PathIndexLookup, got {other:?}"),
        }

        // No matching path or table or column falls back to no match (scan).
        let other_path = Expr::eq(path_col("b"), Expr::lit(Value::Int(1)));
        assert!(match_path_index(&other_path, "appointments", "doc", &indexes).is_none());
        assert!(match_path_index(&predicate, "other_table", "doc", &indexes).is_none());
        assert!(match_path_index(&predicate, "appointments", "other_doc", &indexes).is_none());
        assert!(lower_path_index(&other_path, "appointments", "doc", &indexes).is_none());
    }

    #[test]
    fn compound_index_matches_a_leading_equality_prefix() {
        let indexes = vec![
            PathIndexSpec::compound("idx_ab", "appointments", "doc", &["a", "b"]).with_unique(true),
        ];

        let p_a = Expr::eq(path_col("a"), Expr::lit(Value::Int(1)));
        let p_b = Expr::eq(path_col("b"), Expr::lit(Value::from("x")));
        let both = Expr::Binary {
            op: BinOp::And,
            left: Box::new(p_a.clone()),
            right: Box::new(p_b.clone()),
        };
        let matched = match_path_index(&both, "appointments", "doc", &indexes).expect("compound");
        assert_eq!(matched.keys, vec![Value::Int(1), Value::from("x")]);
        assert!(matched.unique);
        assert!(matched.residual.is_none());
        assert_eq!(
            matched.matched_paths,
            vec!["a".to_string(), "b".to_string()]
        );

        // Only the leading path: prefix key, second predicate stays residual.
        let matched = match_path_index(&p_a, "appointments", "doc", &indexes).expect("prefix");
        assert_eq!(matched.keys, vec![Value::Int(1)]);
        assert!(matched.residual.is_none());

        // A predicate on the trailing path alone cannot use the compound index.
        assert!(match_path_index(&p_b, "appointments", "doc", &indexes).is_none());

        // A leading predicate outside the index paths does not match.
        let p_z = Expr::eq(path_col("z"), Expr::lit(Value::Int(1)));
        assert!(match_path_index(&p_z, "appointments", "doc", &indexes).is_none());
    }

    #[test]
    fn unique_partial_and_multi_key_metadata_are_honoured() {
        let exists_partial = PathIndexSpec::new("idx_partial_exists", "t", "doc", "a")
            .with_partial(PartialCondition::Exists {
                column: "doc".to_string(),
                path: "a".to_string(),
            });
        let eq_partial = PathIndexSpec::new("idx_partial_eq", "t", "doc", "kind").with_partial(
            PartialCondition::Eq {
                column: "doc".to_string(),
                path: "kind".to_string(),
                value: Value::from("note"),
            },
        );
        let multi = PathIndexSpec::new("idx_tags", "t", "doc", "tags")
            .with_multi_key(true)
            .with_unique(true);
        let indexes = vec![exists_partial, eq_partial, multi];

        // Partial Exists is implied by any comparison on that path.
        let compare = Expr::Binary {
            op: BinOp::Gt,
            left: Box::new(path_col("a")),
            right: Box::new(Expr::lit(Value::Int(0))),
        };
        let matched = match_path_index(&compare, "t", "doc", &indexes).expect("partial exists");
        assert_eq!(matched.index, "idx_partial_exists");
        assert_eq!(matched.lower, Some(Value::Int(0)));

        // Partial Eq is implied only by the same equality value.
        let wrong_kind = Expr::eq(path_col("kind"), Expr::lit(Value::from("other")));
        assert!(match_path_index(&wrong_kind, "t", "doc", &indexes).is_none());
        let right_kind = Expr::eq(path_col("kind"), Expr::lit(Value::from("note")));
        let matched = match_path_index(&right_kind, "t", "doc", &indexes).expect("partial eq");
        assert_eq!(matched.index, "idx_partial_eq");
        assert_eq!(matched.keys, vec![Value::from("note")]);

        // Multi-key: equality on the array path means "contains the element".
        let tag = Expr::eq(path_col("tags"), Expr::lit(Value::from("work")));
        let matched = match_path_index(&tag, "t", "doc", &indexes).expect("multi-key");
        assert_eq!(matched.index, "idx_tags");
        assert!(matched.multi_key);
        assert!(matched.unique);
        assert_eq!(matched.keys, vec![Value::from("work")]);
        match lower_path_index(&tag, "t", "doc", &indexes).expect("plan") {
            Plan::PathIndexLookup {
                index,
                multi_key,
                unique,
                keys,
                ..
            } => {
                assert_eq!(index, "idx_tags");
                assert!(multi_key && unique);
                assert_eq!(keys, vec![Value::from("work")]);
            }
            other => panic!("expected PathIndexLookup, got {other:?}"),
        }
    }

    #[test]
    fn entries_extract_multi_key_and_compound_keys() {
        let document = doc(vec![
            ("a", Value::Int(1)),
            (
                "tags",
                Value::Array(vec![Value::from("x"), Value::from("y")]),
            ),
        ]);
        let compound = PathIndexSpec::compound("idx_at", "t", "doc", &["a", "tags"]);
        assert_eq!(
            compound.entries(&document),
            vec![vec![
                Value::Int(1),
                Value::Array(vec![Value::from("x"), Value::from("y")])
            ]]
        );
        let multi = PathIndexSpec::new("idx_tags", "t", "doc", "tags").with_multi_key(true);
        assert_eq!(
            multi.entries(&document),
            vec![vec![Value::from("x")], vec![Value::from("y")]]
        );
        // A scalar path in a multi-key index keeps one entry.
        let scalar = PathIndexSpec::new("idx_a", "t", "doc", "a").with_multi_key(true);
        assert_eq!(scalar.entries(&document), vec![vec![Value::Int(1)]]);
        // A missing path yields the NULL key for a single index and no entries
        // for a multi-key index.
        let missing = PathIndexSpec::new("idx_missing", "t", "doc", "nope");
        assert_eq!(missing.entries(&document), vec![vec![Value::Null]]);
        let missing_multi =
            PathIndexSpec::new("idx_missing_multi", "t", "doc", "nope").with_multi_key(true);
        assert!(missing_multi.entries(&document).is_empty());
    }

    #[test]
    fn order_and_group_match_path_index_prefixes() {
        let indexes = vec![
            PathIndexSpec::compound("idx_ab", "t", "doc", &["a", "b"]),
            PathIndexSpec::new("idx_tags", "t", "doc", "tags").with_multi_key(true),
            PathIndexSpec::new("idx_p", "t", "doc", "p").with_partial(PartialCondition::Exists {
                column: "doc".to_string(),
                path: "p".to_string(),
            }),
        ];
        let order = vec![OrderKey {
            expr: path_col("a"),
            desc: false,
        }];
        let matched = match_order_index(&order, "t", "doc", &indexes).expect("order prefix");
        assert_eq!(matched.index, "idx_ab");
        assert!(!matched.reverse);
        assert_eq!(matched.matched_paths, vec!["a".to_string()]);

        let full = vec![
            OrderKey {
                expr: path_col("a"),
                desc: true,
            },
            OrderKey {
                expr: path_col("b"),
                desc: true,
            },
        ];
        let matched = match_order_index(&full, "t", "doc", &indexes).expect("reverse order");
        assert_eq!(matched.index, "idx_ab");
        assert!(matched.reverse);
        assert_eq!(matched.matched_paths.len(), 2);

        // Mixed directions cannot use a single directional index scan.
        let mixed = vec![
            OrderKey {
                expr: path_col("a"),
                desc: true,
            },
            OrderKey {
                expr: path_col("b"),
                desc: false,
            },
        ];
        assert!(match_order_index(&mixed, "t", "doc", &indexes).is_none());
        // Trailing-only order or a non-path key does not match.
        let trailing = vec![OrderKey {
            expr: path_col("b"),
            desc: false,
        }];
        assert!(match_order_index(&trailing, "t", "doc", &indexes).is_none());
        let column_order = vec![OrderKey {
            expr: Expr::col("id"),
            desc: false,
        }];
        assert!(match_order_index(&column_order, "t", "doc", &indexes).is_none());
        // Multi-key and partial indexes do not serve ORDER BY.
        let tags = vec![OrderKey {
            expr: path_col("tags"),
            desc: false,
        }];
        assert!(match_order_index(&tags, "t", "doc", &indexes).is_none());
        let partial = vec![OrderKey {
            expr: path_col("p"),
            desc: false,
        }];
        assert!(match_order_index(&partial, "t", "doc", &indexes).is_none());

        // GROUP BY matches the same prefix rule, direction-free.
        let group = vec![path_col("a")];
        assert_eq!(
            match_group_index(&group, "t", "doc", &indexes),
            Some("idx_ab".to_string())
        );
        let group_two = vec![path_col("a"), path_col("b")];
        assert_eq!(
            match_group_index(&group_two, "t", "doc", &indexes),
            Some("idx_ab".to_string())
        );
        assert_eq!(
            match_group_index(&[path_col("b")], "t", "doc", &indexes),
            None
        );
        assert_eq!(
            match_group_index(&[path_col("tags")], "t", "doc", &indexes),
            None
        );
        assert_eq!(
            match_group_index(&[Expr::col("id")], "t", "doc", &indexes),
            None
        );
    }

    #[test]
    fn longest_equality_prefix_wins_on_ties() {
        let indexes = vec![
            PathIndexSpec::new("idx_a", "t", "doc", "a"),
            PathIndexSpec::compound("idx_ab", "t", "doc", &["a", "b"]),
        ];
        let p_a = Expr::eq(path_col("a"), Expr::lit(Value::Int(1)));
        let p_b = Expr::eq(path_col("b"), Expr::lit(Value::Int(2)));
        let both = Expr::Binary {
            op: BinOp::And,
            left: Box::new(p_a.clone()),
            right: Box::new(p_b),
        };
        assert_eq!(
            match_path_index(&both, "t", "doc", &indexes)
                .expect("match")
                .index,
            "idx_ab"
        );
        // Only "a": the single-path index matches first on a tie (same key
        // count), and both are valid choices.
        let matched = match_path_index(&p_a, "t", "doc", &indexes).expect("match");
        assert_eq!(matched.keys, vec![Value::Int(1)]);
        assert_eq!(matched.residual, None);
    }
}
