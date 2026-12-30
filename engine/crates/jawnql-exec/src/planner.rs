//! Compile the planner's typed logical IR into the executor's row plan.
//!
//! The SQL front-end lowers statements into [`jawnql_planner::Plan`] with
//! columns named by string and `jawnql_types::Value` literals; the executor
//! runs a column-indexed [`Plan`] over [`Value`] rows. This module is the
//! boundary: it resolves column names against the planner catalog, converts
//! literals to SQLite storage classes and turns planner nodes into executor
//! nodes, refusing every unsupported node or expression explicitly rather
//! than dropping a clause or its NULL semantics.

use jawnql_functions::Value;
use jawnql_planner::catalog::Catalog;
use jawnql_planner::{
    BinOp as PlanBinOp, Expr as PlanExpr, OrderKey as PlanOrderKey, Plan as PlanNode,
    UnOp as PlanUnOp,
};
use jawnql_types::Value as PlanValue;

use crate::{BinOp, ExecError, Expr, Plan};

/// A compiled plan together with its output column names by position
/// (`None` for a projected expression that has no column name).
#[derive(Debug, Clone, PartialEq)]
pub struct CompiledPlan {
    pub plan: Plan,
    pub columns: Vec<Option<String>>,
}

/// Compile one planner plan for execution against tables named by [`table`](Plan::Scan).
pub fn compile_plan(plan: &PlanNode, catalog: &Catalog) -> Result<CompiledPlan, ExecError> {
    match plan {
        PlanNode::Scan { table, columns } => compile_scan(table, columns, catalog),
        PlanNode::IndexLookup {
            table,
            index,
            keys,
            lower,
            lower_inclusive,
            upper,
            upper_inclusive,
        } => compile_index_lookup(
            table,
            index,
            keys,
            lower,
            *lower_inclusive,
            upper,
            *upper_inclusive,
            catalog,
        ),
        PlanNode::Filter { input, predicate } => {
            let inner = compile_plan(input, catalog)?;
            let predicate = compile_expr(predicate, &inner.columns)?;
            Ok(CompiledPlan {
                plan: Plan::Filter {
                    input: Box::new(inner.plan),
                    predicate,
                },
                columns: inner.columns,
            })
        }
        PlanNode::Project { input, columns } => {
            let inner = compile_plan(input, catalog)?;
            let exprs = columns
                .iter()
                .map(|expr| compile_expr(expr, &inner.columns))
                .collect::<Result<Vec<_>, _>>()?;
            let names = columns.iter().map(output_name).collect();
            Ok(CompiledPlan {
                plan: Plan::Project {
                    input: Box::new(inner.plan),
                    exprs,
                },
                columns: names,
            })
        }
        PlanNode::Order { input, keys } => compile_order(input, keys, catalog),
        PlanNode::Limit {
            input,
            limit,
            offset,
        } => {
            let inner = compile_plan(input, catalog)?;
            let count = usize::try_from(*limit).map_err(|_| {
                ExecError::UnsupportedPlan("LIMIT exceeds the executable row count".to_string())
            })?;
            let offset = usize::try_from(*offset).map_err(|_| {
                ExecError::UnsupportedPlan("OFFSET exceeds the executable row count".to_string())
            })?;
            Ok(CompiledPlan {
                plan: Plan::Limit {
                    input: Box::new(inner.plan),
                    count,
                    offset,
                },
                columns: inner.columns,
            })
        }
        PlanNode::Insert { .. } | PlanNode::Update { .. } | PlanNode::Delete { .. } => {
            Err(ExecError::UnsupportedPlan(format!(
                "plan node {} is a write: use store_write::compile_insert for storage writes",
                plan_node_name(plan)
            )))
        }
        other => Err(ExecError::UnsupportedPlan(format!(
            "plan node {} is not executable yet",
            plan_node_name(other)
        ))),
    }
}

