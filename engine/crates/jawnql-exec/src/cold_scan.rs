//! Cold-columnar scan source for the normal SQL executor.
//!
//! A [`ColdTable`] is materialized into the executor's in-memory [`Table`]
//! so the existing SQL parser, planner, and plan execution semantics apply
//! unchanged. Cold values convert to SQLite storage classes; booleans become
//! integers, and cold scan failures keep their stable error code.

use jawnql_functions::Value;

use crate::{ExecError, Table, Plan};

/// One cold collection to expose to a plan.
#[derive(Debug, Clone, Copy)]
pub struct ColdSource<'a> {
    pub name: &'a str,
    pub table: &'a jawnql_cold::ColdTable,
}

fn convert_value(value: jawnql_cold::ColumnValue) -> Value {
    match value {
        jawnql_cold::ColumnValue::Null => Value::Null,
        jawnql_cold::ColumnValue::Int(value) => Value::Int(value),
        jawnql_cold::ColumnValue::Float(value) => Value::Real(value),
        jawnql_cold::ColumnValue::Text(value) => Value::Text(value),
        jawnql_cold::ColumnValue::Bool(value) => Value::Int(if value { 1 } else { 0 }),
    }
}

/// Load one cold collection into the executor's plan input.
pub fn load_table(source: ColdSource<'_>) -> Result<Table, ExecError> {
    let projection: Vec<usize> = (0..source.table.schema().len()).collect();
    let rows = source
        .table
        .scan_all(&projection)
        .map_err(ExecError::Cold)?;
    let columns: Vec<&str> = source
        .table
        .schema()
        .iter()
        .map(|column| column.name.as_str())
        .collect();
    let converted = rows
        .into_iter()
        .map(|row| row.into_iter().map(convert_value).collect())
        .collect();
    Table::new(source.name, &columns, converted)
}

