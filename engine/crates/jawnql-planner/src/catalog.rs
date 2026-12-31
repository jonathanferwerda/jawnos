//! In-memory catalog/DDL metadata and prepared-plan caching for the query core.
//!
//! This module deliberately has no storage or parser dependency. Storage owns
//! persistence; the SQL front-end can lower into these plans and the direct
//! typed API can use the same catalog generation for invalidation.

use std::collections::BTreeMap;
use std::fmt;

use jawnql_types::Value;

use crate::{BinOp, ColumnDef, Expr, IndexDef, IndexKind, OrderKey, Plan, TableDef, UnOp};

/// Why a catalog mutation was refused.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum CatalogError {
    InvalidTable(String),
    DuplicateTable(String),
    UnknownTable(String),
    DuplicateColumn { table: String, column: String },
    UnknownColumn { table: String, column: String },
    InvalidIndex(String),
    DuplicateIndex(String),
    UnknownIndex(String),
}

impl CatalogError {
    pub fn code(&self) -> &'static str {
        match self {
            CatalogError::InvalidTable(_) => "CATALOG_INVALID_TABLE",
            CatalogError::DuplicateTable(_) => "CATALOG_DUPLICATE_TABLE",
            CatalogError::UnknownTable(_) => "CATALOG_UNKNOWN_TABLE",
            CatalogError::DuplicateColumn { .. } => "CATALOG_DUPLICATE_COLUMN",
            CatalogError::UnknownColumn { .. } => "CATALOG_UNKNOWN_COLUMN",
            CatalogError::InvalidIndex(_) => "CATALOG_INVALID_INDEX",
            CatalogError::DuplicateIndex(_) => "CATALOG_DUPLICATE_INDEX",
            CatalogError::UnknownIndex(_) => "CATALOG_UNKNOWN_INDEX",
        }
    }
}

impl fmt::Display for CatalogError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            CatalogError::InvalidTable(message) => write!(f, "invalid table: {message}"),
            CatalogError::DuplicateTable(name) => write!(f, "table already exists: {name}"),
            CatalogError::UnknownTable(name) => write!(f, "no such table: {name}"),
            CatalogError::DuplicateColumn { table, column } => {
                write!(f, "table {table} already has column {column}")
            }
            CatalogError::UnknownColumn { table, column } => {
                write!(f, "table {table} has no column {column}")
            }
            CatalogError::InvalidIndex(message) => write!(f, "invalid index: {message}"),
            CatalogError::DuplicateIndex(name) => write!(f, "index already exists: {name}"),
            CatalogError::UnknownIndex(name) => write!(f, "no such index: {name}"),
        }
    }
}

impl std::error::Error for CatalogError {}

/// In-memory table/index metadata. Every successful DDL mutation advances the
/// generation used by [`PlanCache`] to invalidate prepared plans.
#[derive(Debug, Clone, Default)]
pub struct Catalog {
    tables: BTreeMap<String, TableDef>,
    indexes: BTreeMap<String, IndexDef>,
    generation: u64,
}

impl Catalog {
    pub fn new() -> Self {
        Self::default()
    }

    pub fn generation(&self) -> u64 {
        self.generation
    }

    pub fn table(&self, name: &str) -> Option<&TableDef> {
        self.tables.get(name)
    }

    pub fn index(&self, name: &str) -> Option<&IndexDef> {
        self.indexes.get(name)
    }

