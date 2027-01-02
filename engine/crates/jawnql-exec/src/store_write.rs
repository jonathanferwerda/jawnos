//! Storage-backed CRUD writes: compile planner INSERT/UPDATE/DELETE plans
//! and apply them to a committed `jawnql-storage` table directory.
//!
//! The caller owns the directory page and the transaction: the `compile_*`
//! functions validate a plan against the planner catalog, the `apply_*`
//! functions (and the direct typed [`insert_rows`], [`update_table`] and
//! [`delete_from_table`] API, which needs no SQL) stage the rows with
//! `table_insert` / `table_update` / `table_delete` and return the new
//! directory page, and the caller commits as usual.
//!
//! Rows place by column name, an omitted column is SQL NULL (refused when the
//! column is NOT NULL), and every planner value must have a SQLite storage
//! class. UPDATE and DELETE walk the table's current row pages from its
//! directory segment ([`table_row_pages`] mirrors the documented storage
//! directory layout: a little-endian `u32` count then that many `u64` row
//! pages); a caller-maintained B-tree index that holds old row pages needs a
//! rebuild after a write.

use jawnql_planner::catalog::Catalog;
use jawnql_planner::{ConflictPolicy, Expr as PlanExpr, Plan as PlanNode};
use jawnql_storage::catalog::TableDef as StorageTableDef;
use jawnql_storage::Store;
use jawnql_types::Value as PlanValue;

use crate::planner::{compile_expr, convert_value};
use crate::store_scan::convert_row;
use crate::{eval_expr_ctx, resolve_param, Bindings, ExecError, Expr, Value};

/// A compiled INSERT: the storage table it names and the rows to write.
#[derive(Debug, Clone, PartialEq)]
pub struct CompiledInsert {
    pub table: String,
    /// One storage row per planner row: `None` is SQL NULL.
    pub rows: Vec<Vec<Option<PlanValue>>>,
    /// `OR REPLACE` / `OR IGNORE` / default ABORT (job 00001292).
    pub conflict: ConflictPolicy,
    /// UNIQUE/PRIMARY KEY column sets from the planner catalog; a NULL in any
    /// key column does not conflict (SQLite treats NULLs as distinct).
    pub unique_keys: Vec<Vec<usize>>,
    /// Compiled `RETURNING` output expressions over the stored row, in order.
    pub returning: Vec<Expr>,
}

/// A compiled UPDATE: the table it names, the literal assignments by column
/// name and the optional predicate (resolved against the storage layout when
/// applied).
#[derive(Debug, Clone, PartialEq)]
pub struct CompiledUpdate {
    pub table: String,
    pub assignments: Vec<(String, PlanValue)>,
    pub predicate: Option<PlanExpr>,
    /// `OR REPLACE` / `OR IGNORE` / default ABORT (job 00001292).
    pub conflict: ConflictPolicy,
    /// UNIQUE/PRIMARY KEY column sets for conflict detection (job 00001292).
    pub unique_keys: Vec<Vec<usize>>,
    /// Compiled `RETURNING` output expressions over the updated row, in order.
    pub returning: Vec<Expr>,
}

/// A compiled DELETE: the table it names and the optional predicate.
#[derive(Debug, Clone, PartialEq)]
pub struct CompiledDelete {
    pub table: String,
    pub predicate: Option<PlanExpr>,
    /// Compiled `RETURNING` output expressions over the deleted row, in order.
    pub returning: Vec<Expr>,
}

/// Compile a planner INSERT plan against the planner catalog.
pub fn compile_insert(plan: &PlanNode, catalog: &Catalog) -> Result<CompiledInsert, ExecError> {
    compile_insert_with_bindings(plan, catalog, &Bindings::default())
}

/// Compile an INSERT plan with positional/named parameter bindings for its
/// VALUES expressions. An `INSERT ... SELECT` source has no rows here because
/// the query needs the storage sources; use [`apply_insert_plan`] or
/// [`compile_insert_select`] for that form (job 00001295).
pub fn compile_insert_with_bindings(
    plan: &PlanNode,
    catalog: &Catalog,
    bindings: &Bindings,
) -> Result<CompiledInsert, ExecError> {
    let PlanNode::Insert {
        table,
        columns,
        source,
        conflict,
        returning,
    } = plan
    else {
        return Err(ExecError::UnsupportedPlan(
            "only INSERT plans are storage writes".to_string(),
        ));
    };
    let definition = catalog
        .table(table)
        .ok_or_else(|| ExecError::UnknownTable(table.clone()))?;
    let targets = insert_targets(columns, definition)?;
    let compiled = match source {
        jawnql_planner::InsertSource::Values(rows) => {
            let mut compiled = Vec::with_capacity(rows.len());
            for row in rows {
                if row.len() != targets.len() {
                    return Err(ExecError::InvalidRow(format!(
                        "table {table} row has {} values for {} target columns",
                        row.len(),
                        targets.len()
                    )));
                }
                let mut storage_row: Vec<Option<PlanValue>> = vec![None; definition.columns.len()];
                for (value_expr, position) in row.iter().zip(&targets) {
                    let value = dml_value(value_expr, bindings)?;
                    storage_row[*position] = match value {
                        PlanValue::Null => None,
                        other => Some(other),
                    };
                }
                validate_insert_row(table, definition, &storage_row)?;
                compiled.push(storage_row);
            }
            compiled
        }
        jawnql_planner::InsertSource::DefaultValues => {
            let row = default_row(catalog, table, definition)?;
            validate_insert_row(table, definition, &row)?;
            vec![row]
        }
        jawnql_planner::InsertSource::Select(_) => {
            return Err(ExecError::UnsupportedPlan(format!(
                "INSERT into {table} selects its rows: materialize the SELECT first"
            )));
        }
    };
    Ok(CompiledInsert {
        table: table.clone(),
        rows: compiled,
        conflict: *conflict,
        unique_keys: conflict_key_sets(catalog, table, &definition.columns),
        returning: compile_returning(returning, definition)?,
    })
}

/// The storage column positions an INSERT's column list assigns, in order
/// (all columns when the list is omitted).
fn insert_targets(
    columns: &[String],
    definition: &jawnql_planner::TableDef,
) -> Result<Vec<usize>, ExecError> {
    let mut targets: Vec<usize> = Vec::new();
    if columns.is_empty() {
        targets = (0..definition.columns.len()).collect();
    } else {
        for column in columns {
            let position = definition
                .columns
                .iter()
                .position(|candidate| &candidate.name == column)
                .ok_or_else(|| ExecError::UnknownColumn(column.clone()))?;
            if targets.contains(&position) {
                return Err(ExecError::InvalidRow(format!(
                    "column {column} is assigned twice"
                )));
            }
            targets.push(position);
        }
    }
    Ok(targets)
}

/// Validate one INSERT row against the table definition: NOT NULL columns
/// need a value and each value must have a SQLite storage class.
fn validate_insert_row(
    table: &str,
    definition: &jawnql_planner::TableDef,
    row: &[Option<PlanValue>],
) -> Result<(), ExecError> {
    for (position, column) in definition.columns.iter().enumerate() {
        match &row[position] {
            None if !column.nullable => {
                return Err(ExecError::InvalidRow(format!(
                    "column {} of table {table} is NOT NULL",
                    column.name
                )));
            }
            Some(value) => {
                convert_value(value)?;
            }
            None => {}
        }
    }
    Ok(())
}

/// `INSERT ... DEFAULT VALUES` fills one row from the catalog's recorded
/// column defaults (job 00001295): a column with a constant default takes it,
/// every other column is NULL. A default that needs expression evaluation is
/// refused by name rather than silently stored as NULL.
fn default_row(
    catalog: &Catalog,
    table: &str,
    definition: &jawnql_planner::TableDef,
) -> Result<Vec<Option<PlanValue>>, ExecError> {
    let mut row: Vec<Option<PlanValue>> = vec![None; definition.columns.len()];
    for (position, column) in definition.columns.iter().enumerate() {
        let Some(text) = catalog
            .column_constraints(table, &column.name)
            .and_then(|meta| meta.default.as_deref())
        else {
            continue;
        };
        let Some(value) = jawnql_planner::lowering::lower_default_literal(text) else {
            return Err(ExecError::UnsupportedPlan(format!(
                "DEFAULT expression for {table}.{} ({text}) is not a constant literal",
                column.name
            )));
        };
        row[position] = match value {
            PlanValue::Null => None,
            other => Some(other),
        };
    }
    Ok(row)
}

