//! In-memory catalog/DDL metadata and prepared-plan caching for the query core.
//!
//! This module deliberately has no storage or parser dependency. Storage owns
//! persistence; the SQL front-end can lower into these plans and the direct
//! typed API can use the same catalog generation for invalidation.

use std::collections::BTreeMap;
use std::fmt;

use jawnql_types::Value;

use crate::{
    BinOp, ColumnConstraintMeta, ColumnDef, Expr, ForeignKeyRefDef, IndexDef, IndexKind,
    IndexedKeyDef, OrderKey, Plan, TableConstraintDef, TableDef, TableOptions, TableSchema, UnOp,
    ViewDef,
};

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
    DuplicateView(String),
    UnknownView(String),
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
            CatalogError::DuplicateView(_) => "CATALOG_DUPLICATE_VIEW",
            CatalogError::UnknownView(_) => "CATALOG_UNKNOWN_VIEW",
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
            CatalogError::DuplicateView(name) => write!(f, "view already exists: {name}"),
            CatalogError::UnknownView(name) => write!(f, "no such view: {name}"),
        }
    }
}

impl std::error::Error for CatalogError {}

/// In-memory table/index metadata. Every successful DDL mutation advances the
/// generation used by [`PlanCache`] to invalidate prepared plans.
#[derive(Debug, Clone, Default)]
pub struct Catalog {
    tables: BTreeMap<String, TableDef>,
    schemas: BTreeMap<String, TableSchema>,
    column_constraints: BTreeMap<String, BTreeMap<String, ColumnConstraintMeta>>,
    indexes: BTreeMap<String, IndexDef>,
    views: BTreeMap<String, ViewDef>,
    generation: u64,
    /// Verbatim `sqlite_master` rows from a source database (type, name,
    /// tbl_name, rootpage, sql). When set, `sqlite_master_rows` returns these
    /// instead of synthesizing them from the catalog definition, so the bench's
    /// SQLite-copy schema map matches SQLite exactly (internal/virtual tables,
    /// autoindexes with NULL sql, all views).
    master_rows: Option<Vec<Vec<Value>>>,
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

    pub fn view(&self, name: &str) -> Option<&ViewDef> {
        self.views.get(name)
    }

    pub fn views(&self) -> impl Iterator<Item = &ViewDef> {
        self.views.values()
    }

    pub fn tables(&self) -> impl Iterator<Item = &TableDef> {
        self.tables.values()
    }

    pub fn indexes(&self) -> impl Iterator<Item = &IndexDef> {
        self.indexes.values()
    }

    pub fn create_view(&mut self, view: ViewDef) -> Result<(), CatalogError> {
        if view.name.is_empty() {
            return Err(CatalogError::InvalidTable(
                "view name must be non-empty".to_string(),
            ));
        }
        if self.tables.contains_key(&view.name) || self.views.contains_key(&view.name) {
            return Err(CatalogError::DuplicateView(view.name));
        }
        self.views.insert(view.name.clone(), view);
        self.changed();
        Ok(())
    }

    pub fn drop_view(&mut self, name: &str) -> Result<(), CatalogError> {
        if self.views.remove(name).is_none() {
            return Err(CatalogError::UnknownView(name.to_string()));
        }
        self.changed();
        Ok(())
    }

    /// Replace the synthesized `sqlite_master` shim rows with verbatim rows
    /// read from a source database. Pass an empty list to go back to the
    /// synthesized rows.
    pub fn set_sqlite_master_rows(&mut self, rows: Vec<Vec<Value>>) {
        self.master_rows = if rows.is_empty() { None } else { Some(rows) };
    }