    pub fn indexes_for<'a>(&'a self, table: &'a str) -> impl Iterator<Item = &'a IndexDef> + 'a {
        self.indexes
            .values()
            .filter(move |index| index.table == table)
    }

    fn changed(&mut self) {
        self.generation = self.generation.wrapping_add(1);
    }

    pub fn create_table(&mut self, table: TableDef) -> Result<(), CatalogError> {
        validate_table(&table)?;
        if self.tables.contains_key(&table.name) {
            return Err(CatalogError::DuplicateTable(table.name));
        }
        self.tables.insert(table.name.clone(), table);
        self.changed();
        Ok(())
    }

    pub fn add_column(&mut self, table: &str, column: ColumnDef) -> Result<(), CatalogError> {
        if column.name.is_empty() || column.ty.is_empty() {
            return Err(CatalogError::InvalidTable(
                "column name and type must be non-empty".to_string(),
            ));
        }
        let definition = self
            .tables
            .get_mut(table)
            .ok_or_else(|| CatalogError::UnknownTable(table.to_string()))?;
        if definition.columns.iter().any(|existing| existing.name == column.name) {
            return Err(CatalogError::DuplicateColumn {
                table: table.to_string(),
                column: column.name,
            });
        }
        definition.columns.push(column);
        self.changed();
        Ok(())
    }

    pub fn create_index(&mut self, index: IndexDef) -> Result<(), CatalogError> {
        validate_index(&index)?;
        let table = self
            .tables
            .get(&index.table)
            .ok_or_else(|| CatalogError::UnknownTable(index.table.clone()))?;
        if self.indexes.contains_key(&index.name) {
            return Err(CatalogError::DuplicateIndex(index.name));
        }
        if !matches!(index.kind, IndexKind::Expression) {
            for column in &index.columns {
                if !table.columns.iter().any(|existing| &existing.name == column) {
                    return Err(CatalogError::UnknownColumn {
                        table: index.table.clone(),
                        column: column.clone(),
                    });
                }
            }
        }
        if index.kind == IndexKind::Partial && index.predicate.is_none() {
            return Err(CatalogError::InvalidIndex(
                "partial index requires a predicate".to_string(),
            ));
        }
        self.indexes.insert(index.name.clone(), index);
        self.changed();
        Ok(())
    }

    pub fn drop_index(&mut self, name: &str) -> Result<(), CatalogError> {
        if self.indexes.remove(name).is_none() {
            return Err(CatalogError::UnknownIndex(name.to_string()));
        }
        self.changed();
        Ok(())
    }

    pub fn rename_table(&mut self, old: &str, new: &str) -> Result<(), CatalogError> {
        if new.is_empty() {
            return Err(CatalogError::InvalidTable(
                "table name must be non-empty".to_string(),
            ));
        }
        if self.tables.contains_key(new) {
            return Err(CatalogError::DuplicateTable(new.to_string()));
        }
        let mut table = self
            .tables
            .remove(old)
            .ok_or_else(|| CatalogError::UnknownTable(old.to_string()))?;
        table.name = new.to_string();
        self.tables.insert(new.to_string(), table);
        for index in self.indexes.values_mut() {
            if index.table == old {
                index.table = new.to_string();
            }
        }
        self.changed();
        Ok(())
    }

    pub fn drop_table(&mut self, name: &str) -> Result<(), CatalogError> {
        if self.tables.remove(name).is_none() {
            return Err(CatalogError::UnknownTable(name.to_string()));
        }
        self.indexes.retain(|_, index| index.table != name);
        self.changed();
        Ok(())
    }

    /// Choose a B-tree/unique/partial/expression index for a predicate, ORDER
    /// BY and covering projection. Partial indexes require a proved implied
    /// predicate; expression keys support columns and document paths.
    pub fn select_index(
        &self,
        table: &str,
        predicate: &Expr,
        order: &[OrderKey],
        covering: &[String],
    ) -> Option<IndexChoice> {
        let mut comparisons = Vec::new();
        collect_comparisons(predicate, &mut comparisons);
        self.indexes_for(table)
            .filter(|index| match index.kind {
                IndexKind::BTree | IndexKind::Unique => true,
                IndexKind::Partial => index
                    .predicate
                    .as_deref()
                    .map(|text| partial_implied(text, predicate))
                    .unwrap_or(false),
                IndexKind::Expression => true,
                IndexKind::FullText | IndexKind::Vector => false,
            })
            .filter_map(|index| choose_index(index, &comparisons, order, covering))
            .max_by_key(|choice| {
                (
                    choice.equality_keys.len(),
                    usize::from(choice.range_column.is_some()),
                    choice.order_prefix,
                    choice.covering,
                )
            })
    }
}

fn validate_table(table: &TableDef) -> Result<(), CatalogError> {
    if table.name.is_empty() || table.columns.is_empty() {
        return Err(CatalogError::InvalidTable(
            "table name and at least one column are required".to_string(),
        ));
    }
    let mut names = BTreeMap::new();
    for column in &table.columns {
        if column.name.is_empty() || column.ty.is_empty() {
            return Err(CatalogError::InvalidTable(
                "column name and type must be non-empty".to_string(),
            ));
        }
        if names.insert(&column.name, ()).is_some() {
            return Err(CatalogError::InvalidTable(format!(
                "duplicate column {}",
                column.name
            )));
        }
    }
    Ok(())
}