/// Convert a SELECT result value to the planner's storage value: the SELECT
/// runs on the executor's SQLite-class `Value`, storage rows use the planner's.
fn storage_value(value: &Value) -> Result<PlanValue, ExecError> {
    Ok(match value {
        Value::Null => PlanValue::Null,
        Value::Int(number) => PlanValue::Int(*number),
        Value::Real(number) => PlanValue::Float(*number),
        Value::Text(text) => PlanValue::Text(text.clone()),
        Value::Blob(bytes) => PlanValue::Bytes(bytes.clone()),
        Value::RawText(_) => {
            return Err(ExecError::UnsupportedValue(
                "non-UTF-8 TEXT from a SELECT has no planner value".to_string(),
            ))
        }
    })
}

/// Compile an `INSERT ... SELECT` plan (job 00001295) from the query's
/// already-evaluated result rows. Each row maps onto the INSERT column list
/// exactly like a `VALUES` row.
pub fn compile_insert_select(
    plan: &PlanNode,
    catalog: &Catalog,
    select_rows: Vec<Vec<Value>>,
) -> Result<CompiledInsert, ExecError> {
    let PlanNode::Insert {
        table,
        columns,
        source,
        conflict,
        returning,
    } = plan
    else {
        return Err(ExecError::UnsupportedPlan(
            "only INSERT plans are storage writes".to_string(),
        ));
    };
    if !matches!(source, jawnql_planner::InsertSource::Select(_)) {
        return Err(ExecError::UnsupportedPlan(
            "compile_insert_select needs an INSERT ... SELECT plan".to_string(),
        ));
    }
    let definition = catalog
        .table(table)
        .ok_or_else(|| ExecError::UnknownTable(table.clone()))?;
    let targets = insert_targets(columns, definition)?;
    let mut compiled = Vec::with_capacity(select_rows.len());
    for row in &select_rows {
        if row.len() != targets.len() {
            return Err(ExecError::InvalidRow(format!(
                "table {table} row has {} values for {} target columns",
                row.len(),
                targets.len()
            )));
        }
        let mut storage_row: Vec<Option<PlanValue>> = vec![None; definition.columns.len()];
        for (value, position) in row.iter().zip(&targets) {
            let value = storage_value(value)?;
            storage_row[*position] = match value {
                PlanValue::Null => None,
                other => Some(other),
            };
        }
        validate_insert_row(table, definition, &storage_row)?;
        compiled.push(storage_row);
    }
    Ok(CompiledInsert {
        table: table.clone(),
        rows: compiled,
        conflict: *conflict,
        unique_keys: conflict_key_sets(catalog, table, &definition.columns),
        returning: compile_returning(returning, definition)?,
    })
}