    /// Synthesized `sqlite_master` rows (type, name, tbl_name, rootpage, sql)
    /// over the catalog's tables, indexes and views for the compatibility shim,
    /// or the verbatim rows installed with [`Catalog::set_sqlite_master_rows`].
    pub fn sqlite_master_rows(&self) -> Vec<Vec<Value>> {
        if let Some(rows) = &self.master_rows {
            return rows.clone();
        }
        let mut rows = Vec::new();
        for definition in self.tables.values() {
            let columns: Vec<String> = definition
                .columns
                .iter()
                .map(|column| {
                    let mut text = format!("{} {}", column.name, column.ty);
                    if !column.nullable {
                        text.push_str(" NOT NULL");
                    }
                    text
                })
                .collect();
            let options = self.table_options(&definition.name);
            let mut sql = format!(
                "CREATE {}TABLE {} ({})",
                if options.temporary { "TEMP " } else { "" },
                definition.name,
                columns.join(", ")
            );
            if options.without_rowid {
                sql.push_str(" WITHOUT ROWID");
            }
            if options.strict {
                sql.push_str(", STRICT");
            }
            rows.push(vec![
                Value::Text("table".to_string()),
                Value::Text(definition.name.clone()),
                Value::Text(definition.name.clone()),
                Value::Int(0),
                Value::Text(sql),
            ]);
        }
        for index in self.indexes.values() {
            let keys: Vec<String> = index
                .columns
                .iter()
                .enumerate()
                .map(|(position, column)| match &index.collations[position] {
                    Some(collation) => format!("{column} COLLATE {collation}"),
                    None => column.clone(),
                })
                .collect();
            let sql = format!(
                "CREATE {}INDEX {} ON {} ({})",
                if index.kind == IndexKind::Unique { "UNIQUE " } else { "" },
                index.name,
                index.table,
                keys.join(", ")
            );
            rows.push(vec![
                Value::Text("index".to_string()),
                Value::Text(index.name.clone()),
                Value::Text(index.table.clone()),
                Value::Int(0),
                Value::Text(sql),
            ]);
        }
        for view in self.views.values() {
            let columns = if view.columns.is_empty() {
                String::new()
            } else {
                format!(" ({})", view.columns.join(", "))
            };
            rows.push(vec![
                Value::Text("view".to_string()),
                Value::Text(view.name.clone()),
                Value::Text(view.name.clone()),
                Value::Int(0),
                Value::Text(format!("CREATE VIEW {}{columns}", view.name)),
            ]);
        }
        rows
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
        self.create_table_with(table, TableSchema::default(), BTreeMap::new())
    }

    /// Create a table together with its recorded DDL options, table constraints
    /// and per-column constraint metadata. Validation refuses what SQLite
    /// refuses for the represented shapes (more than one primary key, WITHOUT
    /// ROWID without a primary key, STRICT column types outside the STRICT set).
    pub fn create_table_with(
        &mut self,
        mut table: TableDef,
        schema: TableSchema,
        column_constraints: BTreeMap<String, ColumnConstraintMeta>,
    ) -> Result<(), CatalogError> {
        validate_table(&table)?;
        if self.tables.contains_key(&table.name) {
            return Err(CatalogError::DuplicateTable(table.name));
        }
        for name in column_constraints.keys() {
            if !table.columns.iter().any(|column| &column.name == name) {
                return Err(CatalogError::InvalidTable(format!(
                    "column constraint names unknown column {name}"
                )));
            }
        }
        validate_schema(&table, &schema, &column_constraints)?;
        if schema.options.without_rowid {
            let primary: Vec<String> = primary_key_columns(&schema.constraints, &column_constraints);
            for column in &mut table.columns {
                if primary.iter().any(|name| name == &column.name) {
                    column.nullable = false;
                }
            }
        }
        let name = table.name.clone();
        self.tables.insert(name.clone(), table);
        self.schemas.insert(name.clone(), schema);
        if !column_constraints.is_empty() {
            self.column_constraints.insert(name, column_constraints);
        }
        self.changed();
        Ok(())
    }

    /// The recorded DDL metadata for a table, or the default (no options,
    /// no constraints) when the table was created through the plain API.
    pub fn table_schema(&self, table: &str) -> Option<&TableSchema> {
        self.schemas.get(table)
    }

    pub fn table_options(&self, table: &str) -> TableOptions {
        self.schemas
            .get(table)
            .map(|schema| schema.options)
            .unwrap_or_default()
    }

    pub fn table_constraints(&self, table: &str) -> &[TableConstraintDef] {
        self.schemas
            .get(table)
            .map(|schema| schema.constraints.as_slice())
            .unwrap_or(&[])
    }

    pub fn column_constraints(
        &self,
        table: &str,
        column: &str,
    ) -> Option<&ColumnConstraintMeta> {
        self.column_constraints.get(table)?.get(column)
    }