fn validate_index(index: &IndexDef) -> Result<(), CatalogError> {
    if index.name.is_empty() || index.table.is_empty() || index.columns.is_empty() {
        return Err(CatalogError::InvalidIndex(
            "index name, table and at least one key are required".to_string(),
        ));
    }
    if index.columns.iter().any(|column| column.is_empty()) {
        return Err(CatalogError::InvalidIndex(
            "index keys must be non-empty".to_string(),
        ));
    }
    if index.descending.len() != index.columns.len()
        || index.collations.len() != index.columns.len()
    {
        return Err(CatalogError::InvalidIndex(
            "index descending/collations metadata must be parallel to columns".to_string(),
        ));
    }
    Ok(())
}

/// The matched portion of an ordinary index. Range bounds and ordering are
/// returned as metadata so the executor can apply the original residual
/// predicate rather than assuming the index alone proves the query.
#[derive(Debug, Clone, PartialEq)]
pub struct IndexChoice {
    pub index: IndexDef,
    pub equality_keys: Vec<Value>,
    pub range_column: Option<String>,
    pub lower: Option<Value>,
    pub lower_inclusive: bool,
    pub upper: Option<Value>,
    pub upper_inclusive: bool,
    pub order_prefix: usize,
    pub covering: bool,
}

impl IndexChoice {
    /// Lower the matched equality prefix and optional range bounds to the IR.
    /// The executor must still apply the original residual predicate.
    pub fn to_plan(&self) -> Plan {
        Plan::IndexLookup {
            table: self.index.table.clone(),
            index: self.index.name.clone(),
            keys: self.equality_keys.clone(),
            lower: self.lower.clone(),
            lower_inclusive: self.lower_inclusive,
            upper: self.upper.clone(),
            upper_inclusive: self.upper_inclusive,
        }
    }

    pub fn equality_plan(&self) -> Option<Plan> {
        if self.range_column.is_some() {
            return None;
        }
        Some(self.to_plan())
    }
}

fn collect_comparisons(expr: &Expr, output: &mut Vec<(Expr, BinOp, Value)>) {
    let Expr::Binary { op, left, right } = expr else {
        return;
    };
    if *op == BinOp::And {
        collect_comparisons(left, output);
        collect_comparisons(right, output);
        return;
    }
    if let (Some(key), Expr::Literal(value)) = (comparison_key(left), &**right) {
        output.push((key, *op, value.clone()));
    } else if let (Expr::Literal(value), Some(key)) = (&**left, comparison_key(right)) {
        output.push((key, reverse_comparison(*op), value.clone()));
    }
}

fn reverse_comparison(op: BinOp) -> BinOp {
    match op {
        BinOp::Lt => BinOp::Gt,
        BinOp::Le => BinOp::Ge,
        BinOp::Gt => BinOp::Lt,
        BinOp::Ge => BinOp::Le,
        other => other,
    }
}

