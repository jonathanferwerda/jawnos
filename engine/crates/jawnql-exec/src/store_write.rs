//! Storage-backed CRUD writes: compile a planner INSERT plan into storage
//! rows and apply it to a committed `jawnql-storage` table directory.
//!
//! The caller owns the directory page and the transaction: [`compile_insert`]
//! validates the plan against the planner catalog, [`insert_rows`] /
//! [`apply_insert`] stage the rows with `table_insert` and return the new
//! directory page, and the caller commits as usual. Rows place by column name,
//! an omitted column is SQL NULL (refused when the column is NOT NULL), and
//! every planner value must have a SQLite storage class.

use jawnql_planner::catalog::Catalog;
use jawnql_planner::Plan as PlanNode;
use jawnql_storage::catalog::TableDef as StorageTableDef;
use jawnql_storage::Store;
use jawnql_types::Value as PlanValue;

use crate::planner::convert_value;
use crate::ExecError;

/// A compiled INSERT: the storage table it names and the rows to write.
#[derive(Debug, Clone, PartialEq)]
pub struct CompiledInsert {
    pub table: String,
    /// One storage row per planner row: `None` is SQL NULL.
    pub rows: Vec<Vec<Option<PlanValue>>>,
}

/// Compile a planner INSERT plan against the planner catalog.
pub fn compile_insert(plan: &PlanNode, catalog: &Catalog) -> Result<CompiledInsert, ExecError> {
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
        for (value, position) in row.iter().zip(&targets) {
            storage_row[*position] = match value {
                PlanValue::Null => None,
                other => Some(other.clone()),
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

/// Stage one INSERT's rows into a storage table directory and return the new
/// directory page. The caller commits (or rolls back) as usual.
pub fn insert_rows(
    store: &mut Store,
    definition: &StorageTableDef,
    directory_page: u64,
    rows: &[Vec<Option<PlanValue>>],
) -> Result<u64, ExecError> {
    let mut directory = directory_page;
    for row in rows {
        let (_row_page, new_directory) = store
            .table_insert(definition, directory, row)
            .map_err(ExecError::Storage)?;
        directory = new_directory;
    }
    Ok(directory)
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

#[cfg(test)]
mod tests {
    use super::*;
    use crate::planner::compile_plan;
    use crate::store_scan::{execute_over_storage, StorageSource};
    use jawnql_functions::Value;
    use jawnql_planner::{ColumnDef as PlanColumnDef, TableDef as PlanTableDef};
    use jawnql_storage::catalog::{ColumnDef, TableDef};
    use jawnql_storage::{Store, StoreOptions};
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
                PlanValue::Int(9),
                PlanValue::Array(vec![PlanValue::Int(1)]),
            ]],
        };
        assert_eq!(
            compile_insert(&typed, &catalog).unwrap_err().code(),
            "EXEC_UNSUPPORTED_VALUE"
        );
    }
}