fn compile_scan(
    table: &str,
    columns: &[String],
    catalog: &Catalog,
) -> Result<CompiledPlan, ExecError> {
    let definition = catalog
        .table(table)
        .ok_or_else(|| ExecError::UnknownTable(table.to_string()))?;
    let layout: Vec<Option<String>> = definition
        .columns
        .iter()
        .map(|column| Some(column.name.clone()))
        .collect();
    let scan = Plan::Scan(table.to_string());
    if columns.is_empty() {
        return Ok(CompiledPlan {
            plan: scan,
            columns: layout,
        });
    }
    let mut exprs = Vec::with_capacity(columns.len());
    let mut names = Vec::with_capacity(columns.len());
    for name in columns {
        let idx = find_column(&layout, name)
            .ok_or_else(|| ExecError::UnknownColumn(name.clone()))?;
        exprs.push(Expr::Column(idx));
        names.push(Some(name.clone()));
    }
    Ok(CompiledPlan {
        plan: Plan::Project {
            input: Box::new(scan),
            exprs,
        },
        columns: names,
    })
}

#[allow(clippy::too_many_arguments)]
fn compile_index_lookup(
    table: &str,
    index: &str,
    keys: &[PlanValue],
    lower: &Option<PlanValue>,
    lower_inclusive: bool,
    upper: &Option<PlanValue>,
    upper_inclusive: bool,
    catalog: &Catalog,
) -> Result<CompiledPlan, ExecError> {
    let definition = catalog
        .table(table)
        .ok_or_else(|| ExecError::UnknownTable(table.to_string()))?;
    let layout: Vec<Option<String>> = definition
        .columns
        .iter()
        .map(|column| Some(column.name.clone()))
        .collect();
    let definition_index = catalog
        .index(index)
        .ok_or_else(|| ExecError::UnknownIndex(index.to_string()))?;
    if definition_index.table != table {
        return Err(ExecError::UnsupportedPlan(format!(
            "index {index} belongs to table {}, not {table}",
            definition_index.table
        )));
    }

    let mut predicate: Option<Expr> = None;
    for (position, value) in keys.iter().enumerate() {
        let column = definition_index.columns.get(position).ok_or_else(|| {
            ExecError::UnsupportedPlan(format!(
                "index {index} has no key at position {position}"
            ))
        })?;
        let index_column = plain_index_column(index, column, &layout)?;
        let comparison = Expr::Binary(
            Box::new(Expr::Column(index_column)),
            BinOp::Eq,
            Box::new(Expr::Literal(convert_value(value)?)),
        );
        predicate = Some(combine_and(predicate, comparison));
    }
    if lower.is_some() || upper.is_some() {
        let position = keys.len();
        let column = definition_index.columns.get(position).ok_or_else(|| {
            ExecError::UnsupportedPlan(format!(
                "index {index} has no range key at position {position}"
            ))
        })?;
        let index_column = plain_index_column(index, column, &layout)?;
        if let Some(value) = lower {
            let op = if lower_inclusive {
                BinOp::Ge
            } else {
                BinOp::Gt
            };
            let comparison = Expr::Binary(
                Box::new(Expr::Column(index_column)),
                op,
                Box::new(Expr::Literal(convert_value(value)?)),
            );
            predicate = Some(combine_and(predicate, comparison));
        }
        if let Some(value) = upper {
            let op = if upper_inclusive {
                BinOp::Le
            } else {
                BinOp::Lt
            };
            let comparison = Expr::Binary(
                Box::new(Expr::Column(index_column)),
                op,
                Box::new(Expr::Literal(convert_value(value)?)),
            );
            predicate = Some(combine_and(predicate, comparison));
        }
    }

    let scan = Plan::Scan(table.to_string());
    let plan = match predicate {
        Some(predicate) => Plan::Filter {
            input: Box::new(scan),
            predicate,
        },
        None => scan,
    };
    Ok(CompiledPlan {
        plan,
        columns: layout,
    })
}

fn compile_order(
    input: &PlanNode,
    keys: &[PlanOrderKey],
    catalog: &Catalog,
) -> Result<CompiledPlan, ExecError> {
    // The planner lowers ORDER BY above Project and keeps the key's source
    // column name. Sorting the source rows before projecting yields the same
    // order and lets a key name a column the projection drops, as SQLite
    // allows; fall back to sorting the projected rows when a key cannot be
    // resolved from the source layout.
    if let PlanNode::Project { input: source, columns } = input {
        if let Ok(inner) = compile_plan(source, catalog) {
            if let Ok(sort_keys) = resolve_sort_keys(keys, &inner.columns) {
                let exprs = columns
                    .iter()
                    .map(|expr| compile_expr(expr, &inner.columns))
                    .collect::<Result<Vec<_>, _>>()?;
                let names = columns.iter().map(output_name).collect();
                let sorted = Plan::Sort {
                    input: Box::new(inner.plan),
                    keys: sort_keys,
                };
                return Ok(CompiledPlan {
                    plan: Plan::Project {
                        input: Box::new(sorted),
                        exprs,
                    },
                    columns: names,
                });
            }
        }
    }
    let inner = compile_plan(input, catalog)?;
    let sort_keys = resolve_sort_keys(keys, &inner.columns)?;
    Ok(CompiledPlan {
        plan: Plan::Sort {
            input: Box::new(inner.plan),
            keys: sort_keys,
        },
        columns: inner.columns,
    })
}