fn choose_index(
    index: &IndexDef,
    comparisons: &[(Expr, BinOp, Value)],
    order: &[OrderKey],
    covering: &[String],
) -> Option<IndexChoice> {
    let mut equality: Vec<(Expr, Value)> = Vec::new();
    for (key, op, value) in comparisons {
        if *op == BinOp::Eq {
            if let Some((_, existing)) = equality
                .iter()
                .find(|(candidate, _)| candidate == key)
            {
                if existing != value {
                    return None;
                }
            } else {
                equality.push((key.clone(), value.clone()));
            }
        }
    }

    let key_exprs = index
        .columns
        .iter()
        .map(|column| index_key_expr(column))
        .collect::<Option<Vec<_>>>()?;

    let mut equality_keys = Vec::new();
    let mut equality_prefix = 0;
    for key in &key_exprs {
        let Some((_, value)) = equality
            .iter()
            .find(|(candidate, _)| candidate == key)
        else {
            break;
        };
        equality_keys.push(value.clone());
        equality_prefix += 1;
    }

    let mut range_column = None;
    let mut lower = None;
    let mut lower_inclusive = false;
    let mut upper = None;
    let mut upper_inclusive = false;
    if equality_prefix < index.columns.len() {
        let column = &index.columns[equality_prefix];
        let key = &key_exprs[equality_prefix];
        for (candidate, op, value) in comparisons {
            if candidate != key {
                continue;
            }
            match op {
                BinOp::Gt | BinOp::Ge => {
                    if lower.is_none() {
                        lower = Some(value.clone());
                        lower_inclusive = *op == BinOp::Ge;
                        range_column = Some(column.clone());
                    }
                }
                BinOp::Lt | BinOp::Le => {
                    if upper.is_none() {
                        upper = Some(value.clone());
                        upper_inclusive = *op == BinOp::Le;
                        range_column = Some(column.clone());
                    }
                }
                _ => {}
            }
        }
    }

    let mut order_prefix = 0;
    while order_prefix < order.len() && equality_prefix + order_prefix < index.columns.len() {
        if order[order_prefix].expr != key_exprs[equality_prefix + order_prefix] {
            break;
        }
        // A descending index key only serves a DESC ordering on that key.
        if index.descending.get(equality_prefix + order_prefix) != Some(&order[order_prefix].desc) {
            break;
        }
        order_prefix += 1;
    }

    let is_covering = !covering.is_empty()
        && covering
            .iter()
            .all(|column| index.columns.iter().any(|indexed| indexed == column));
    if equality_keys.is_empty() && range_column.is_none() && order_prefix == 0 {
        return None;
    }

    Some(IndexChoice {
        index: index.clone(),
        equality_keys,
        range_column,
        lower,
        lower_inclusive,
        upper,
        upper_inclusive,
        order_prefix,
        covering: is_covering,
    })
}

fn comparison_key(expr: &Expr) -> Option<Expr> {
    match expr {
        Expr::Column(_) | Expr::PathExtract { .. } => Some(expr.clone()),
        _ => None,
    }
}

fn index_key_expr(column: &str) -> Option<Expr> {
    if let Some((doc, path)) = column.split_once("->") {
        let doc = doc.trim();
        let path = path.trim().trim_matches('\'');
        if doc.is_empty() || path.is_empty() {
            return None;
        }
        return Some(Expr::PathExtract {
            doc: Box::new(Expr::Column(doc.to_string())),
            path: path.to_string(),
        });
    }
    if !column.is_empty()
        && column
            .chars()
            .all(|c| c.is_ascii_alphanumeric() || c == '_')
    {
        return Some(Expr::Column(column.to_string()));
    }
    None
}

fn collect_null_tests(expr: &Expr, output: &mut Vec<(Expr, bool)>) {
    match expr {
        Expr::Binary {
            op: BinOp::And,
            left,
            right,
        } => {
            collect_null_tests(left, output);
            collect_null_tests(right, output);
        }
        Expr::Unary { op, expr }
            if matches!(op, UnOp::IsNull | UnOp::IsNotNull) =>
        {
            if let Some(key) = comparison_key(expr) {
                output.push((key, matches!(op, UnOp::IsNotNull)));
            }
        }
        _ => {}
    }
}

#[derive(Debug, Clone, PartialEq)]
enum SimplePredicate {
    IsNull(Expr),
    IsNotNull(Expr),
    Eq(Expr, Value),
}

fn partial_implied(text: &str, query: &Expr) -> bool {
    let Some(simple) = parse_simple_predicate(text) else {
        return false;
    };
    let mut comparisons = Vec::new();
    collect_comparisons(query, &mut comparisons);
    let mut null_tests = Vec::new();
    collect_null_tests(query, &mut null_tests);
    match simple {
        SimplePredicate::IsNull(key) => null_tests
            .iter()
            .any(|(candidate, negated)| candidate == &key && !negated),
        SimplePredicate::IsNotNull(key) => {
            null_tests
                .iter()
                .any(|(candidate, negated)| candidate == &key && *negated)
                || comparisons
                    .iter()
                    .any(|(candidate, _, value)| candidate == &key && !value.is_null())
        }
        SimplePredicate::Eq(key, value) => comparisons.iter().any(
            |(candidate, op, candidate_value)| {
                candidate == &key && *op == BinOp::Eq && candidate_value == &value
            },
        ),
    }
}

