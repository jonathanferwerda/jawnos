//! Storage-backed scan source over a `jawnql-storage` table directory.
//!
//! The executor's in-memory [`Table`](crate::Table) stays the plan input;
//! this module loads a persisted table's rows from a [`Store`] into one, so
//! a plan compiled by [`crate::planner::compile_plan`] runs over rows that
//! were written and committed through the storage crate. Cells convert to
//! SQLite storage classes (untyped JDoc values are refused), and storage
//! failures keep their own code.

use jawnql_functions::Value;
use jawnql_storage::catalog::TableDef as StorageTableDef;
use jawnql_storage::Store;
use jawnql_types::Row;

use crate::planner::convert_value;
use crate::{Bindings, ExecError, Plan, Table};

/// One persistent table to expose to a plan: its storage catalog definition
/// and its current row-directory page (returned by `create_table_store` /
/// `table_insert` and kept by the caller).
#[derive(Debug, Clone, Copy)]
pub struct StorageSource<'a> {
    pub definition: &'a StorageTableDef,
    pub directory_page: u64,
}

/// Load one persistent table's rows into the executor's in-memory table.
pub fn load_table(store: &Store, source: &StorageSource<'_>) -> Result<Table, ExecError> {
    let rows = store
        .table_scan(source.directory_page)
        .map_err(ExecError::Storage)?;
    let columns: Vec<&str> = source
        .definition
        .columns
        .iter()
        .map(|column| column.name.as_str())
        .collect();
    let mut converted = Vec::with_capacity(rows.len());
    for row in &rows {
        converted.push(convert_row(row)?);
    }
    Table::new(&source.definition.name, &columns, converted)
}