fn resolve_sort_keys(
    keys: &[PlanOrderKey],
    layout: &[Option<String>],
) -> Result<Vec<(usize, bool)>, ExecError> {
    let mut resolved = Vec::with_capacity(keys.len());
    for key in keys {
        let PlanExpr::Column(name) = &key.expr else {
            return Err(ExecError::UnsupportedPlan(
                "ORDER BY expression that is not a column".to_string(),
            ));
        };
        let idx =
            find_column(layout, name).ok_or_else(|| ExecError::UnknownColumn(name.clone()))?;
        resolved.push((idx, key.desc));
    }
    Ok(resolved)
}

pub(crate) fn compile_expr(expr: &PlanExpr, layout: &[Option<String>]) -> Result<Expr, ExecError> {
    match expr {
        PlanExpr::Literal(value) => Ok(Expr::Literal(convert_value(value)?)),
        PlanExpr::Column(name) => {
            let idx = find_column(layout, name)
                .ok_or_else(|| ExecError::UnknownColumn(name.clone()))?;
            Ok(Expr::Column(idx))
        }
        PlanExpr::Binary { op, left, right } => {
            let op = match op {
                PlanBinOp::Eq => BinOp::Eq,
                PlanBinOp::Ne => BinOp::Ne,
                PlanBinOp::Lt => BinOp::Lt,
                PlanBinOp::Le => BinOp::Le,
                PlanBinOp::Gt => BinOp::Gt,
                PlanBinOp::Ge => BinOp::Ge,
                PlanBinOp::Add => BinOp::Add,
                PlanBinOp::Sub => BinOp::Sub,
                PlanBinOp::Mul => BinOp::Mul,
                PlanBinOp::Div => BinOp::Div,
                PlanBinOp::Mod => BinOp::Mod,
                PlanBinOp::Concat => BinOp::Concat,
                PlanBinOp::BitAnd => BinOp::BitAnd,
                PlanBinOp::BitOr => BinOp::BitOr,
                PlanBinOp::ShiftLeft => BinOp::ShiftLeft,
                PlanBinOp::ShiftRight => BinOp::ShiftRight,
                PlanBinOp::And => BinOp::And,
                PlanBinOp::Or => BinOp::Or,
                PlanBinOp::Like => BinOp::Like,
                PlanBinOp::Glob => BinOp::Glob,
                PlanBinOp::Regexp => {
                    return Err(ExecError::UnsupportedPlan(
                        "REGEXP comparison".to_string(),
                    ));
                }
            };
            Ok(Expr::Binary(
                Box::new(compile_expr(left, layout)?),
                op,
                Box::new(compile_expr(right, layout)?),
            ))
        }
        PlanExpr::Unary { op, expr } => {
            let inner = compile_expr(expr, layout)?;
            match op {
                PlanUnOp::Not => Ok(Expr::Not(Box::new(inner))),
                PlanUnOp::BitNot => Ok(Expr::BitNot(Box::new(inner))),
                PlanUnOp::Neg => Ok(Expr::Binary(
                    Box::new(Expr::Literal(Value::Int(0))),
                    BinOp::Sub,
                    Box::new(inner),
                )),
                PlanUnOp::IsNull => Ok(Expr::IsNull(Box::new(inner))),
                PlanUnOp::IsNotNull => Ok(Expr::Binary(
                    Box::new(Expr::IsNull(Box::new(inner))),
                    BinOp::Eq,
                    Box::new(Expr::Literal(Value::Int(0))),
                )),
            }
        }
        PlanExpr::Case {
            when,
            then,
            otherwise,
        } => Ok(Expr::Case {
            when: Box::new(compile_expr(when, layout)?),
            then: Box::new(compile_expr(then, layout)?),
            otherwise: Box::new(compile_expr(otherwise, layout)?),
        }),
        PlanExpr::Cast { expr, type_name } => Ok(Expr::Cast(
            Box::new(compile_expr(expr, layout)?),
            type_name.clone(),
        )),
        PlanExpr::Function {
            name,
            args,
            distinct,
        } => {
            if *distinct {
                return Err(ExecError::UnsupportedPlan(format!(
                    "DISTINCT function {name}"
                )));
            }
            if is_aggregate_name(name) {
                return Err(ExecError::UnsupportedPlan(format!(
                    "aggregate function {name} needs an Aggregate plan node"
                )));
            }
            let args = args
                .iter()
                .map(|arg| compile_expr(arg, layout))
                .collect::<Result<Vec<_>, _>>()?;
            Ok(Expr::Func(name.clone(), args))
        }
        PlanExpr::Aggregate { .. } => {
            Err(ExecError::UnsupportedPlan("aggregate expression".to_string()))
        }
        PlanExpr::PathExtract { .. } => Err(ExecError::UnsupportedPlan(
            "document path extraction".to_string(),
        )),
        PlanExpr::Search { .. } => Err(ExecError::UnsupportedPlan(
            "search expression".to_string(),
        )),
    }
}