/// Execute a compiled plan over one or more cold collections.
pub fn execute_over_cold(
    plan: &Plan,
    sources: &[ColdSource<'_>],
) -> Result<Vec<Vec<Value>>, ExecError> {
    let mut tables = Vec::with_capacity(sources.len());
    for source in sources {
        tables.push(load_table(*source)?);
    }
    crate::execute(plan, &tables)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::planner::compile_plan;
    use jawnql_cold::{schema_from_declared, ColdTable, ColumnValue};
    use jawnql_planner::catalog::Catalog;
    use jawnql_planner::{ColumnDef as PlanColumnDef, TableDef as PlanTableDef};

    fn power_bucket() -> ColdTable {
        let schema = schema_from_declared(&[
            ("device", "TEXT"),
            ("kind", "TEXT"),
            ("bucket_start", "epoch_ms"),
            ("battery_avg", "REAL"),
            ("webui_visible", "BOOLEAN"),
            ("plan_seconds", "DOCUMENT"),
        ])
        .unwrap();
        let mut table = ColdTable::new(&schema);
        let rows = vec![
            vec![
                ColumnValue::Text("phone".to_string()),
                ColumnValue::Text("hourly".to_string()),
                ColumnValue::Int(1000),
                ColumnValue::Float(0.5),
                ColumnValue::Bool(true),
                ColumnValue::Text("{\"plan\":1}".to_string()),
            ],
            vec![
                ColumnValue::Text("phone".to_string()),
                ColumnValue::Text("hourly".to_string()),
                ColumnValue::Int(2000),
                ColumnValue::Float(0.75),
                ColumnValue::Bool(false),
                ColumnValue::Null,
            ],
            vec![
                ColumnValue::Text("tablet".to_string()),
                ColumnValue::Text("daily".to_string()),
                ColumnValue::Int(3000),
                ColumnValue::Float(0.25),
                ColumnValue::Bool(true),
                ColumnValue::Text("{\"plan\":2}".to_string()),
            ],
            vec![
                ColumnValue::Text("tablet".to_string()),
                ColumnValue::Text("daily".to_string()),
                ColumnValue::Int(4000),
                ColumnValue::Null,
                ColumnValue::Bool(false),
                ColumnValue::Null,
            ],
        ];
        table.append_batched(&rows, 2).unwrap();
        table
            .update_row(
                1,
                vec![
                    ColumnValue::Text("phone".to_string()),
                    ColumnValue::Text("hourly".to_string()),
                    ColumnValue::Int(2000),
                    ColumnValue::Float(0.9),
                    ColumnValue::Bool(false),
                    ColumnValue::Null,
                ],
            )
            .unwrap();
        table.delete_row(3);
        table
    }

    fn catalog() -> Catalog {
        let mut catalog = Catalog::new();
        catalog
            .create_table(PlanTableDef {
                name: "power_bucket".to_string(),
                columns: vec![
                    PlanColumnDef {
                        name: "device".to_string(),
                        ty: "TEXT".to_string(),
                        nullable: true,
                    },
                    PlanColumnDef {
                        name: "kind".to_string(),
                        ty: "TEXT".to_string(),
                        nullable: true,
                    },
                    PlanColumnDef {
                        name: "bucket_start".to_string(),
                        ty: "INTEGER".to_string(),
                        nullable: true,
                    },
                    PlanColumnDef {
                        name: "battery_avg".to_string(),
                        ty: "REAL".to_string(),
                        nullable: true,
                    },
                    PlanColumnDef {
                        name: "webui_visible".to_string(),
                        ty: "INTEGER".to_string(),
                        nullable: true,
                    },
                    PlanColumnDef {
                        name: "plan_seconds".to_string(),
                        ty: "TEXT".to_string(),
                        nullable: true,
                    },
                ],
            })
            .unwrap();
        catalog
    }

    #[test]
    fn power_bucket_cold_rows_run_through_sql_parser_planner_and_executor() {
        let table = power_bucket();
        let statement = jawnql_sql_parser::parse_statement(
            "select device, battery_avg, webui_visible from power_bucket where bucket_start >= 2000 and battery_avg is not null order by bucket_start desc",
        )
        .unwrap();
        let plan = jawnql_planner::lowering::lower_statement(&statement).unwrap();
        let compiled = compile_plan(&plan, &catalog()).unwrap();
        let rows = execute_over_cold(
            &compiled.plan,
            &[ColdSource {
                name: "power_bucket",
                table: &table,
            }],
        )
        .unwrap();
        assert_eq!(
            rows,
            vec![
                vec![
                    Value::Text("tablet".to_string()),
                    Value::Real(0.25),
                    Value::Int(1),
                ],
                vec![
                    Value::Text("phone".to_string()),
                    Value::Real(0.9),
                    Value::Int(0),
                ],
            ]
        );
    }

    #[test]
    fn window_events_cold_rows_run_through_sql_parser_planner_and_executor() {
        let schema = schema_from_declared(&[
            ("uuid", "TEXT"),
            ("app", "TEXT"),
            ("event", "TEXT"),
            ("timestamp", "epoch_ms"),
            ("hostname", "TEXT"),
            ("window_id", "TEXT"),
        ])
        .unwrap();
        let mut table = ColdTable::new(&schema);
        let rows = vec![
            vec![
                ColumnValue::Text("w1".to_string()),
                ColumnValue::Text("settings".to_string()),
                ColumnValue::Text("focus".to_string()),
                ColumnValue::Int(1000),
                ColumnValue::Text("dev-box".to_string()),
                ColumnValue::Text("42".to_string()),
            ],
            vec![
                ColumnValue::Text("w2".to_string()),
                ColumnValue::Text("appointments".to_string()),
                ColumnValue::Text("blur".to_string()),
                ColumnValue::Int(2000),
                ColumnValue::Null,
                ColumnValue::Text("7".to_string()),
            ],
            vec![
                ColumnValue::Text("w3".to_string()),
                ColumnValue::Text("settings".to_string()),
                ColumnValue::Text("focus".to_string()),
                ColumnValue::Int(3000),
                ColumnValue::Text("dev-box".to_string()),
                ColumnValue::Text("43".to_string()),
            ],
        ];
        table.append_batched(&rows, 2).unwrap();
        let mut catalog = Catalog::new();
        catalog
            .create_table(PlanTableDef {
                name: "window_events".to_string(),
                columns: vec![
                    PlanColumnDef {
                        name: "uuid".to_string(),
                        ty: "TEXT".to_string(),
                        nullable: true,
                    },
                    PlanColumnDef {
                        name: "app".to_string(),
                        ty: "TEXT".to_string(),
                        nullable: true,
                    },
                    PlanColumnDef {
                        name: "event".to_string(),
                        ty: "TEXT".to_string(),
                        nullable: true,
                    },
                    PlanColumnDef {
                        name: "timestamp".to_string(),
                        ty: "INTEGER".to_string(),
                        nullable: true,
                    },
                    PlanColumnDef {
                        name: "hostname".to_string(),
                        ty: "TEXT".to_string(),
                        nullable: true,
                    },
                    PlanColumnDef {
                        name: "window_id".to_string(),
                        ty: "TEXT".to_string(),
                        nullable: true,
                    },
                ],
            })
            .unwrap();
        let statement =
            jawnql_sql_parser::parse_statement(
                "select uuid, app, event from window_events where timestamp >= 1500 and app = 'settings' order by timestamp desc",
            )
            .unwrap();
        let plan = jawnql_planner::lowering::lower_statement(&statement).unwrap();
        let compiled = compile_plan(&plan, &catalog).unwrap();
        let cold_rows = execute_over_cold(
            &compiled.plan,
            &[ColdSource {
                name: "window_events",
                table: &table,
            }],
        )
        .unwrap();
        assert_eq!(
            cold_rows,
            vec![vec![
                Value::Text("w3".to_string()),
                Value::Text("settings".to_string()),
                Value::Text("focus".to_string()),
            ]]
        );
    }
}