/// Load every source table and execute `plan` over them.
pub fn execute_over_storage(
    plan: &Plan,
    store: &Store,
    sources: &[StorageSource<'_>],
) -> Result<Vec<Vec<Value>>, ExecError> {
    let mut tables = Vec::with_capacity(sources.len());
    for source in sources {
        tables.push(load_table(store, source)?);
    }
    crate::execute(plan, &tables)
}

/// Load every source table and execute `plan` over them with
/// positional/named parameter bindings (`INSERT ... SELECT` evaluates its
/// source query through this, job 00001295).
pub fn execute_over_storage_with_bindings(
    plan: &Plan,
    store: &Store,
    sources: &[StorageSource<'_>],
    bindings: &Bindings,
) -> Result<Vec<Vec<Value>>, ExecError> {
    let mut tables = Vec::with_capacity(sources.len());
    for source in sources {
        tables.push(load_table(store, source)?);
    }
    crate::execute_with_bindings(plan, &tables, bindings)
}

pub(crate) fn convert_row(row: &Row) -> Result<Vec<Value>, ExecError> {
    let mut cells = Vec::with_capacity(row.len());
    for cell in row {
        cells.push(match cell {
            None => Value::Null,
            Some(value) => convert_value(value)?,
        });
    }
    Ok(cells)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::planner::compile_plan;
    use jawnql_planner::catalog::Catalog;
    use jawnql_planner::{ColumnDef as PlanColumnDef, TableDef as PlanTableDef};
    use jawnql_storage::catalog::{ColumnDef, TableDef};
    use jawnql_storage::{Store, StoreOptions};
    use jawnql_types::Value as PlanValue;
    use std::path::PathBuf;

    const KEY: [u8; 32] = [0x5A; 32];

    fn temp_path(tag: &str) -> PathBuf {
        let dir = std::env::temp_dir().join(format!(
            "jawnql-exec-storage-{tag}-{}",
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

    fn row(id: i64, name: &str, age: Option<i64>) -> Row {
        vec![
            Some(PlanValue::Int(id)),
            Some(PlanValue::Text(name.to_string())),
            age.map(PlanValue::Int),
        ]
    }

    #[test]
    fn scans_committed_rows_and_runs_a_compiled_planner_plan() {
        let path = temp_path("scan");
        let def = definition();
        let mut store = Store::create(&path, &KEY, 0, StoreOptions::default()).unwrap();
        let mut directory = store.create_table_store().unwrap();
        for (id, name, age) in [(1, "amy", Some(34)), (2, "bo", Some(17)), (3, "cy", None)] {
            let (_row_page, new_directory) = store
                .table_insert(&def, directory, &row(id, name, age))
                .unwrap();
            directory = new_directory;
            store.commit().unwrap();
        }
        drop(store);

        let reopened = Store::open(&path, &KEY).unwrap();
        let statement = jawnql_sql_parser::parse_statement(
            "select name from users where age is not null order by age desc",
        )
        .unwrap();
        let plan = jawnql_planner::lowering::lower_statement(&statement).unwrap();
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
        assert_eq!(
            rows,
            vec![
                vec![Value::Text("amy".to_string())],
                vec![Value::Text("bo".to_string())],
            ]
        );
    }

    #[test]
    fn converts_null_cells_and_refuses_typed_document_values() {
        let path = temp_path("values");
        let def = definition();
        let mut store = Store::create(&path, &KEY, 0, StoreOptions::default()).unwrap();
        let directory = store.create_table_store().unwrap();
        let (_row_page, directory) = store
            .table_insert(&def, directory, &row(7, "null-age", None))
            .unwrap();
        store.commit().unwrap();

        let loaded = load_table(
            &store,
            &StorageSource {
                definition: &def,
                directory_page: directory,
            },
        )
        .unwrap();
        assert_eq!(loaded.name, "users");
        assert_eq!(loaded.columns, vec!["id", "name", "age"]);
        assert_eq!(
            loaded.rows,
            vec![vec![
                Value::Int(7),
                Value::Text("null-age".to_string()),
                Value::Null,
            ]]
        );

        let (_row_page, directory) = store
            .table_insert(
                &def,
                directory,
                &vec![
                    Some(PlanValue::Int(8)),
                    Some(PlanValue::Array(vec![PlanValue::Int(1)])),
                    None,
                ],
            )
            .unwrap();
        store.commit().unwrap();
        let error = load_table(
            &store,
            &StorageSource {
                definition: &def,
                directory_page: directory,
            },
        )
        .unwrap_err();
        assert_eq!(error.code(), "EXEC_UNSUPPORTED_VALUE");
    }

    #[test]
    fn joins_and_aggregates_over_persisted_rows() {
        let path = temp_path("join");
        let users_def = definition();
        let orders_def = TableDef {
            name: "orders".to_string(),
            columns: vec![
                ColumnDef {
                    name: "oid".to_string(),
                    type_name: "INTEGER".to_string(),
                    nullable: false,
                },
                ColumnDef {
                    name: "user_id".to_string(),
                    type_name: "INTEGER".to_string(),
                    nullable: true,
                },
                ColumnDef {
                    name: "total".to_string(),
                    type_name: "INTEGER".to_string(),
                    nullable: true,
                },
            ],
            root_page: 0,
        };
        let mut store = Store::create(&path, &KEY, 0, StoreOptions::default()).unwrap();
        let mut users_dir = store.create_table_store().unwrap();
        for (id, name, age) in [(1, "amy", Some(34)), (2, "bo", Some(17))] {
            let (_page, next) = store
                .table_insert(&users_def, users_dir, &row(id, name, age))
                .unwrap();
            users_dir = next;
            store.commit().unwrap();
        }
        let mut orders_dir = store.create_table_store().unwrap();
        for (oid, user_id, total) in [(10, 1, 50), (11, 1, 25), (12, 2, 9)] {
            let order: Row = vec![
                Some(PlanValue::Int(oid)),
                Some(PlanValue::Int(user_id)),
                Some(PlanValue::Int(total)),
            ];
            let (_page, next) = store
                .table_insert(&orders_def, orders_dir, &order)
                .unwrap();
            orders_dir = next;
            store.commit().unwrap();
        }
        drop(store);

        let mut catalog = planner_catalog();
        catalog
            .create_table(PlanTableDef {
                name: "orders".to_string(),
                columns: vec![
                    PlanColumnDef {
                        name: "oid".to_string(),
                        ty: "INTEGER".to_string(),
                        nullable: false,
                    },
                    PlanColumnDef {
                        name: "user_id".to_string(),
                        ty: "INTEGER".to_string(),
                        nullable: true,
                    },
                    PlanColumnDef {
                        name: "total".to_string(),
                        ty: "INTEGER".to_string(),
                        nullable: true,
                    },
                ],
            })
            .unwrap();
        let reopened = Store::open(&path, &KEY).unwrap();
        let statement = jawnql_sql_parser::parse_statement(
            "select u.name, count(*), sum(o.total) from users u left join orders o on u.id = o.user_id group by u.name order by u.name",
        )
        .unwrap();
        let plan = jawnql_planner::lowering::lower_statement(&statement).unwrap();
        let compiled = compile_plan(&plan, &catalog).unwrap();
        let rows = execute_over_storage(
            &compiled.plan,
            &reopened,
            &[
                StorageSource {
                    definition: &users_def,
                    directory_page: users_dir,
                },
                StorageSource {
                    definition: &orders_def,
                    directory_page: orders_dir,
                },
            ],
        )
        .unwrap();
        let text = |value: &str| Value::Text(value.to_string());
        assert_eq!(
            rows,
            vec![
                vec![text("amy"), Value::Int(2), Value::Int(75)],
                vec![text("bo"), Value::Int(1), Value::Int(9)],
            ]
        );
    }
}