fn parse_simple_predicate(text: &str) -> Option<SimplePredicate> {
    let text = text.trim();
    let upper = text.to_ascii_uppercase();
    if upper.ends_with("IS NOT NULL") {
        let column = text[..text.len() - "IS NOT NULL".len()].trim();
        return Some(SimplePredicate::IsNotNull(index_key_expr(column)?));
    }
    if upper.ends_with("IS NULL") {
        let column = text[..text.len() - "IS NULL".len()].trim();
        return Some(SimplePredicate::IsNull(index_key_expr(column)?));
    }

    let mut parts = text.split('=');
    let left = parts.next()?.trim();
    let right = parts.next()?.trim();
    if parts.next().is_some() || left.is_empty() || right.is_empty() {
        return None;
    }
    if matches!(left.chars().last(), Some('<' | '>' | '!' | '='))
        || right.starts_with('=')
    {
        return None;
    }
    Some(SimplePredicate::Eq(
        index_key_expr(left)?,
        parse_value_text(right)?,
    ))
}

fn parse_value_text(text: &str) -> Option<Value> {
    let text = text.trim();
    if text.eq_ignore_ascii_case("null") {
        return Some(Value::Null);
    }
    if text.eq_ignore_ascii_case("true") {
        return Some(Value::Bool(true));
    }
    if text.eq_ignore_ascii_case("false") {
        return Some(Value::Bool(false));
    }
    if text.len() >= 2 && text.starts_with('\'') && text.ends_with('\'') {
        return Some(Value::Text(text[1..text.len() - 1].replace("''", "'")));
    }
    if let Ok(value) = text.parse::<i64>() {
        return Some(Value::Int(value));
    }
    if let Ok(value) = text.parse::<f64>() {
        return Some(Value::Float(value));
    }
    None
}

/// Prepared plans are reused only while the catalog generation is unchanged.
#[derive(Debug, Default)]
pub struct PlanCache {
    entries: BTreeMap<String, (u64, Plan)>,
}

impl PlanCache {
    pub fn new() -> Self {
        Self::default()
    }

    pub fn len(&self) -> usize {
        self.entries.len()
    }

    pub fn is_empty(&self) -> bool {
        self.entries.is_empty()
    }

    pub fn invalidate(&mut self) {
        self.entries.clear();
    }