pub(crate) fn convert_value(value: &PlanValue) -> Result<Value, ExecError> {
    match value {
        PlanValue::Null => Ok(Value::Null),
        // SQLite has no BOOLEAN storage class: TRUE/FALSE are 1/0.
        PlanValue::Bool(flag) => Ok(Value::Int(i64::from(*flag))),
        PlanValue::Int(number) => Ok(Value::Int(*number)),
        PlanValue::Float(number) => Ok(Value::Real(*number)),
        PlanValue::Text(text) => Ok(Value::Text(text.clone())),
        PlanValue::Bytes(bytes) => Ok(Value::Blob(bytes.clone())),
        other => Err(ExecError::UnsupportedValue(format!(
            "value {other:?} has no SQLite storage class in the executor yet"
        ))),
    }
}

fn plain_index_column(
    index: &str,
    column: &str,
    layout: &[Option<String>],
) -> Result<usize, ExecError> {
    if column.is_empty() || !column.chars().all(|c| c.is_ascii_alphanumeric() || c == '_') {
        return Err(ExecError::UnsupportedPlan(format!(
            "index {index} key {column:?} is an expression key, not a column"
        )));
    }
    find_column(layout, column).ok_or_else(|| ExecError::UnknownColumn(column.to_string()))
}

fn combine_and(left: Option<Expr>, right: Expr) -> Expr {
    match left {
        Some(left) => Expr::Binary(Box::new(left), BinOp::And, Box::new(right)),
        None => right,
    }
}

fn output_name(expr: &PlanExpr) -> Option<String> {
    match expr {
        PlanExpr::Column(name) => Some(name.clone()),
        _ => None,
    }
}

fn find_column(layout: &[Option<String>], name: &str) -> Option<usize> {
    layout.iter().position(|column| column.as_deref() == Some(name))
}

fn is_aggregate_name(name: &str) -> bool {
    matches!(
        name.to_ascii_lowercase().as_str(),
        "count" | "sum" | "total" | "avg" | "min" | "max" | "group_concat"
    )
}

