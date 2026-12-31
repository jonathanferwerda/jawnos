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
use jawnql_planner::{Expr as PlanExpr, Plan as PlanNode};
use jawnql_storage::catalog::TableDef as StorageTableDef;
use jawnql_storage::Store;
use jawnql_types::Value as PlanValue;

use crate::planner::{compile_expr, convert_value};
use crate::store_scan::convert_row;
use crate::{eval_expr_ctx, resolve_param, Bindings, ExecError};

/// A compiled INSERT: the storage table it names and the rows to write.
#[derive(Debug, Clone, PartialEq)]
pub struct CompiledInsert {
    pub table: String,
    /// One storage row per planner row: `None` is SQL NULL.
    pub rows: Vec<Vec<Option<PlanValue>>>,
}

/// A compiled UPDATE: the table it names, the literal assignments by column
/// name and the optional predicate (resolved against the storage layout when
/// applied).
#[derive(Debug, Clone, PartialEq)]
pub struct CompiledUpdate {
    pub table: String,
    pub assignments: Vec<(String, PlanValue)>,
    pub predicate: Option<PlanExpr>,
}

/// A compiled DELETE: the table it names and the optional predicate.
#[derive(Debug, Clone, PartialEq)]
pub struct CompiledDelete {
    pub table: String,
    pub predicate: Option<PlanExpr>,
}

/// Compile a planner INSERT plan against the planner catalog.
pub fn compile_insert(plan: &PlanNode, catalog: &Catalog) -> Result<CompiledInsert, ExecError> {
    compile_insert_with_bindings(plan, catalog, &Bindings::default())
}

/// Compile an INSERT plan with positional/named parameter bindings for its
/// VALUES expressions.
pub fn compile_insert_with_bindings(
    plan: &PlanNode,
    catalog: &Catalog,
    bindings: &Bindings,
) -> Result<CompiledInsert, ExecError> {
    let PlanNode::Insert {
        table,
        columns,
        rows,
    } = plan
    else {
        return Err(ExecError::UnsupportedPlan(
            "only INSERT plans are storage writes".to_string(),
        ));
    };
    let definition = catalog
        .table(table)
        .ok_or_else(|| ExecError::UnknownTable(table.clone()))?;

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
        for (position, column) in definition.columns.iter().enumerate() {
            match &storage_row[position] {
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
        compiled.push(storage_row);
    }
    Ok(CompiledInsert {
        table: table.clone(),
        rows: compiled,
    })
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
    let PlanNode::Delete { table, predicate } = plan else {
        return Err(ExecError::UnsupportedPlan(
            "only DELETE plans are storage deletes".to_string(),
        ));
    };
    catalog
        .table(table)
        .ok_or_else(|| ExecError::UnknownTable(table.clone()))?;
    Ok(CompiledDelete {
        table: table.clone(),
        predicate: predicate.clone(),
    })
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
/// plan's table name.
pub fn apply_insert(
    store: &mut Store,
    definition: &StorageTableDef,
    directory_page: u64,
    insert: &CompiledInsert,
) -> Result<u64, ExecError> {
    if insert.table != definition.name {
        return Err(ExecError::InvalidRow(format!(
            "insert names table {} but the storage definition is {}",
            insert.table, definition.name
        )));
    }
    insert_rows(store, definition, directory_page, &insert.rows)
}

/// Apply a compiled UPDATE to a storage table whose definition matches the
/// plan's table name.
pub fn apply_update(
    store: &mut Store,
    definition: &StorageTableDef,
    directory_page: u64,
    update: &CompiledUpdate,
) -> Result<u64, ExecError> {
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
) -> Result<u64, ExecError> {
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
    )
}

/// Apply a compiled DELETE to a storage table whose definition matches the
/// plan's table name.
pub fn apply_delete(
    store: &mut Store,
    definition: &StorageTableDef,
    directory_page: u64,
    delete: &CompiledDelete,
) -> Result<u64, ExecError> {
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
) -> Result<u64, ExecError> {
    if delete.table != definition.name {
        return Err(ExecError::InvalidRow(format!(
            "delete names table {} but the storage definition is {}",
            delete.table, definition.name
        )));
    }
    delete_from_table_with_bindings(
        store,
        definition,
        directory_page,
        delete.predicate.as_ref(),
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
    update_table_inner(
        store,
        definition,
        directory_page,
        assignments,
        predicate,
        bindings,
    )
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
    let layout = table_layout(definition);
    let predicate = predicate
        .map(|expr| compile_expr(expr, &layout))
        .transpose()?;
    let row_pages = table_row_pages(store, directory_page)?;
    let mut directory = directory_page;
    for row_page in row_pages {
        let row = store
            .table_get(directory, row_page)
            .map_err(ExecError::Storage)?;
        if let Some(predicate) = &predicate {
            let values = convert_row(&row)?;
            if eval_expr_ctx(predicate, &values, &[], bindings, None)?.truthy() != Some(true) {
                continue;
            }
        }
        directory = store
            .table_delete(directory, row_page)
            .map_err(ExecError::Storage)?;
    }
    Ok(directory)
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
) -> Result<u64, ExecError> {
    let resolved = resolve_assignments(definition, assignments)?;
    let layout = table_layout(definition);
    let predicate = predicate
        .map(|expr| compile_expr(expr, &layout))
        .transpose()?;
    let row_pages = table_row_pages(store, directory_page)?;
    let mut directory = directory_page;
    for row_page in row_pages {
        let row = store
            .table_get(directory, row_page)
            .map_err(ExecError::Storage)?;
        if let Some(predicate) = &predicate {
            let values = convert_row(&row)?;
            if eval_expr_ctx(predicate, &values, &[], bindings, None)?.truthy() != Some(true) {
                continue;
            }
        }
        let mut updated = row;
        for (position, value) in &resolved {
            updated[*position] = value.clone();
        }
        directory = store
            .table_update(definition, directory, row_page, &updated)
            .map_err(ExecError::Storage)?;
    }
    Ok(directory)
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
        let directory = apply_insert(&mut store, &def, directory, &insert).unwrap();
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
        let directory = apply_insert(&mut store, &def, directory, &insert).unwrap();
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
            rows: vec![vec![
                PlanExpr::Literal(PlanValue::Int(9)),
                PlanExpr::Literal(PlanValue::Array(vec![PlanValue::Int(1)])),
            ]],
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
        let directory = apply_update(&mut store, &def, directory, &compiled).unwrap();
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
        let directory = apply_delete(&mut store, &def, directory, &compiled).unwrap();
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
        let directory =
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
        let directory =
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
        };
        assert_eq!(
            compile_update(&duplicate, &catalog).unwrap_err().code(),
            "EXEC_INVALID_ROW"
        );

        let null_id = PlanNode::Update {
            table: "users".to_string(),
            assignments: vec![("id".to_string(), PlanExpr::Literal(PlanValue::Null))],
            predicate: None,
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
        };
        assert_eq!(
            compile_update(&typed, &catalog).unwrap_err().code(),
            "EXEC_UNSUPPORTED_VALUE"
        );

        let wrong_table = CompiledUpdate {
            table: "ghosts".to_string(),
            assignments: Vec::new(),
            predicate: None,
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
}