    pub fn prepare<F, E>(
        &mut self,
        catalog: &Catalog,
        sql: &str,
        compile: F,
    ) -> Result<Plan, E>
    where
        F: FnOnce() -> Result<Plan, E>,
    {
        let generation = catalog.generation();
        if let Some((cached_generation, plan)) = self.entries.get(sql) {
            if *cached_generation == generation {
                return Ok(plan.clone());
            }
        }
        let plan = compile()?;
        self.entries
            .insert(sql.to_string(), (generation, plan.clone()));
        Ok(plan)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::cell::Cell;

    fn table() -> TableDef {
        TableDef {
            name: "items".to_string(),
            columns: vec![
                ColumnDef {
                    name: "a".to_string(),
                    ty: "INTEGER".to_string(),
                    nullable: false,
                },
                ColumnDef {
                    name: "b".to_string(),
                    ty: "INTEGER".to_string(),
                    nullable: true,
                },
                ColumnDef {
                    name: "c".to_string(),
                    ty: "TEXT".to_string(),
                    nullable: true,
                },
            ],
        }
    }

    fn index(name: &str, columns: &[&str]) -> IndexDef {
        IndexDef {
            name: name.to_string(),
            table: "items".to_string(),
            columns: columns.iter().map(|column| column.to_string()).collect(),
            descending: vec![false; columns.len()],
            collations: vec![None; columns.len()],
            kind: IndexKind::BTree,
            predicate: None,
        }
    }

    #[test]
    fn ddl_validates_and_advances_generation() {
        let mut catalog = Catalog::new();
        catalog.create_table(table()).unwrap();
        assert_eq!(catalog.generation(), 1);
        assert!(matches!(
            catalog.create_table(table()),
            Err(CatalogError::DuplicateTable(_))
        ));
        assert_eq!(catalog.generation(), 1);

        catalog
            .add_column(
                "items",
                ColumnDef {
                    name: "d".to_string(),
                    ty: "REAL".to_string(),
                    nullable: true,
                },
            )
            .unwrap();
        catalog.create_index(index("items_a", &["a"])).unwrap();
        assert_eq!(catalog.generation(), 3);
        catalog.drop_table("items").unwrap();
        assert!(catalog.index("items_a").is_none());
        assert_eq!(catalog.generation(), 4);
    }

    #[test]
    fn index_choice_prefers_equality_range_order_and_covering() {
        let mut catalog = Catalog::new();
        catalog.create_table(table()).unwrap();
        catalog.create_index(index("items_a", &["a"])).unwrap();
        catalog
            .create_index(index("items_ab", &["a", "b"]))
            .unwrap();

        let predicate = Expr::Binary {
            op: BinOp::And,
            left: Box::new(Expr::eq(Expr::col("a"), Expr::lit(Value::Int(7)))),
            right: Box::new(Expr::Binary {
                op: BinOp::Gt,
                left: Box::new(Expr::col("b")),
                right: Box::new(Expr::lit(Value::Int(2))),
            }),
        };
        let order = vec![OrderKey {
            expr: Expr::col("b"),
            desc: false,
        }];
        let covering = vec!["a".to_string(), "b".to_string()];
        let choice = catalog
            .select_index("items", &predicate, &order, &covering)
            .unwrap();
        assert_eq!(choice.index.name, "items_ab");
        assert_eq!(choice.equality_keys, vec![Value::Int(7)]);
        assert_eq!(choice.range_column.as_deref(), Some("b"));
        assert_eq!(choice.lower, Some(Value::Int(2)));
        assert!(!choice.lower_inclusive);
        assert_eq!(choice.order_prefix, 1);
        assert!(choice.covering);
        assert!(choice.equality_plan().is_none());
        assert!(matches!(
            choice.to_plan(),
            Plan::IndexLookup {
                lower: Some(Value::Int(2)),
                lower_inclusive: false,
                ..
            }
        ));

        let contradictory = Expr::Binary {
            op: BinOp::And,
            left: Box::new(Expr::eq(Expr::col("a"), Expr::lit(Value::Int(1)))),
            right: Box::new(Expr::eq(Expr::col("a"), Expr::lit(Value::Int(2)))),
        };
        assert!(catalog
            .select_index("items", &contradictory, &[], &[])
            .is_none());
    }

    #[test]
    fn partial_and_expression_indexes_require_matching_keys() {
        let mut catalog = Catalog::new();
        catalog.create_table(table()).unwrap();
        let mut partial = index("items_a_partial", &["a"]);
        partial.kind = IndexKind::Partial;
        partial.predicate = Some("a IS NOT NULL".to_string());
        catalog.create_index(partial).unwrap();

        let predicate = Expr::eq(Expr::col("a"), Expr::lit(Value::Int(1)));
        assert!(catalog
            .select_index("items", &predicate, &[], &[])
            .is_some());
        let other = Expr::eq(Expr::col("b"), Expr::lit(Value::Int(1)));
        assert!(catalog
            .select_index("items", &other, &[], &[])
            .is_none());

        let mut catalog = Catalog::new();
        catalog.create_table(table()).unwrap();
        let mut expression = index("items_doc", &["doc->$.a"]);
        expression.kind = IndexKind::Expression;
        catalog.create_index(expression).unwrap();
        let predicate = Expr::eq(
            Expr::path(Expr::col("doc"), "$.a"),
            Expr::lit(Value::Int(5)),
        );
        let choice = catalog
            .select_index("items", &predicate, &[], &[])
            .unwrap();
        assert_eq!(choice.index.name, "items_doc");
        assert_eq!(choice.equality_keys, vec![Value::Int(5)]);
    }

    #[test]
    fn plan_cache_recompiles_after_ddl() {
        let mut catalog = Catalog::new();
        catalog.create_table(table()).unwrap();
        let mut cache = PlanCache::new();
        let compiles = Cell::new(0);
        let compile = || {
            compiles.set(compiles.get() + 1);
            Ok::<_, CatalogError>(Plan::scan("items"))
        };

        cache.prepare(&catalog, "select * from items", compile).unwrap();
        cache.prepare(&catalog, "select * from items", compile).unwrap();
        assert_eq!(compiles.get(), 1);
        assert_eq!(cache.len(), 1);

        catalog
            .add_column(
                "items",
                ColumnDef {
                    name: "d".to_string(),
                    ty: "REAL".to_string(),
                    nullable: true,
                },
            )
            .unwrap();
        cache.prepare(&catalog, "select * from items", compile).unwrap();
        assert_eq!(compiles.get(), 2);

        cache.invalidate();
        assert!(cache.is_empty());
    }
}