fn plan_node_name(plan: &PlanNode) -> &'static str {
    match plan {
        PlanNode::Scan { .. } => "scan",
        PlanNode::IndexLookup { .. } => "index lookup",
        PlanNode::Filter { .. } => "filter",
        PlanNode::Project { .. } => "project",
        PlanNode::PathExtract { .. } => "path extract",
        PlanNode::Join { .. } => "join",
        PlanNode::Aggregate { .. } => "aggregate",
        PlanNode::Order { .. } => "order",
        PlanNode::Limit { .. } => "limit",
        PlanNode::Search { .. } => "search",
        PlanNode::PathIndexLookup { .. } => "path index lookup",
        PlanNode::Insert { .. } => "insert",
        PlanNode::Update { .. } => "update",
        PlanNode::Delete { .. } => "delete",
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::{eval_expr, execute, Table};
    use jawnql_planner::{
        ColumnDef as PlanColumnDef, IndexDef as PlanIndexDef, IndexKind,
        TableDef as PlanTableDef,
    };

    fn t(text: &str) -> Value {
        Value::Text(text.to_string())
    }

    fn catalog() -> Catalog {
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
                    PlanColumnDef {
                        name: "city".to_string(),
                        ty: "TEXT".to_string(),
                        nullable: true,
                    },
                ],
            })
            .unwrap();
        catalog
            .create_table(PlanTableDef {
                name: "items".to_string(),
                columns: vec![
                    PlanColumnDef {
                        name: "a".to_string(),
                        ty: "INTEGER".to_string(),
                        nullable: true,
                    },
                    PlanColumnDef {
                        name: "b".to_string(),
                        ty: "INTEGER".to_string(),
                        nullable: true,
                    },
                    PlanColumnDef {
                        name: "c".to_string(),
                        ty: "TEXT".to_string(),
                        nullable: true,
                    },
                ],
            })
            .unwrap();
        catalog
            .create_index(PlanIndexDef {
                name: "items_ab".to_string(),
                table: "items".to_string(),
                columns: vec!["a".to_string(), "b".to_string()],
                kind: IndexKind::BTree,
                predicate: None,
            })
            .unwrap();
        catalog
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

    fn items() -> Table {
        Table::new(
            "items",
            &["a", "b", "c"],
            vec![
                vec![Value::Int(7), Value::Int(3), t("x")],
                vec![Value::Int(7), Value::Int(2), t("y")],
                vec![Value::Int(7), Value::Int(9), t("z")],
                vec![Value::Int(7), Value::Int(10), t("w")],
                vec![Value::Int(8), Value::Int(4), t("v")],
                vec![Value::Int(7), Value::Int(4), t("tool")],
            ],
        )
        .unwrap()
    }

    #[test]
    fn compiles_lowered_sql_select_and_executes_it() {
        let statement = jawnql_sql_parser::parse_statement(
            "select name from users where age > 20 order by age desc limit 2",
        )
        .unwrap();
        let plan = jawnql_planner::lowering::lower_statement(&statement).unwrap();
        let compiled = compile_plan(&plan, &catalog()).unwrap();
        assert_eq!(compiled.columns, vec![Some("name".to_string())]);
        let rows = execute(&compiled.plan, &[users()]).unwrap();
        assert_eq!(rows, vec![vec![t("cy")], vec![t("amy")]]);
    }

    #[test]
    fn compiles_lowered_sql_bitwise_select_and_executes_it() {
        let statement = jawnql_sql_parser::parse_statement(
            "select name, ~age, age & 18, age >> 1 from users where id & 1 = 1",
        )
        .unwrap();
        let plan = jawnql_planner::lowering::lower_statement(&statement).unwrap();
        let compiled = compile_plan(&plan, &catalog()).unwrap();
        let rows = execute(&compiled.plan, &[users()]).unwrap();
        assert_eq!(
            rows,
            vec![
                vec![t("amy"), Value::Int(-35), Value::Int(2), Value::Int(17)],
                vec![t("cy"), Value::Int(-53), Value::Int(16), Value::Int(26)],
            ]
        );
    }

    #[test]
    fn compiles_index_lookup_equality_and_range_bounds() {
        let plan = PlanNode::IndexLookup {
            table: "items".to_string(),
            index: "items_ab".to_string(),
            keys: vec![PlanValue::Int(7)],
            lower: Some(PlanValue::Int(2)),
            lower_inclusive: false,
            upper: Some(PlanValue::Int(9)),
            upper_inclusive: true,
        };
        let compiled = compile_plan(&plan, &catalog()).unwrap();
        assert!(matches!(
            compiled.plan,
            Plan::Filter { ref predicate, .. }
                if matches!(predicate, Expr::Binary(_, BinOp::And, _))
        ));
        let rows = execute(&compiled.plan, &[items()]).unwrap();
        let labels: Vec<Value> = rows.iter().map(|row| row[2].clone()).collect();
        assert_eq!(labels, vec![t("x"), t("z"), t("tool")]);
    }

    #[test]
    fn compiles_unary_and_bool_expressions_with_sql_null_semantics() {
        let layout: Vec<Option<String>> = ["id", "name", "age", "city"]
            .iter()
            .map(|column| Some(column.to_string()))
            .collect();
        let not_null_age = PlanExpr::Unary {
            op: PlanUnOp::Not,
            expr: Box::new(PlanExpr::Unary {
                op: PlanUnOp::IsNull,
                expr: Box::new(PlanExpr::col("age")),
            }),
        };
        let compiled = compile_expr(&not_null_age, &layout).unwrap();
        let amy = [Value::Int(1), t("amy"), Value::Int(34), t("lyon")];
        let di = [Value::Int(4), t("di"), Value::Null, t("oslo")];
        assert_eq!(eval_expr(&compiled, &amy).unwrap(), Value::Int(1));
        assert_eq!(eval_expr(&compiled, &di).unwrap(), Value::Int(0));

        let is_not_null = PlanExpr::Unary {
            op: PlanUnOp::IsNotNull,
            expr: Box::new(PlanExpr::col("age")),
        };
        let compiled_not_null = compile_expr(&is_not_null, &layout).unwrap();
        assert_eq!(eval_expr(&compiled_not_null, &amy).unwrap(), Value::Int(1));
        assert_eq!(eval_expr(&compiled_not_null, &di).unwrap(), Value::Int(0));

        let not_bool = PlanExpr::Unary {
            op: PlanUnOp::Not,
            expr: Box::new(PlanExpr::Literal(PlanValue::Bool(true))),
        };
        assert_eq!(
            eval_expr(&compile_expr(&not_bool, &layout).unwrap(), &[]).unwrap(),
            Value::Int(0),
            "NOT TRUE is 0 and TRUE converts to 1"
        );
        let not_null = PlanExpr::Unary {
            op: PlanUnOp::Not,
            expr: Box::new(PlanExpr::Literal(PlanValue::Null)),
        };
        assert_eq!(
            eval_expr(&compile_expr(&not_null, &layout).unwrap(), &[]).unwrap(),
            Value::Null,
            "NOT NULL stays NULL"
        );

        let negated = PlanExpr::Unary {
            op: PlanUnOp::Neg,
            expr: Box::new(PlanExpr::col("age")),
        };
        assert_eq!(
            eval_expr(&compile_expr(&negated, &layout).unwrap(), &amy).unwrap(),
            Value::Int(-34)
        );
    }

    #[test]
    fn refuses_unsupported_plans_and_unknown_names() {
        let catalog = catalog();
        let aggregate = PlanNode::Aggregate {
            input: Box::new(PlanNode::scan("users")),
            group_by: Vec::new(),
            aggs: Vec::new(),
        };
        assert_eq!(
            compile_plan(&aggregate, &catalog).unwrap_err().code(),
            "EXEC_UNSUPPORTED_PLAN"
        );
        let delete = PlanNode::Delete {
            table: "users".to_string(),
            predicate: None,
        };
        assert_eq!(
            compile_plan(&delete, &catalog).unwrap_err().code(),
            "EXEC_UNSUPPORTED_PLAN"
        );

        let unknown_column = PlanNode::scan("users").filter(PlanExpr::eq(
            PlanExpr::col("nope"),
            PlanExpr::lit(PlanValue::Int(1)),
        ));
        assert_eq!(
            compile_plan(&unknown_column, &catalog).unwrap_err().code(),
            "EXEC_UNKNOWN_COLUMN"
        );
        assert_eq!(
            compile_plan(&PlanNode::scan("ghosts"), &catalog)
                .unwrap_err()
                .code(),
            "EXEC_UNKNOWN_TABLE"
        );
        let unknown_index = PlanNode::IndexLookup {
            table: "items".to_string(),
            index: "missing".to_string(),
            keys: Vec::new(),
            lower: None,
            lower_inclusive: false,
            upper: None,
            upper_inclusive: false,
        };
        assert_eq!(
            compile_plan(&unknown_index, &catalog).unwrap_err().code(),
            "EXEC_UNKNOWN_INDEX"
        );

        let aggregate_fn = PlanNode::scan("users").project(vec![PlanExpr::Function {
            name: "count".to_string(),
            args: vec![PlanExpr::col("id")],
            distinct: false,
        }]);
        assert_eq!(
            compile_plan(&aggregate_fn, &catalog).unwrap_err().code(),
            "EXEC_UNSUPPORTED_PLAN"
        );
    }
}