    pub fn add_column(&mut self, table: &str, column: ColumnDef) -> Result<(), CatalogError> {
        self.add_column_with(table, column, ColumnConstraintMeta::default())
    }

    /// ALTER TABLE ADD COLUMN: like SQLite, a new column cannot be PRIMARY KEY
    /// or UNIQUE, NOT NULL needs a non-NULL default, and STRICT tables accept
    /// only the STRICT type set.
    pub fn add_column_with(
        &mut self,
        table: &str,
        column: ColumnDef,
        constraints: ColumnConstraintMeta,
    ) -> Result<(), CatalogError> {
        if column.name.is_empty() || column.ty.is_empty() {
            return Err(CatalogError::InvalidTable(
                "column name and type must be non-empty".to_string(),
            ));
        }
        if constraints.primary_key {
            return Err(CatalogError::InvalidTable(
                "cannot add a PRIMARY KEY column".to_string(),
            ));
        }
        if constraints.unique {
            return Err(CatalogError::InvalidTable(
                "cannot add a UNIQUE column".to_string(),
            ));
        }
        if !column.nullable && constraints.default.is_none() {
            return Err(CatalogError::InvalidTable(
                "cannot add a NOT NULL column with default value NULL".to_string(),
            ));
        }
        if self.table_options(table).strict && !strict_type_allowed(&column.ty) {
            return Err(CatalogError::InvalidTable(format!(
                "STRICT table column {} has non-STRICT type {}",
                column.name, column.ty
            )));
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
        let name = column.name.clone();
        definition.columns.push(column);
        if !constraints.is_default() {
            self.column_constraints
                .entry(table.to_string())
                .or_default()
                .insert(name, constraints);
        }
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
        if let Some(schema) = self.schemas.remove(old) {
            self.schemas.insert(new.to_string(), schema);
        }
        if let Some(columns) = self.column_constraints.remove(old) {
            self.column_constraints.insert(new.to_string(), columns);
        }
        self.changed();
        Ok(())
    }

    /// ALTER TABLE RENAME COLUMN: rename the column and carry every dependent
    /// index, constraint and schema expression with it.
    pub fn rename_column(&mut self, table: &str, old: &str, new: &str) -> Result<(), CatalogError> {
        if new.is_empty() {
            return Err(CatalogError::InvalidTable(
                "column name must be non-empty".to_string(),
            ));
        }
        let definition = self
            .tables
            .get(table)
            .ok_or_else(|| CatalogError::UnknownTable(table.to_string()))?;
        if !definition.columns.iter().any(|column| column.name == old) {
            return Err(CatalogError::UnknownColumn {
                table: table.to_string(),
                column: old.to_string(),
            });
        }
        if old == new {
            return Ok(());
        }
        if definition.columns.iter().any(|column| column.name == new) {
            return Err(CatalogError::DuplicateColumn {
                table: table.to_string(),
                column: new.to_string(),
            });
        }
        let definition = self.tables.get_mut(table).unwrap();
        for column in &mut definition.columns {
            if column.name == old {
                column.name = new.to_string();
            }
        }
        if let Some(columns) = self.column_constraints.get_mut(table) {
            if let Some(meta) = columns.remove(old) {
                columns.insert(new.to_string(), meta);
            }
            for meta in columns.values_mut() {
                rename_meta_references(meta, table, old, new, true);
            }
        }
        if let Some(schema) = self.schemas.get_mut(table) {
            for constraint in &mut schema.constraints {
                rename_constraint_columns(constraint, table, old, new, true);
            }
        }
        for index in self.indexes.values_mut() {
            if index.table != table {
                continue;
            }
            for key in &mut index.columns {
                *key = rename_identifier_in_sql(key, old, new);
            }
            if let Some(predicate) = &mut index.predicate {
                *predicate = rename_identifier_in_sql(predicate, old, new);
            }
        }
        let other_tables: Vec<String> = self
            .tables
            .keys()
            .filter(|name| name.as_str() != table)
            .cloned()
            .collect();
        for other in other_tables {
            if let Some(columns) = self.column_constraints.get_mut(&other) {
                for meta in columns.values_mut() {
                    rename_meta_references(meta, table, old, new, false);
                }
            }
            if let Some(schema) = self.schemas.get_mut(&other) {
                for constraint in &mut schema.constraints {
                    rename_constraint_columns(constraint, table, old, new, false);
                }
            }
        }
        self.changed();
        Ok(())
    }

    /// ALTER TABLE DROP COLUMN: remove the column and its metadata, refusing
    /// what SQLite refuses (PRIMARY KEY/UNIQUE, indexed, CHECK, generated,
    /// foreign key, last column).
    pub fn drop_column(&mut self, table: &str, column: &str) -> Result<(), CatalogError> {
        let definition = self
            .tables
            .get(table)
            .ok_or_else(|| CatalogError::UnknownTable(table.to_string()))?;
        if !definition.columns.iter().any(|existing| existing.name == column) {
            return Err(CatalogError::UnknownColumn {
                table: table.to_string(),
                column: column.to_string(),
            });
        }
        if definition.columns.len() <= 1 {
            return Err(CatalogError::InvalidTable(format!(
                "cannot drop the last column of table {table}"
            )));
        }
        if let Some(meta) = self.column_constraints(table, column) {
            if meta.primary_key {
                return Err(CatalogError::InvalidTable(format!(
                    "cannot drop column {column}: PRIMARY KEY"
                )));
            }
            if meta.unique {
                return Err(CatalogError::InvalidTable(format!(
                    "cannot drop column {column}: UNIQUE"
                )));
            }
        }
        if let Some(columns) = self.column_constraints.get(table) {
            for (name, meta) in columns {
                if name == column {
                    continue;
                }
                if let Some(check) = &meta.check {
                    if sql_mentions_identifier(check, column) {
                        return Err(CatalogError::InvalidTable(format!(
                            "cannot drop column {column}: referenced by CHECK on {name}"
                        )));
                    }
                }
                if let Some(generated) = &meta.generated {
                    if sql_mentions_identifier(&generated.expr, column) {
                        return Err(CatalogError::InvalidTable(format!(
                            "cannot drop column {column}: used by generated column {name}"
                        )));
                    }
                }
            }
        }
        if let Some(schema) = self.schemas.get(table) {
            for constraint in &schema.constraints {
                if let Some(reason) = constraint_column_dependency(constraint, column) {
                    return Err(CatalogError::InvalidTable(format!(
                        "cannot drop column {column}: {reason}"
                    )));
                }
                if constraint_references_column(constraint, table, column) {
                    return Err(CatalogError::InvalidTable(format!(
                        "cannot drop column {column}: referenced by FOREIGN KEY"
                    )));
                }
            }
        }
        for index in self.indexes_for(table) {
            if index
                .columns
                .iter()
                .any(|key| sql_mentions_identifier(key, column))
            {
                return Err(CatalogError::InvalidTable(format!(
                    "cannot drop column {column}: indexed by {}",
                    index.name
                )));
            }
            if let Some(predicate) = &index.predicate {
                if sql_mentions_identifier(predicate, column) {
                    return Err(CatalogError::InvalidTable(format!(
                        "cannot drop column {column}: partial index {} predicate",
                        index.name
                    )));
                }
            }
        }
        let other_tables: Vec<String> = self
            .tables
            .keys()
            .filter(|name| name.as_str() != table)
            .cloned()
            .collect();
        for other in other_tables {
            if let Some(columns) = self.column_constraints.get(&other) {
                for meta in columns.values() {
                    if let Some(reference) = &meta.references {
                        if reference.table == table
                            && reference.columns.iter().any(|name| name == column)
                        {
                            return Err(CatalogError::InvalidTable(format!(
                                "cannot drop column {column}: referenced by foreign key on {other}"
                            )));
                        }
                    }
                }
            }
            if let Some(schema) = self.schemas.get(&other) {
                for constraint in &schema.constraints {
                    if constraint_references_column(constraint, table, column) {
                        return Err(CatalogError::InvalidTable(format!(
                            "cannot drop column {column}: referenced by foreign key on {other}"
                        )));
                    }
                }
            }
        }
        let definition = self.tables.get_mut(table).unwrap();
        definition.columns.retain(|existing| existing.name != column);
        if let Some(columns) = self.column_constraints.get_mut(table) {
            columns.remove(column);
        }
        self.changed();
        Ok(())
    }

    pub fn drop_table(&mut self, name: &str) -> Result<(), CatalogError> {
        if self.tables.remove(name).is_none() {
            return Err(CatalogError::UnknownTable(name.to_string()));
        }
        self.schemas.remove(name);
        self.column_constraints.remove(name);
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

fn rename_meta_references(
    meta: &mut ColumnConstraintMeta,
    table: &str,
    old: &str,
    new: &str,
    own_table: bool,
) {
    if own_table {
        if let Some(check) = &meta.check {
            meta.check = Some(rename_identifier_in_sql(check, old, new));
        }
        if let Some(generated) = &mut meta.generated {
            generated.expr = rename_identifier_in_sql(&generated.expr, old, new);
        }
    }
    if let Some(reference) = &mut meta.references {
        if reference.table == table {
            for name in reference.columns.iter_mut() {
                if name == old {
                    *name = new.to_string();
                }
            }
        }
    }
}

fn rename_constraint_columns(
    constraint: &mut TableConstraintDef,
    table: &str,
    old: &str,
    new: &str,
    own_columns: bool,
) {
    match constraint {
        TableConstraintDef::PrimaryKey(keys) | TableConstraintDef::Unique(keys) => {
            if own_columns {
                for key in keys {
                    key.column = rename_identifier_in_sql(&key.column, old, new);
                }
            }
        }
        TableConstraintDef::Check(text) => {
            if own_columns {
                *text = rename_identifier_in_sql(text, old, new);
            }
        }
        TableConstraintDef::ForeignKey { columns, references } => {
            if own_columns {
                for name in columns.iter_mut() {
                    if name == old {
                        *name = new.to_string();
                    }
                }
            }
            if references.table == table {
                for name in references.columns.iter_mut() {
                    if name == old {
                        *name = new.to_string();
                    }
                }
            }
        }
        TableConstraintDef::Named { inner, .. } => {
            rename_constraint_columns(inner, table, old, new, own_columns);
        }
    }
}

fn constraint_column_dependency(constraint: &TableConstraintDef, column: &str) -> Option<String> {
    match constraint {
        TableConstraintDef::PrimaryKey(keys) => keys
            .iter()
            .find(|key| sql_mentions_identifier(&key.column, column))
            .map(|_| "PRIMARY KEY".to_string()),
        TableConstraintDef::Unique(keys) => keys
            .iter()
            .find(|key| sql_mentions_identifier(&key.column, column))
            .map(|_| "UNIQUE".to_string()),
        TableConstraintDef::Check(text) => sql_mentions_identifier(text, column)
            .then(|| "CHECK constraint".to_string()),
        TableConstraintDef::ForeignKey { columns, .. } => columns
            .iter()
            .find(|name| name.as_str() == column)
            .map(|_| "FOREIGN KEY".to_string()),
        TableConstraintDef::Named { inner, .. } => constraint_column_dependency(inner, column),
    }
}

fn constraint_references_column(constraint: &TableConstraintDef, table: &str, column: &str) -> bool {
    match constraint {
        TableConstraintDef::ForeignKey { references, .. } => {
            references.table == table && references.columns.iter().any(|name| name == column)
        }
        TableConstraintDef::Named { inner, .. } => {
            constraint_references_column(inner, table, column)
        }
        _ => false,
    }
}

fn rename_identifier_in_sql(text: &str, old: &str, new: &str) -> String {
    map_sql_identifiers(text, old, new).0
}

fn sql_mentions_identifier(text: &str, name: &str) -> bool {
    map_sql_identifiers(text, name, name).1
}

/// Replace identifier tokens equal to `old` with `new`, skipping string
/// literals, quoted identifiers (rewritten in place) and document path keys
/// (`doc->$.key`). Returns the rewritten text and whether a token matched.
fn map_sql_identifiers(text: &str, old: &str, new: &str) -> (String, bool) {
    if old.is_empty() {
        return (text.to_string(), false);
    }
    let chars: Vec<char> = text.chars().collect();
    let mut out = String::with_capacity(text.len());
    let mut found = false;
    let mut i = 0usize;
    let mut prev_nonspace: Option<char> = None;
    while i < chars.len() {
        let c = chars[i];
        if c == '\'' {
            let start = i;
            i += 1;
            while i < chars.len() {
                if chars[i] == '\'' {
                    i += 1;
                    if i < chars.len() && chars[i] == '\'' {
                        i += 1;
                        continue;
                    }
                    break;
                }
                i += 1;
            }
            out.extend(&chars[start..i]);
            prev_nonspace = Some('\'');
            continue;
        }
        if c == '"' || c == '`' || c == '[' {
            let close = if c == '[' { ']' } else { c };
            let start = i;
            i += 1;
            let mut inner = String::new();
            while i < chars.len() {
                let ch = chars[i];
                i += 1;
                if ch == close {
                    if close != ']' && i < chars.len() && chars[i] == close {
                        inner.push(ch);
                        i += 1;
                        continue;
                    }
                    break;
                }
                inner.push(ch);
            }
            if inner.eq_ignore_ascii_case(old) {
                out.push(c);
                out.push_str(new);
                out.push(close);
                found = true;
            } else {
                out.extend(&chars[start..i]);
            }
            prev_nonspace = Some(close);
            continue;
        }
        if c.is_ascii_alphabetic() || c == '_' {
            let start = i;
            i += 1;
            while i < chars.len() && (chars[i].is_ascii_alphanumeric() || chars[i] == '_') {
                i += 1;
            }
            let token: String = chars[start..i].iter().collect();
            let preceded_by_path = matches!(prev_nonspace, Some('.') | Some('$'));
            if !preceded_by_path && token.eq_ignore_ascii_case(old) {
                out.push_str(new);
                found = true;
            } else {
                out.push_str(&token);
            }
            prev_nonspace = token.chars().last();
            continue;
        }
        out.push(c);
        if !c.is_whitespace() {
            prev_nonspace = Some(c);
        }
        i += 1;
    }
    (out, found)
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

fn strict_type_allowed(ty: &str) -> bool {
    matches!(
        ty.trim().to_ascii_uppercase().as_str(),
        "INT" | "INTEGER" | "REAL" | "TEXT" | "BLOB" | "ANY"
    )
}

fn primary_key_columns(
    constraints: &[TableConstraintDef],
    columns: &BTreeMap<String, ColumnConstraintMeta>,
) -> Vec<String> {
    let mut keys: Vec<String> = columns
        .iter()
        .filter(|(_, meta)| meta.primary_key)
        .map(|(name, _)| name.clone())
        .collect();
    for constraint in constraints {
        if let TableConstraintDef::PrimaryKey(indexed) = constraint {
            for key in indexed {
                keys.push(key.column.clone());
            }
        }
    }
    keys
}

fn validate_constraint(db_table: &TableDef, constraint: &TableConstraintDef, primary_keys: &mut usize) -> Result<(), CatalogError> {
    let has_column = |name: &str| db_table.columns.iter().any(|column| column.name == name);
    match constraint {
        TableConstraintDef::PrimaryKey(keys) => {
            *primary_keys += 1;
            for key in keys {
                if !has_column(&key.column) {
                    return Err(CatalogError::UnknownColumn {
                        table: db_table.name.clone(),
                        column: key.column.clone(),
                    });
                }
            }
        }
        TableConstraintDef::Unique(keys) => {
            for key in keys {
                if !has_column(&key.column) {
                    return Err(CatalogError::UnknownColumn {
                        table: db_table.name.clone(),
                        column: key.column.clone(),
                    });
                }
            }
        }
        TableConstraintDef::Check(_) => {}
        TableConstraintDef::ForeignKey { columns, references } => {
            for column in columns {
                if !has_column(column) {
                    return Err(CatalogError::UnknownColumn {
                        table: db_table.name.clone(),
                        column: column.clone(),
                    });
                }
            }
            if references.table.is_empty() || references.columns.is_empty() {
                return Err(CatalogError::InvalidTable(
                    "FOREIGN KEY REFERENCES needs a target table and column".to_string(),
                ));
            }
        }
        TableConstraintDef::Named { inner, .. } => validate_constraint(db_table, inner, primary_keys)?,
    }
    Ok(())
}

fn validate_schema(
    db_table: &TableDef,
    schema: &TableSchema,
    column_constraints: &BTreeMap<String, ColumnConstraintMeta>,
) -> Result<(), CatalogError> {
    let mut primary_keys = 0usize;
    for (column, meta) in column_constraints {
        if meta.primary_key {
            primary_keys += 1;
            if meta.autoincrement {
                let ty = db_table
                    .columns
                    .iter()
                    .find(|column_def| &column_def.name == column)
                    .map(|column_def| column_def.ty.as_str())
                    .unwrap_or("");
                if !ty.eq_ignore_ascii_case("INTEGER") || meta.primary_key_desc {
                    return Err(CatalogError::InvalidTable(format!(
                        "AUTOINCREMENT is only allowed on an INTEGER PRIMARY KEY column ({column})"
                    )));
                }
            }
        }
    }
    for constraint in &schema.constraints {
        validate_constraint(db_table, constraint, &mut primary_keys)?;
    }
    if primary_keys > 1 {
        return Err(CatalogError::InvalidTable(
            "table has more than one primary key".to_string(),
        ));
    }
    if schema.options.without_rowid && primary_keys == 0 {
        return Err(CatalogError::InvalidTable(
            "PRIMARY KEY missing on a WITHOUT ROWID table".to_string(),
        ));
    }
    if schema.options.strict {
        for column in &db_table.columns {
            if !strict_type_allowed(&column.ty) {
                return Err(CatalogError::InvalidTable(format!(
                    "STRICT table column {} has non-STRICT type {}",
                    column.name, column.ty
                )));
            }
        }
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
    fn records_table_options_constraints_and_column_meta() {
        let mut catalog = Catalog::new();
        let mut table = table();
        table.name = "docs".to_string();
        let mut meta = BTreeMap::new();
        meta.insert(
            "a".to_string(),
            ColumnConstraintMeta {
                primary_key: true,
                autoincrement: true,
                default: Some("0".to_string()),
                ..ColumnConstraintMeta::default()
            },
        );
        meta.insert(
            "c".to_string(),
            ColumnConstraintMeta {
                unique: true,
                collate: Some("NOCASE".to_string()),
                check: Some("length(c) > 0".to_string()),
                references: Some(ForeignKeyRefDef {
                    table: "items".to_string(),
                    columns: vec!["a".to_string()],
                    on_delete: Some("CASCADE".to_string()),
                    on_update: None,
                }),
                ..ColumnConstraintMeta::default()
            },
        );
        let schema = TableSchema {
            options: TableOptions { temporary: true, without_rowid: false, strict: false },
            constraints: vec![TableConstraintDef::Check("a >= 0".to_string())],
        };
        catalog.create_table_with(table, schema, meta).unwrap();
        (assert_eq!(catalog.table_options("docs").temporary, true));
        assert_eq!(catalog.table_constraints("docs").len(), 1);
        let a = catalog.column_constraints("docs", "a").unwrap();
        assert!(a.primary_key && a.autoincrement);
        assert_eq!(a.default.as_deref(), Some("0"));
        let c = catalog.column_constraints("docs", "c").unwrap();
        assert!(c.unique);
        assert_eq!(c.collate.as_deref(), Some("NOCASE"));
        assert_eq!(c.references.as_ref().unwrap().on_delete.as_deref(), Some("CASCADE"));

        catalog.rename_table("docs", "docs2").unwrap();
        assert!(catalog.table_schema("docs").is_none());
        assert!(catalog.table_schema("docs2").is_some());
        assert!(catalog.column_constraints("docs2", "a").is_some());
        catalog.drop_table("docs2").unwrap();
        assert!(catalog.table_schema("docs2").is_none());
        assert!(catalog.column_constraints("docs2", "a").is_none());
    }

    #[test]
    fn without_rowid_strict_and_primary_key_shapes_validate() {
        let definition = || TableDef {
            name: "strict_items".to_string(),
            columns: vec![
                ColumnDef { name: "id".to_string(), ty: "INTEGER".to_string(), nullable: true },
                ColumnDef { name: "doc".to_string(), ty: "TEXT".to_string(), nullable: true },
            ],
        };
        let mut catalog = Catalog::new();
        let mut meta = BTreeMap::new();
        meta.insert("id".to_string(), ColumnConstraintMeta { primary_key: true, ..Default::default() });
        let schema = TableSchema {
            options: TableOptions { temporary: false, without_rowid: true, strict: true },
            constraints: Vec::new(),
        };
        catalog.create_table_with(definition(), schema, meta).unwrap();
        let stored = catalog.table("strict_items").unwrap();
        assert!(!stored.columns[0].nullable, "WITHOUT ROWID primary keys are NOT NULL");
        assert!(catalog.table_options("strict_items").without_rowid);
        assert!(catalog.table_options("strict_items").strict);

        let mut bad_strict = Catalog::new();
        let mut bad = definition();
        bad.name = "bad".to_string();
        bad.columns[1].ty = "VARCHAR(20)".to_string();
        let err = bad_strict
            .create_table_with(bad, TableSchema { options: TableOptions { strict: true, ..Default::default() }, constraints: Vec::new() }, BTreeMap::new())
            .unwrap_err();
        assert_eq!(err.code(), "CATALOG_INVALID_TABLE");

        let mut no_pk = Catalog::new();
        let err = no_pk
            .create_table_with(definition(), TableSchema { options: TableOptions { without_rowid: true, ..Default::default() }, constraints: Vec::new() }, BTreeMap::new())
            .unwrap_err();
        assert!(format!("{err}").contains("WITHOUT ROWID"));

        let mut two_pk = Catalog::new();
        let mut meta = BTreeMap::new();
        meta.insert("id".to_string(), ColumnConstraintMeta { primary_key: true, ..Default::default() });
        let schema = TableSchema {
            options: TableOptions::default(),
            constraints: vec![TableConstraintDef::PrimaryKey(vec![IndexedKeyDef {
                column: "doc".to_string(),
                collate: None,
                descending: false,
            }])],
        };
        let err = two_pk.create_table_with(definition(), schema, meta).unwrap_err();
        assert!(format!("{err}").contains("one primary key"));

        let mut add = Catalog::new();
        add.create_table(definition()).unwrap();
        let bad_add = add
            .add_column_with(
                "strict_items",
                ColumnDef { name: "extra".to_string(), ty: "INTEGER".to_string(), nullable: false },
                ColumnConstraintMeta::default(),
            )
            .unwrap_err();
        assert!(format!("{bad_add}").contains("NOT NULL"));
        let pk_add = add
            .add_column_with(
                "strict_items",
                ColumnDef { name: "extra".to_string(), ty: "INTEGER".to_string(), nullable: true },
                ColumnConstraintMeta { primary_key: true, ..Default::default() },
            )
            .unwrap_err();
        assert!(format!("{pk_add}").contains("PRIMARY KEY"));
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

    #[test]
    fn verbatim_sqlite_master_rows_replace_the_synthesized_shim() {
        let mut catalog = Catalog::new();
        catalog.create_table(table()).unwrap();
        let synthesized = catalog.sqlite_master_rows();
        assert_eq!(synthesized.len(), 1);
        assert_eq!(synthesized[0][0], Value::Text("table".to_string()));

        // Source rows include sqlite_autoindex entries (NULL sql) and internal
        // or virtual tables the catalog does not model as TableDefs.
        catalog.set_sqlite_master_rows(vec![
            vec![
                Value::Text("table".to_string()),
                Value::Text("items".to_string()),
                Value::Text("items".to_string()),
                Value::Int(2),
                Value::Text("CREATE TABLE items (id INTEGER PRIMARY KEY)".to_string()),
            ],
            vec![
                Value::Text("index".to_string()),
                Value::Text("sqlite_autoindex_items_1".to_string()),
                Value::Text("items".to_string()),
                Value::Int(3),
                Value::Null,
            ],
            vec![
                Value::Text("table".to_string()),
                Value::Text("sqlite_sequence".to_string()),
                Value::Text("sqlite_sequence".to_string()),
                Value::Int(4),
                Value::Text("CREATE TABLE sqlite_sequence(name,seq)".to_string()),
            ],
        ]);
        let rows = catalog.sqlite_master_rows();
        assert_eq!(rows.len(), 3);
        assert_eq!(rows[1][4], Value::Null);
        assert_eq!(rows[2][1], Value::Text("sqlite_sequence".to_string()));

        catalog.set_sqlite_master_rows(Vec::new());
        assert_eq!(catalog.sqlite_master_rows(), synthesized);
    }
}