/// Apply a planner INSERT plan to a storage table, executing an
/// `INSERT ... SELECT` source over `sources` first (job 00001295). The SELECT
/// reads the pre-insert snapshot, so `INSERT INTO t SELECT ... FROM t` cannot
/// see the rows it is itself inserting, matching SQLite. Returns the new
/// directory page and the `RETURNING` rows.
pub fn apply_insert_plan(
    plan: &PlanNode,
    catalog: &Catalog,
    store: &mut Store,
    definition: &StorageTableDef,
    directory_page: u64,
    sources: &[crate::store_scan::StorageSource<'_>],
    bindings: &Bindings,
) -> Result<(u64, Vec<Vec<Value>>), ExecError> {
    let compiled = match plan {
        PlanNode::Insert {
            source: jawnql_planner::InsertSource::Select(select),
            ..
        } => {
            let compiled_select = crate::planner::compile_plan(select, catalog)?;
            let rows = crate::store_scan::execute_over_storage_with_bindings(
                &compiled_select.plan,
                store,
                sources,
                bindings,
            )?;
            compile_insert_select(plan, catalog, rows)?
        }
        _ => compile_insert_with_bindings(plan, catalog, bindings)?,
    };
    apply_insert(store, definition, directory_page, &compiled)
}

/// Compile a planner UPDATE plan against the planner catalog.
pub fn compile_update(plan: &PlanNode, catalog: &Catalog) -> Result<CompiledUpdate, ExecError> {
    compile_update_with_bindings(plan, catalog, &Bindings::default())
}

/// Compile an UPDATE plan with parameter bindings for its assignments and
/// predicate.
pub fn compile_update_with_bindings(
    plan: &PlanNode,
    catalog: &Catalog,
    bindings: &Bindings,
) -> Result<CompiledUpdate, ExecError> {
    let PlanNode::Update {
        table,
        assignments,
        predicate,
        conflict,
        returning,
    } = plan
    else {
        return Err(ExecError::UnsupportedPlan(
            "only UPDATE plans are storage updates".to_string(),
        ));
    };
    let definition = catalog
        .table(table)
        .ok_or_else(|| ExecError::UnknownTable(table.clone()))?;
    let columns: Vec<(String, bool)> = definition
        .columns
        .iter()
        .map(|column| (column.name.clone(), column.nullable))
        .collect();
    let mut evaluated = Vec::with_capacity(assignments.len());
    for (name, expr) in assignments {
        evaluated.push((name.clone(), dml_value(expr, bindings)?));
    }
    check_assignments(table, &columns, &evaluated)?;
    Ok(CompiledUpdate {
        table: table.clone(),
        assignments: evaluated,
        predicate: predicate.clone(),
        conflict: *conflict,
        unique_keys: conflict_key_sets(catalog, table, &definition.columns),
        returning: compile_returning(returning, definition)?,
    })
}

fn dml_value(expr: &PlanExpr, bindings: &Bindings) -> Result<PlanValue, ExecError> {
    match expr {
        PlanExpr::Literal(value) => Ok(value.clone()),
        PlanExpr::Param(name) => {
            let value = resolve_param(name, bindings)?;
            match value {
                crate::Value::Null => Ok(PlanValue::Null),
                crate::Value::Int(v) => Ok(PlanValue::Int(v)),
                crate::Value::Real(v) => Ok(PlanValue::Float(v)),
                crate::Value::Text(t) => Ok(PlanValue::Text(t)),
                crate::Value::Blob(b) => Ok(PlanValue::Bytes(b)),
                other => Err(ExecError::UnsupportedValue(format!(
                    "parameter {name} value {other:?} has no planner representation"
                ))),
            }
        }
        PlanExpr::Unary {
            op: jawnql_planner::UnOp::Neg,
            expr,
        } => match dml_value(expr, bindings)? {
            PlanValue::Int(v) => Ok(PlanValue::Int(-v)),
            PlanValue::Float(v) => Ok(PlanValue::Float(-v)),
            other => Err(ExecError::UnsupportedPlan(format!(
                "cannot negate {other:?} in a DML value"
            ))),
        },
        other => Err(ExecError::UnsupportedPlan(format!(
            "DML value {other:?} needs a literal or bound parameter"
        ))),
    }
}

/// Compile a planner DELETE plan against the planner catalog.
pub fn compile_delete(plan: &PlanNode, catalog: &Catalog) -> Result<CompiledDelete, ExecError> {
    let PlanNode::Delete { table, predicate, returning } = plan else {
        return Err(ExecError::UnsupportedPlan(
            "only DELETE plans are storage deletes".to_string(),
        ));
    };
    let definition = catalog
        .table(table)
        .ok_or_else(|| ExecError::UnknownTable(table.clone()))?;
    Ok(CompiledDelete {
        table: table.clone(),
        predicate: predicate.clone(),
        returning: compile_returning(returning, definition)?,
    })
}

/// Compile a `RETURNING` list (job 00001292) over the storage table's
/// columns: `*` expands to every column in order, any other expression is the
/// compiled scalar expression over the row layout.
fn compile_returning(
    returning: &[PlanExpr],
    definition: &jawnql_planner::TableDef,
) -> Result<Vec<Expr>, ExecError> {
    if returning.is_empty() {
        return Ok(Vec::new());
    }
    let layout: Vec<Option<String>> = definition
        .columns
        .iter()
        .map(|column| Some(column.name.clone()))
        .collect();
    let mut out = Vec::with_capacity(returning.len());
    for expr in returning {
        match expr {
            PlanExpr::Wildcard => {
                for idx in 0..definition.columns.len() {
                    out.push(Expr::Column(idx));
                }
            }
            other => out.push(compile_expr(other, &layout)?),
        }
    }
    Ok(out)
}

/// The UNIQUE/PRIMARY KEY column sets that can conflict on a table (job
/// 00001292): the planner catalog's column constraints, table
/// constraints and non-partial unique indexes. A partial or expression index
/// is not a key set here because the write path does not evaluate its
/// predicate.
fn conflict_key_sets(
    catalog: &Catalog,
    table: &str,
    columns: &[jawnql_planner::ColumnDef],
) -> Vec<Vec<usize>> {
    let index_of = |name: &str| columns.iter().position(|column| column.name == name);
    let mut keys: Vec<Vec<usize>> = Vec::new();
    let mut push_key = |key: Vec<usize>| {
        if !key.is_empty() && !keys.contains(&key) {
            keys.push(key);
        }
    };
    for column in columns {
        if let Some(meta) = catalog.column_constraints(table, &column.name) {
            if meta.unique || meta.primary_key {
                if let Some(idx) = index_of(&column.name) {
                    push_key(vec![idx]);
                }
            }
        }
    }
    fn walk_constraint(
        constraint: &jawnql_planner::TableConstraintDef,
        index_of: &dyn Fn(&str) -> Option<usize>,
        push: &mut dyn FnMut(Vec<usize>),
    ) {
        use jawnql_planner::TableConstraintDef;
        match constraint {
            TableConstraintDef::PrimaryKey(keys) | TableConstraintDef::Unique(keys) => {
                let key: Option<Vec<usize>> = keys.iter().map(|k| index_of(&k.column)).collect();
                if let Some(key) = key {
                    push(key);
                }
            }
            TableConstraintDef::Named { inner, .. } => {
                walk_constraint(inner, index_of, push)
            }
            _ => {}
        }
    }
    for constraint in catalog.table_constraints(table) {
        walk_constraint(constraint, &index_of, &mut push_key);
    }
    for index in catalog.indexes_for(table) {
        if index.kind == jawnql_planner::IndexKind::Unique && index.predicate.is_none() {
            let key: Option<Vec<usize>> = index.columns.iter().map(|c| index_of(c)).collect();
            if let Some(key) = key {
                push_key(key);
            }
        }
    }
    keys
}

/// Stage one INSERT's rows into a storage table directory and return the new
/// directory page with each inserted row's page (in row order), for building a
/// B-tree index. The caller commits (or rolls back) as usual.
pub fn insert_rows_with_pages(
    store: &mut Store,
    definition: &StorageTableDef,
    directory_page: u64,
    rows: &[Vec<Option<PlanValue>>],
) -> Result<(u64, Vec<u64>), ExecError> {
    let mut directory = directory_page;
    let mut pages = Vec::with_capacity(rows.len());
    for row in rows {
        let (row_page, new_directory) = store
            .table_insert(definition, directory, row)
            .map_err(ExecError::Storage)?;
        pages.push(row_page);
        directory = new_directory;
    }
    Ok((directory, pages))
}

/// Stage one INSERT's rows into a storage table directory and return the new
/// directory page. The caller commits (or rolls back) as usual.
pub fn insert_rows(
    store: &mut Store,
    definition: &StorageTableDef,
    directory_page: u64,
    rows: &[Vec<Option<PlanValue>>],
) -> Result<u64, ExecError> {
    Ok(insert_rows_with_pages(store, definition, directory_page, rows)?.0)
}

/// Apply a compiled INSERT to a storage table whose definition matches the
/// plan's table name. Honours `OR REPLACE` (delete the conflicting
/// rows, then insert), `OR IGNORE` (skip the conflicting row) and default
/// ABORT (the caller rolls back), and returns the new directory page with one
/// row per `RETURNING` output row (empty when the statement has no RETURNING).
pub fn apply_insert(
    store: &mut Store,
    definition: &StorageTableDef,
    directory_page: u64,
    insert: &CompiledInsert,
) -> Result<(u64, Vec<Vec<Value>>), ExecError> {
    if insert.table != definition.name {
        return Err(ExecError::InvalidRow(format!(
            "insert names table {} but the storage definition is {}",
            insert.table, definition.name
        )));
    }
    insert_rows_conflict(
        store,
        definition,
        directory_page,
        &insert.rows,
        insert.conflict,
        &insert.unique_keys,
        &insert.returning,
        &Bindings::default(),
    )
}

/// Apply a compiled UPDATE to a storage table whose definition matches the
/// plan's table name. Returns the new directory page with one row per
/// `RETURNING` output row (empty when the statement has no RETURNING).
pub fn apply_update(
    store: &mut Store,
    definition: &StorageTableDef,
    directory_page: u64,
    update: &CompiledUpdate,
) -> Result<(u64, Vec<Vec<Value>>), ExecError> {
    apply_update_with_bindings(store, definition, directory_page, update, &Bindings::default())
}

/// Apply a compiled UPDATE with parameter bindings resolved against its
/// predicate.
pub fn apply_update_with_bindings(
    store: &mut Store,
    definition: &StorageTableDef,
    directory_page: u64,
    update: &CompiledUpdate,
    bindings: &Bindings,
) -> Result<(u64, Vec<Vec<Value>>), ExecError> {
    if update.table != definition.name {
        return Err(ExecError::InvalidRow(format!(
            "update names table {} but the storage definition is {}",
            update.table, definition.name
        )));
    }
    update_table_inner(
        store,
        definition,
        directory_page,
        &update.assignments,
        update.predicate.as_ref(),
        bindings,
        update.conflict,
        &update.unique_keys,
        &update.returning,
    )
}

/// Apply a compiled DELETE to a storage table whose definition matches the
/// plan's table name. Returns the new directory page with one row per
/// `RETURNING` output row (empty when the statement has no RETURNING).
pub fn apply_delete(
    store: &mut Store,
    definition: &StorageTableDef,
    directory_page: u64,
    delete: &CompiledDelete,
) -> Result<(u64, Vec<Vec<Value>>), ExecError> {
    apply_delete_with_bindings(store, definition, directory_page, delete, &Bindings::default())
}

/// Apply a compiled DELETE with parameter bindings resolved against its
/// predicate.
pub fn apply_delete_with_bindings(
    store: &mut Store,
    definition: &StorageTableDef,
    directory_page: u64,
    delete: &CompiledDelete,
    bindings: &Bindings,
) -> Result<(u64, Vec<Vec<Value>>), ExecError> {
    if delete.table != definition.name {
        return Err(ExecError::InvalidRow(format!(
            "delete names table {} but the storage definition is {}",
            delete.table, definition.name
        )));
    }
    delete_from_table_inner(
        store,
        definition,
        directory_page,
        delete.predicate.as_ref(),
        &delete.returning,
        bindings,
    )
}

/// Direct typed UPDATE (no SQL): literal assignments by column name and an
/// optional planner predicate over the storage table's columns. Returns the
/// new directory page.
pub fn update_table(
    store: &mut Store,
    definition: &StorageTableDef,
    directory_page: u64,
    assignments: &[(String, PlanValue)],
    predicate: Option<&PlanExpr>,
) -> Result<u64, ExecError> {
    update_table_with_bindings(
        store,
        definition,
        directory_page,
        assignments,
        predicate,
        &Bindings::default(),
    )
}

/// Direct typed UPDATE with parameter bindings for its predicate.
pub fn update_table_with_bindings(
    store: &mut Store,
    definition: &StorageTableDef,
    directory_page: u64,
    assignments: &[(String, PlanValue)],
    predicate: Option<&PlanExpr>,
    bindings: &Bindings,
) -> Result<u64, ExecError> {
    Ok(update_table_inner(
        store,
        definition,
        directory_page,
        assignments,
        predicate,
        bindings,
        ConflictPolicy::Abort,
        &[],
        &[],
    )?
    .0)
}

/// Direct typed DELETE (no SQL): an optional planner predicate over the
/// storage table's columns. Returns the new directory page.
pub fn delete_from_table(
    store: &mut Store,
    definition: &StorageTableDef,
    directory_page: u64,
    predicate: Option<&PlanExpr>,
) -> Result<u64, ExecError> {
    delete_from_table_with_bindings(
        store,
        definition,
        directory_page,
        predicate,
        &Bindings::default(),
    )
}

/// Direct typed DELETE with parameter bindings for its predicate.
pub fn delete_from_table_with_bindings(
    store: &mut Store,
    definition: &StorageTableDef,
    directory_page: u64,
    predicate: Option<&PlanExpr>,
    bindings: &Bindings,
) -> Result<u64, ExecError> {
    Ok(delete_from_table_inner(store, definition, directory_page, predicate, &[], bindings)?.0)
}

/// Delete the rows matching the predicate and collect the `RETURNING` rows.
fn delete_from_table_inner(
    store: &mut Store,
    definition: &StorageTableDef,
    directory_page: u64,
    predicate: Option<&PlanExpr>,
    returning: &[Expr],
    bindings: &Bindings,
) -> Result<(u64, Vec<Vec<Value>>), ExecError> {
    let layout = table_layout(definition);
    let predicate = predicate
        .map(|expr| compile_expr(expr, &layout))
        .transpose()?;
    let row_pages = table_row_pages(store, directory_page)?;
    let mut directory = directory_page;
    let mut out: Vec<Vec<Value>> = Vec::new();
    for row_page in row_pages {
        let row = store
            .table_get(directory, row_page)
            .map_err(ExecError::Storage)?;
        let values = convert_row(&row)?;
        if let Some(predicate) = &predicate {
            if eval_expr_ctx(predicate, &values, &[], bindings, None)?.truthy() != Some(true) {
                continue;
            }
        }
        if !returning.is_empty() {
            out.push(eval_returning(returning, &values, bindings)?);
        }
        directory = store
            .table_delete(directory, row_page)
            .map_err(ExecError::Storage)?;
    }
    Ok((directory, out))
}

/// Insert rows honouring a conflict policy (job 00001292) and collecting
/// `RETURNING` output: `OR REPLACE` deletes every existing row that conflicts
/// on a UNIQUE/PRIMARY KEY key set before inserting, `OR IGNORE` skips the
/// conflicting row; a key column that is NULL in either row does not conflict
/// (SQLite treats NULLs as distinct). Rows inserted earlier in the same
/// statement are part of the comparison set.
#[allow(clippy::too_many_arguments)]
fn insert_rows_conflict(
    store: &mut Store,
    definition: &StorageTableDef,
    directory_page: u64,
    rows: &[Vec<Option<PlanValue>>],
    conflict: ConflictPolicy,
    unique_keys: &[Vec<usize>],
    returning: &[Expr],
    bindings: &Bindings,
) -> Result<(u64, Vec<Vec<Value>>), ExecError> {
    let mut directory = directory_page;
    let mut out: Vec<Vec<Value>> = Vec::new();
    let check_conflicts = conflict != ConflictPolicy::Abort && !unique_keys.is_empty();
    let mut existing: Vec<(u64, Vec<Value>)> = Vec::new();
    if check_conflicts {
        for page in table_row_pages(store, directory)? {
            let row = store
                .table_get(directory, page)
                .map_err(ExecError::Storage)?;
            existing.push((page, convert_row(&row)?));
        }
    }
    for row in rows {
        if check_conflicts {
            let values = storage_row_to_values(row)?;
            let conflicts: Vec<u64> = existing
                .iter()
                .filter(|(_, other)| rows_conflict(unique_keys, &values, other))
                .map(|(page, _)| *page)
                .collect();
            if !conflicts.is_empty() {
                match conflict {
                    ConflictPolicy::Ignore => continue,
                    ConflictPolicy::Replace => {
                        for page in &conflicts {
                            directory = store
                                .table_delete(directory, *page)
                                .map_err(ExecError::Storage)?;
                        }
                        existing.retain(|(page, _)| !conflicts.contains(page));
                    }
                    ConflictPolicy::Abort => unreachable!("ABORT never checks conflicts"),
                }
            }
        }
        let (row_page, new_directory) = store
            .table_insert(definition, directory, row)
            .map_err(ExecError::Storage)?;
        directory = new_directory;
        if check_conflicts || !returning.is_empty() {
            let stored = store
                .table_get(directory, row_page)
                .map_err(ExecError::Storage)?;
            let values = convert_row(&stored)?;
            if !returning.is_empty() {
                out.push(eval_returning(returning, &values, bindings)?);
            }
            if check_conflicts {
                existing.push((row_page, values));
            }
        }
    }
    Ok((directory, out))
}

fn storage_row_to_values(row: &[Option<PlanValue>]) -> Result<Vec<Value>, ExecError> {
    let mut out = Vec::with_capacity(row.len());
    for cell in row {
        out.push(match cell {
            None => Value::Null,
            Some(value) => convert_value(value)?,
        });
    }
    Ok(out)
}

/// True when any UNIQUE/PRIMARY KEY column set holds equal non-NULL values in
/// both rows.
fn rows_conflict(unique_keys: &[Vec<usize>], a: &[Value], b: &[Value]) -> bool {
    unique_keys.iter().any(|key| {
        key.iter().all(|&idx| {
            matches!((a.get(idx), b.get(idx)), (Some(x), Some(y)) if !x.is_null() && !y.is_null())
        }) && key.iter().all(|&idx| {
            matches!(
                (a.get(idx), b.get(idx)),
                (Some(x), Some(y)) if jawnql_functions::values_equal(x, y)
            )
        })
    })
}

/// Evaluate a compiled `RETURNING` list over one affected row.
fn eval_returning(
    returning: &[Expr],
    values: &[Value],
    bindings: &Bindings,
) -> Result<Vec<Value>, ExecError> {
    let mut row = Vec::with_capacity(returning.len());
    for expr in returning {
        row.push(eval_expr_ctx(expr, values, &[], bindings, None)?);
    }
    Ok(row)
}

/// The row pages a table's directory currently lists, in insertion order.
/// Mirrors the storage directory segment layout (`u32` count then `u64` page
/// numbers, little-endian).
pub fn table_row_pages(store: &Store, directory_page: u64) -> Result<Vec<u64>, ExecError> {
    let (bytes, _pages) = store
        .read_segment_from(directory_page)
        .map_err(ExecError::Storage)?;
    decode_directory(&bytes)
}

fn decode_directory(bytes: &[u8]) -> Result<Vec<u64>, ExecError> {
    if bytes.len() < 4 || (bytes.len() - 4) % 8 != 0 {
        return Err(ExecError::InvalidRow(format!(
            "table directory length {} is not 4 + 8*n",
            bytes.len()
        )));
    }
    let count = u32::from_le_bytes([bytes[0], bytes[1], bytes[2], bytes[3]]) as usize;
    if bytes.len() != 4 + count * 8 {
        return Err(ExecError::InvalidRow(format!(
            "table directory declares {count} rows but holds {} bytes",
            bytes.len()
        )));
    }
    let mut pages = Vec::with_capacity(count);
    for index in 0..count {
        let at = 4 + index * 8;
        pages.push(u64::from_le_bytes([
            bytes[at],
            bytes[at + 1],
            bytes[at + 2],
            bytes[at + 3],
            bytes[at + 4],
            bytes[at + 5],
            bytes[at + 6],
            bytes[at + 7],
        ]));
    }
    Ok(pages)
}

fn update_table_inner(
    store: &mut Store,
    definition: &StorageTableDef,
    directory_page: u64,
    assignments: &[(String, PlanValue)],
    predicate: Option<&PlanExpr>,
    bindings: &Bindings,
    conflict: ConflictPolicy,
    unique_keys: &[Vec<usize>],
    returning: &[Expr],
) -> Result<(u64, Vec<Vec<Value>>), ExecError> {
    let resolved = resolve_assignments(definition, assignments)?;
    let layout = table_layout(definition);
    let predicate = predicate
        .map(|expr| compile_expr(expr, &layout))
        .transpose()?;
    let row_pages = table_row_pages(store, directory_page)?;
    let mut directory = directory_page;
    let mut out: Vec<Vec<Value>> = Vec::new();
    let check_conflicts = conflict != ConflictPolicy::Abort && !unique_keys.is_empty();
    let mut snapshot: Vec<(u64, Vec<Value>)> = Vec::new();
    if check_conflicts {
        for page in &row_pages {
            let row = store
                .table_get(directory, *page)
                .map_err(ExecError::Storage)?;
            snapshot.push((*page, convert_row(&row)?));
        }
    }
    let mut removed: Vec<u64> = Vec::new();
    for row_page in row_pages {
        if removed.contains(&row_page) {
            continue;
        }
        let row = store
            .table_get(directory, row_page)
            .map_err(ExecError::Storage)?;
        let values = convert_row(&row)?;
        if let Some(predicate) = &predicate {
            if eval_expr_ctx(predicate, &values, &[], bindings, None)?.truthy() != Some(true) {
                continue;
            }
        }
        let mut updated = row;
        for (position, value) in &resolved {
            updated[*position] = value.clone();
        }
        let mut new_values = values.clone();
        for (position, value) in &resolved {
            new_values[*position] = match value {
                None => Value::Null,
                Some(value) => convert_value(value)?,
            };
        }
        if check_conflicts {
            let conflicts: Vec<u64> = snapshot
                .iter()
                .filter(|(page, other)| {
                    *page != row_page
                        && !removed.contains(page)
                        && rows_conflict(unique_keys, &new_values, other)
                })
                .map(|(page, _)| *page)
                .collect();
            if !conflicts.is_empty() {
                match conflict {
                    ConflictPolicy::Ignore => continue,
                    ConflictPolicy::Replace => {
                        for page in conflicts {
                            directory = store
                                .table_delete(directory, page)
                                .map_err(ExecError::Storage)?;
                            removed.push(page);
                        }
                    }
                    ConflictPolicy::Abort => unreachable!("ABORT never checks conflicts"),
                }
            }
        }
        directory = store
            .table_update(definition, directory, row_page, &updated)
            .map_err(ExecError::Storage)?;
        if !returning.is_empty() {
            out.push(eval_returning(returning, &new_values, bindings)?);
        }
    }
    Ok((directory, out))
}

fn resolve_assignments(
    definition: &StorageTableDef,
    assignments: &[(String, PlanValue)],
) -> Result<Vec<(usize, Option<PlanValue>)>, ExecError> {
    let columns: Vec<(String, bool)> = definition
        .columns
        .iter()
        .map(|column| (column.name.clone(), column.nullable))
        .collect();
    check_assignments(&definition.name, &columns, assignments)?;
    let mut resolved = Vec::with_capacity(assignments.len());
    for (column, value) in assignments {
        let position = definition
            .columns
            .iter()
            .position(|candidate| &candidate.name == column)
            .ok_or_else(|| ExecError::UnknownColumn(column.clone()))?;
        resolved.push((
            position,
            match value {
                PlanValue::Null => None,
                other => Some(other.clone()),
            },
        ));
    }
    Ok(resolved)
}

fn check_assignments(
    table: &str,
    columns: &[(String, bool)],
    assignments: &[(String, PlanValue)],
) -> Result<(), ExecError> {
    let mut seen: Vec<&str> = Vec::new();
    for (column, value) in assignments {
        let (_, nullable) = columns
            .iter()
            .find(|(name, _)| name == column)
            .ok_or_else(|| ExecError::UnknownColumn(column.clone()))?;
        if seen.contains(&column.as_str()) {
            return Err(ExecError::InvalidRow(format!(
                "column {column} is assigned twice"
            )));
        }
        seen.push(column.as_str());
        if matches!(value, PlanValue::Null) {
            if !*nullable {
                return Err(ExecError::InvalidRow(format!(
                    "column {column} of table {table} is NOT NULL"
                )));
            }
        } else {
            convert_value(value)?;
        }
    }
    Ok(())
}

fn table_layout(definition: &StorageTableDef) -> Vec<Option<String>> {
    definition
        .columns
        .iter()
        .map(|column| Some(column.name.clone()))
        .collect()
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::planner::compile_plan;
    use crate::store_scan::{execute_over_storage, StorageSource};
    use jawnql_functions::Value;
    use jawnql_planner::{ColumnDef as PlanColumnDef, TableDef as PlanTableDef};
    use jawnql_storage::catalog::{ColumnDef, TableDef};
    use jawnql_storage::{Store, StoreOptions};
    use std::collections::BTreeMap;
    use std::path::PathBuf;

    const KEY: [u8; 32] = [0x6B; 32];

    fn temp_path(tag: &str) -> PathBuf {
        let dir = std::env::temp_dir().join(format!(
            "jawnql-exec-write-{tag}-{}",
            std::process::id()
        ));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        dir.join("exec.jawnql")
    }

    fn definition() -> TableDef {
        TableDef {
            name: "users".to_string(),
            columns: vec![
                ColumnDef {
                    name: "id".to_string(),
                    type_name: "INTEGER".to_string(),
                    nullable: false,
                },
                ColumnDef {
                    name: "name".to_string(),
                    type_name: "TEXT".to_string(),
                    nullable: true,
                },
                ColumnDef {
                    name: "age".to_string(),
                    type_name: "INTEGER".to_string(),
                    nullable: true,
                },
            ],
            root_page: 0,
        }
    }

    fn planner_catalog() -> Catalog {
        let mut catalog = Catalog::new();
        catalog
            .create_table(PlanTableDef {
                name: "users".to_string(),
                columns: vec![
                    PlanColumnDef {
                        name: "id".to_string(),
                        ty: "INTEGER".to_string(),
                        nullable: false,
                    },
                    PlanColumnDef {
                        name: "name".to_string(),
                        ty: "TEXT".to_string(),
                        nullable: true,
                    },
                    PlanColumnDef {
                        name: "age".to_string(),
                        ty: "INTEGER".to_string(),
                        nullable: true,
                    },
                ],
            })
            .unwrap();
        catalog
    }

    fn row(id: i64, name: &str, age: Option<i64>) -> Vec<Option<PlanValue>> {
        vec![
            Some(PlanValue::Int(id)),
            Some(PlanValue::Text(name.to_string())),
            age.map(PlanValue::Int),
        ]
    }

    #[test]
    fn inserts_compiled_rows_and_reads_them_back_through_the_executor() {
        let path = temp_path("insert");
        let def = definition();
        let mut store = Store::create(&path, &KEY, 0, StoreOptions::default()).unwrap();
        let directory = store.create_table_store().unwrap();
        let statement = jawnql_sql_parser::parse_statement(
            "insert into users (id, name, age) values (1, 'amy', 34), (2, 'bo', null)",
        )
        .unwrap();
        let plan = jawnql_planner::lowering::lower_statement(&statement).unwrap();
        let insert = compile_insert(&plan, &planner_catalog()).unwrap();
        assert_eq!(insert.table, "users");
        let (directory, _returned) = apply_insert(&mut store, &def, directory, &insert).unwrap();
        store.commit().unwrap();
        drop(store);

        let reopened = Store::open(&path, &KEY).unwrap();
        let select = jawnql_sql_parser::parse_statement(
            "select name from users where age is not null order by id",
        )
        .unwrap();
        let plan = jawnql_planner::lowering::lower_statement(&select).unwrap();
        let compiled = compile_plan(&plan, &planner_catalog()).unwrap();
        let rows = execute_over_storage(
            &compiled.plan,
            &reopened,
            &[StorageSource {
                definition: &def,
                directory_page: directory,
            }],
        )
        .unwrap();
        assert_eq!(rows, vec![vec![Value::Text("amy".to_string())]]);
    }

    #[test]
    fn omitted_columns_are_null_and_bad_columns_are_refused() {
        let catalog = planner_catalog();
        let def = definition();
        let path = temp_path("columns");
        let mut store = Store::create(&path, &KEY, 0, StoreOptions::default()).unwrap();
        let directory = store.create_table_store().unwrap();

        let statement =
            jawnql_sql_parser::parse_statement("insert into users (id, name) values (3, 'cy')")
                .unwrap();
        let plan = jawnql_planner::lowering::lower_statement(&statement).unwrap();
        let insert = compile_insert(&plan, &catalog).unwrap();
        assert_eq!(
            insert.rows,
            vec![vec![
                Some(PlanValue::Int(3)),
                Some(PlanValue::Text("cy".to_string())),
                None,
            ]]
        );
        let (directory, _returned) = apply_insert(&mut store, &def, directory, &insert).unwrap();
        store.commit().unwrap();
        assert_eq!(
            store.table_scan(directory).unwrap(),
            vec![vec![
                Some(PlanValue::Int(3)),
                Some(PlanValue::Text("cy".to_string())),
                None,
            ]]
        );

        let missing_id =
            jawnql_sql_parser::parse_statement("insert into users (name) values ('no-id')")
                .unwrap();
        let plan = jawnql_planner::lowering::lower_statement(&missing_id).unwrap();
        assert_eq!(
            compile_insert(&plan, &catalog).unwrap_err().code(),
            "EXEC_INVALID_ROW"
        );

        let unknown =
            jawnql_sql_parser::parse_statement("insert into users (nope) values (1)").unwrap();
        let plan = jawnql_planner::lowering::lower_statement(&unknown).unwrap();
        assert_eq!(
            compile_insert(&plan, &catalog).unwrap_err().code(),
            "EXEC_UNKNOWN_COLUMN"
        );

        let scan = PlanNode::scan("users");
        assert_eq!(
            compile_insert(&scan, &catalog).unwrap_err().code(),
            "EXEC_UNSUPPORTED_PLAN"
        );

        let typed = PlanNode::Insert {
            table: "users".to_string(),
            columns: vec!["id".to_string(), "name".to_string()],
            source: jawnql_planner::InsertSource::Values(vec![vec![
                PlanExpr::Literal(PlanValue::Int(9)),
                PlanExpr::Literal(PlanValue::Array(vec![PlanValue::Int(1)])),
            ]]),
            conflict: ConflictPolicy::Abort,
            returning: Vec::new(),
        };
        assert_eq!(
            compile_insert(&typed, &catalog).unwrap_err().code(),
            "EXEC_UNSUPPORTED_VALUE"
        );
    }

    #[test]
    fn updates_and_deletes_rows_through_the_directory_pages() {
        let path = temp_path("dml");
        let def = definition();
        let mut store = Store::create(&path, &KEY, 0, StoreOptions::default()).unwrap();
        let directory = store.create_table_store().unwrap();
        let directory = insert_rows(
            &mut store,
            &def,
            directory,
            &[row(1, "amy", Some(34)), row(2, "bo", Some(17)), row(3, "cy", None)],
        )
        .unwrap();
        store.commit().unwrap();
        assert_eq!(table_row_pages(&store, directory).unwrap().len(), 3);

        let catalog = planner_catalog();
        let update =
            jawnql_sql_parser::parse_statement("update users set name = 'bobby' where age > 30")
                .unwrap();
        let plan = jawnql_planner::lowering::lower_statement(&update).unwrap();
        let compiled = compile_update(&plan, &catalog).unwrap();
        let (directory, _returned) = apply_update(&mut store, &def, directory, &compiled).unwrap();
        assert_eq!(
            store.table_scan(directory).unwrap(),
            vec![
                row(1, "bobby", Some(34)),
                row(2, "bo", Some(17)),
                row(3, "cy", None),
            ]
        );

        let delete =
            jawnql_sql_parser::parse_statement("delete from users where age is null").unwrap();
        let plan = jawnql_planner::lowering::lower_statement(&delete).unwrap();
        let compiled = compile_delete(&plan, &catalog).unwrap();
        let (directory, _returned) = apply_delete(&mut store, &def, directory, &compiled).unwrap();
        store.commit().unwrap();
        drop(store);

        let reopened = Store::open(&path, &KEY).unwrap();
        assert_eq!(
            reopened.table_scan(directory).unwrap(),
            vec![row(1, "bobby", Some(34)), row(2, "bo", Some(17))]
        );
    }

    #[test]
    fn update_and_delete_predicates_bind_parameters() {
        let path = temp_path("dml-params");
        let def = definition();
        let mut store = Store::create(&path, &KEY, 0, StoreOptions::default()).unwrap();
        let directory = store.create_table_store().unwrap();
        let directory = insert_rows(
            &mut store,
            &def,
            directory,
            &[row(1, "amy", Some(34)), row(2, "bo", Some(17)), row(3, "cy", None)],
        )
        .unwrap();

        let catalog = planner_catalog();
        let update = jawnql_sql_parser::parse_statement(
            "update users set name = 'bobby' where age > ?",
        )
        .unwrap();
        let plan = jawnql_planner::lowering::lower_statement(&update).unwrap();
        let compiled = compile_update(&plan, &catalog).unwrap();
        let bindings = Bindings {
            positional: vec![Value::Int(30)],
            named: BTreeMap::new(),
        };
        assert_eq!(
            apply_update(&mut store, &def, directory, &compiled)
                .unwrap_err()
                .code(),
            "EXEC_UNBOUND_PARAMETER"
        );
        let (directory, _returned) =
            apply_update_with_bindings(&mut store, &def, directory, &compiled, &bindings).unwrap();
        assert_eq!(
            store.table_scan(directory).unwrap(),
            vec![
                row(1, "bobby", Some(34)),
                row(2, "bo", Some(17)),
                row(3, "cy", None),
            ]
        );

        let delete =
            jawnql_sql_parser::parse_statement("delete from users where id = :id").unwrap();
        let plan = jawnql_planner::lowering::lower_statement(&delete).unwrap();
        let compiled = compile_delete(&plan, &catalog).unwrap();
        let mut named = BTreeMap::new();
        named.insert("id".to_string(), Value::Int(2));
        let bindings = Bindings {
            positional: Vec::new(),
            named,
        };
        let (directory, _returned) =
            apply_delete_with_bindings(&mut store, &def, directory, &compiled, &bindings).unwrap();
        assert_eq!(
            store.table_scan(directory).unwrap(),
            vec![row(1, "bobby", Some(34)), row(3, "cy", None)]
        );

        let predicate = PlanExpr::eq(PlanExpr::col("id"), PlanExpr::Param("?1".to_string()));
        let bindings = Bindings {
            positional: vec![Value::Int(3)],
            named: BTreeMap::new(),
        };
        let directory = delete_from_table_with_bindings(
            &mut store,
            &def,
            directory,
            Some(&predicate),
            &bindings,
        )
        .unwrap();
        assert_eq!(
            store.table_scan(directory).unwrap(),
            vec![row(1, "bobby", Some(34))]
        );
    }

    #[test]
    fn direct_typed_update_and_delete_run_without_sql() {
        let path = temp_path("typed");
        let def = definition();
        let mut store = Store::create(&path, &KEY, 0, StoreOptions::default()).unwrap();
        let directory = store.create_table_store().unwrap();
        let directory = insert_rows(
            &mut store,
            &def,
            directory,
            &[row(1, "amy", Some(34)), row(2, "bo", Some(17))],
        )
        .unwrap();

        let predicate = PlanExpr::eq(PlanExpr::col("age"), PlanExpr::lit(PlanValue::Int(17)));
        let directory = update_table(
            &mut store,
            &def,
            directory,
            &[("name".to_string(), PlanValue::Text("zoe".to_string()))],
            Some(&predicate),
        )
        .unwrap();
        assert_eq!(
            store.table_scan(directory).unwrap(),
            vec![row(1, "amy", Some(34)), row(2, "zoe", Some(17))]
        );

        let directory = delete_from_table(&mut store, &def, directory, None).unwrap();
        assert!(store.table_scan(directory).unwrap().is_empty());
    }

    #[test]
    fn update_delete_refuse_bad_plans_columns_and_values() {
        let catalog = planner_catalog();
        let path = temp_path("errors");
        let def = definition();
        let mut store = Store::create(&path, &KEY, 0, StoreOptions::default()).unwrap();
        let directory = store.create_table_store().unwrap();

        assert_eq!(
            compile_update(&PlanNode::scan("users"), &catalog)
                .unwrap_err()
                .code(),
            "EXEC_UNSUPPORTED_PLAN"
        );
        assert_eq!(
            compile_delete(&PlanNode::scan("users"), &catalog)
                .unwrap_err()
                .code(),
            "EXEC_UNSUPPORTED_PLAN"
        );
        assert_eq!(
            compile_delete(
                &PlanNode::Delete {
                    table: "ghosts".to_string(),
                    predicate: None,
                    returning: Vec::new(),
                },
                &catalog,
            )
            .unwrap_err()
            .code(),
            "EXEC_UNKNOWN_TABLE"
        );

        let unknown = PlanNode::Update {
            table: "users".to_string(),
            assignments: vec![("nope".to_string(), PlanExpr::Literal(PlanValue::Int(1)))],
            predicate: None,
            conflict: ConflictPolicy::Abort,
            returning: Vec::new(),
        };
        assert_eq!(
            compile_update(&unknown, &catalog).unwrap_err().code(),
            "EXEC_UNKNOWN_COLUMN"
        );

        let duplicate = PlanNode::Update {
            table: "users".to_string(),
            assignments: vec![
                ("name".to_string(), PlanExpr::Literal(PlanValue::Text("a".to_string()))),
                ("name".to_string(), PlanExpr::Literal(PlanValue::Text("b".to_string()))),
            ],
            predicate: None,
            conflict: ConflictPolicy::Abort,
            returning: Vec::new(),
        };
        assert_eq!(
            compile_update(&duplicate, &catalog).unwrap_err().code(),
            "EXEC_INVALID_ROW"
        );

        let null_id = PlanNode::Update {
            table: "users".to_string(),
            assignments: vec![("id".to_string(), PlanExpr::Literal(PlanValue::Null))],
            predicate: None,
            conflict: ConflictPolicy::Abort,
            returning: Vec::new(),
        };
        assert_eq!(
            compile_update(&null_id, &catalog).unwrap_err().code(),
            "EXEC_INVALID_ROW"
        );

        let typed = PlanNode::Update {
            table: "users".to_string(),
            assignments: vec![(
                "name".to_string(),
                PlanExpr::Literal(PlanValue::Array(vec![PlanValue::Int(1)])),
            )],
            predicate: None,
            conflict: ConflictPolicy::Abort,
            returning: Vec::new(),
        };
        assert_eq!(
            compile_update(&typed, &catalog).unwrap_err().code(),
            "EXEC_UNSUPPORTED_VALUE"
        );

        let wrong_table = CompiledUpdate {
            table: "ghosts".to_string(),
            assignments: Vec::new(),
            predicate: None,
            conflict: ConflictPolicy::Abort,
            unique_keys: Vec::new(),
            returning: Vec::new(),
        };
        assert_eq!(
            apply_update(&mut store, &def, directory, &wrong_table)
                .unwrap_err()
                .code(),
            "EXEC_INVALID_ROW"
        );

        let bad_predicate = PlanExpr::eq(PlanExpr::col("nope"), PlanExpr::lit(PlanValue::Int(1)));
        assert_eq!(
            delete_from_table(&mut store, &def, directory, Some(&bad_predicate))
                .unwrap_err()
                .code(),
            "EXEC_UNKNOWN_COLUMN"
        );
    }

    /// A catalog built from real DDL so PRIMARY KEY and UNIQUE column
    /// constraints flow through the same lowering path a live schema uses.
    fn unique_catalog() -> Catalog {
        let mut catalog = Catalog::new();
        let ddl = jawnql_sql_parser::parse_statement(
            "create TABLE users (id INTEGER PRIMARY KEY, name TEXT UNIQUE, age INTEGER)",
        )
        .unwrap();
        jawnql_planner::lowering::apply_ddl(&mut catalog, &ddl).unwrap();
        catalog
    }

    #[test]
    fn upsert_conflict_policies_and_returning_match_sqlite() {
        // job 00001292: INSERT OR REPLACE / OR IGNORE conflict policies and
        // RETURNING for INSERT/UPDATE/DELETE against SQLite semantics.
        let path = temp_path("upsert");
        let def = definition();
        let catalog = unique_catalog();
        let mut store = Store::create(&path, &KEY, 0, StoreOptions::default()).unwrap();
        let directory = store.create_table_store().unwrap();
        let directory = insert_rows(
            &mut store,
            &def,
            directory,
            &[row(1, "amy", Some(34)), row(2, "bo", Some(17))],
        )
        .unwrap();

        // INSERT OR REPLACE on the primary key deletes the old row, inserts the
        // new one and returns it.
        let statement = jawnql_sql_parser::parse_statement(
            "insert or replace into users (id, name, age) values (1, 'annie', 40) returning id, name",
        )
        .unwrap();
        let plan = jawnql_planner::lowering::lower_statement(&statement).unwrap();
        let insert = compile_insert(&plan, &catalog).unwrap();
        assert_eq!(insert.conflict, ConflictPolicy::Replace);
        assert!(insert.unique_keys.contains(&vec![0]));
        assert!(insert.unique_keys.contains(&vec![1]));
        let (directory, returned) = apply_insert(&mut store, &def, directory, &insert).unwrap();
        assert_eq!(
            returned,
            vec![vec![Value::Int(1), Value::Text("annie".to_string())]]
        );
        assert_eq!(
            store.table_scan(directory).unwrap(),
            vec![row(2, "bo", Some(17)), row(1, "annie", Some(40))]
        );

        // INSERT OR IGNORE skips rows conflicting on the primary key or the
        // UNIQUE name and returns only the inserted row.
        let statement = jawnql_sql_parser::parse_statement(
            "insert or ignore into users (id, name, age) values (2, 'zoe', 9), (3, 'annie', 9), (4, 'cy', 9) returning id",
        )
        .unwrap();
        let plan = jawnql_planner::lowering::lower_statement(&statement).unwrap();
        let insert = compile_insert(&plan, &catalog).unwrap();
        assert_eq!(insert.conflict, ConflictPolicy::Ignore);
        let (directory, returned) = apply_insert(&mut store, &def, directory, &insert).unwrap();
        assert_eq!(returned, vec![vec![Value::Int(4)]]);
        assert_eq!(store.table_scan(directory).unwrap().len(), 3);

        // INSERT OR REPLACE matching the UNIQUE name deletes that row and
        // `returning *` lists every column in order.
        let statement = jawnql_sql_parser::parse_statement(
            "insert or replace into users (id, name, age) values (5, 'annie', 9) returning *",
        )
        .unwrap();
        let plan = jawnql_planner::lowering::lower_statement(&statement).unwrap();
        let insert = compile_insert(&plan, &catalog).unwrap();
        let (directory, returned) = apply_insert(&mut store, &def, directory, &insert).unwrap();
        assert_eq!(
            returned,
            vec![vec![
                Value::Int(5),
                Value::Text("annie".to_string()),
                Value::Int(9),
            ]]
        );
        assert_eq!(
            store.table_scan(directory).unwrap(),
            vec![
                row(2, "bo", Some(17)),
                row(4, "cy", Some(9)),
                row(5, "annie", Some(9)),
            ]
        );

        // NULLs are distinct in a UNIQUE column: both NULL names insert.
        let statement = jawnql_sql_parser::parse_statement(
            "insert or ignore into users (id, name, age) values (6, null, 1), (7, null, 2) returning id",
        )
        .unwrap();
        let plan = jawnql_planner::lowering::lower_statement(&statement).unwrap();
        let insert = compile_insert(&plan, &catalog).unwrap();
        let (directory, returned) = apply_insert(&mut store, &def, directory, &insert).unwrap();
        assert_eq!(returned.len(), 2);

        // UPDATE ... RETURNING returns the updated rows.
        let statement =
            jawnql_sql_parser::parse_statement("update users set age = 50 where id = 2 returning id, age")
                .unwrap();
        let plan = jawnql_planner::lowering::lower_statement(&statement).unwrap();
        let update = compile_update(&plan, &catalog).unwrap();
        let (directory, returned) = apply_update(&mut store, &def, directory, &update).unwrap();
        assert_eq!(returned, vec![vec![Value::Int(2), Value::Int(50)]]);

        // UPDATE OR IGNORE skips a row whose new UNIQUE name conflicts.
        let statement = jawnql_sql_parser::parse_statement(
            "update or ignore users set name = 'annie', age = 1 where id = 4 returning id",
        )
        .unwrap();
        let plan = jawnql_planner::lowering::lower_statement(&statement).unwrap();
        let update = compile_update(&plan, &catalog).unwrap();
        assert_eq!(update.conflict, ConflictPolicy::Ignore);
        let (directory, returned) = apply_update(&mut store, &def, directory, &update).unwrap();
        assert!(returned.is_empty());
        assert!(store.table_scan(directory).unwrap().contains(&row(4, "cy", Some(9))));

        // UPDATE OR REPLACE deletes the row it conflicts with, then updates.
        let statement = jawnql_sql_parser::parse_statement(
            "update or replace users set name = 'annie', age = 1 where id = 4 returning id, name",
        )
        .unwrap();
        let plan = jawnql_planner::lowering::lower_statement(&statement).unwrap();
        let update = compile_update(&plan, &catalog).unwrap();
        let (directory, returned) = apply_update(&mut store, &def, directory, &update).unwrap();
        assert_eq!(
            returned,
            vec![vec![Value::Int(4), Value::Text("annie".to_string())]]
        );
        let after = store.table_scan(directory).unwrap();
        assert!(after.contains(&row(4, "annie", Some(1))));
        assert!(!after.iter().any(|r| r[0] == Some(PlanValue::Int(5))));

        // DELETE ... RETURNING returns the deleted rows.
        let statement =
            jawnql_sql_parser::parse_statement("delete from users where id = 2 returning name")
                .unwrap();
        let plan = jawnql_planner::lowering::lower_statement(&statement).unwrap();
        let delete = compile_delete(&plan, &catalog).unwrap();
        let (directory, returned) = apply_delete(&mut store, &def, directory, &delete).unwrap();
        assert_eq!(returned, vec![vec![Value::Text("bo".to_string())]]);
        assert!(!store
            .table_scan(directory)
            .unwrap()
            .iter()
            .any(|r| r[0] == Some(PlanValue::Int(2))));

        // A later row in the same OR REPLACE statement replaces a row inserted
        // earlier in that statement; RETURNING lists both inserted rows, as
        // SQLite does.
        let statement = jawnql_sql_parser::parse_statement(
            "insert or replace into users (id, name, age) values (8, 'x', 1), (8, 'y', 2) returning id, name",
        )
        .unwrap();
        let plan = jawnql_planner::lowering::lower_statement(&statement).unwrap();
        let insert = compile_insert(&plan, &catalog).unwrap();
        let (directory, returned) = apply_insert(&mut store, &def, directory, &insert).unwrap();
        assert_eq!(
            returned,
            vec![
                vec![Value::Int(8), Value::Text("x".to_string())],
                vec![Value::Int(8), Value::Text("y".to_string())],
            ]
        );
        let after = store.table_scan(directory).unwrap();
        assert_eq!(
            after.iter().filter(|r| r[0] == Some(PlanValue::Int(8))).count(),
            1
        );
        assert!(after.contains(&row(8, "y", Some(2))));
    }

    /// A catalog whose columns carry constant defaults for DEFAULT VALUES.
    fn defaults_catalog() -> Catalog {
        let mut catalog = Catalog::new();
        let ddl = jawnql_sql_parser::parse_statement(
            "create table users (id INTEGER NOT NULL DEFAULT 0, name TEXT DEFAULT 'anon', age INTEGER)",
        )
        .unwrap();
        jawnql_planner::lowering::apply_ddl(&mut catalog, &ddl).unwrap();
        catalog
    }

    #[test]
    fn insert_select_and_default_values_match_sqlite() {
        // job 00001295: INSERT ... SELECT and INSERT ... DEFAULT VALUES lower
        // and execute against the storage write path.
        let path = temp_path("insert-select");
        let def = definition();
        let catalog = defaults_catalog();
        let mut store = Store::create(&path, &KEY, 0, StoreOptions::default()).unwrap();
        let directory = store.create_table_store().unwrap();
        let directory = insert_rows(
            &mut store,
            &def,
            directory,
            &[row(1, "amy", Some(34)), row(2, "bo", Some(17))],
        )
        .unwrap();

        // The SELECT reads the pre-insert snapshot: selecting from the target
        // table yields only the existing rows, not the rows it is inserting.
        let statement = jawnql_sql_parser::parse_statement(
            "insert into users (id, name, age) select id + 10, name, age from users where age >= 18",
        )
        .unwrap();
        let plan = jawnql_planner::lowering::lower_statement(&statement).unwrap();
        let (directory, returned) = apply_insert_plan(
            &plan,
            &catalog,
            &mut store,
            &def,
            directory,
            &[StorageSource {
                definition: &def,
                directory_page: directory,
            }],
            &Bindings::default(),
        )
        .unwrap();
        assert!(returned.is_empty());
        assert_eq!(
            store.table_scan(directory).unwrap(),
            vec![
                row(1, "amy", Some(34)),
                row(2, "bo", Some(17)),
                row(11, "amy", Some(34)),
            ]
        );

        // A bound `?` in the source query resolves through the INSERT bindings
        // and RETURNING lists only the inserted rows.
        let statement = jawnql_sql_parser::parse_statement(
            "insert into users (id, name, age) select id + 20, 'copy', age from users where name = ? returning id",
        )
        .unwrap();
        let plan = jawnql_planner::lowering::lower_statement(&statement).unwrap();
        let mut positional = Bindings::default();
        positional.positional.push(Value::Text("bo".to_string()));
        let (directory, returned) = apply_insert_plan(
            &plan,
            &catalog,
            &mut store,
            &def,
            directory,
            &[StorageSource {
                definition: &def,
                directory_page: directory,
            }],
            &positional,
        )
        .unwrap();
        assert_eq!(returned, vec![vec![Value::Int(22)]]);
        assert!(store
            .table_scan(directory)
            .unwrap()
            .contains(&row(22, "copy", Some(17))));

        // INSERT ... DEFAULT VALUES fills the constant defaults and leaves a
        // column with no default NULL.
        let statement =
            jawnql_sql_parser::parse_statement("insert into users default values").unwrap();
        let plan = jawnql_planner::lowering::lower_statement(&statement).unwrap();
        let (directory, returned) = apply_insert_plan(
            &plan,
            &catalog,
            &mut store,
            &def,
            directory,
            &[],
            &Bindings::default(),
        )
        .unwrap();
        assert!(returned.is_empty());
        assert!(store
            .table_scan(directory)
            .unwrap()
            .contains(&row(0, "anon", None)));
    }
}
