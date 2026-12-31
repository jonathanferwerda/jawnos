//! Service-side IR query execution (slice 10, job 00001046).
//!
//! `Opcode::IrQuery` carries the canonical-JSON logical IR plan that
//! `DBD::JawnQL::Backend::run_ir` (`JawnOS::DB`) sends in the
//! `[u16 version=1][u32 plan_len][plan]` envelope (`queue::decode_ir_body`).
//! This module decodes the JSON plan into the landed `jawnql_planner::Plan`
//! (scan/filter/project/order/limit/aggregate), materialises the referenced
//! collections from the handler's stored rows (`scan` closure returning
//! `(key, value bytes)`), compiles with `jawnql_exec::planner::compile_plan`
//! and executes with `jawnql_exec::execute`, then replies with the JSON object
//! `DBD::JawnQL::Backend` expects: `{columns, rows, rows_affected,
//! last_insert_id}`. Row values are plain JSON arrays preserving SQLite
//! storage classes (the bench/dual-read row shape). Unsupported plan nodes are
//! refused with `SVC_UNSUPPORTED` and a clear message.

use jawnql_exec::planner::compile_plan;
use jawnql_functions::Value as ExecValue;
use jawnql_planner::catalog::Catalog;
use jawnql_planner::{
    AggKind, BinOp, ColumnDef, Expr, OrderKey, Plan, TableDef, UnOp,
};
use jawnql_types::Value as PlanValue;
use serde_json::{json, Value as Json};

use crate::ServiceError;

fn unsupported(message: impl Into<String>) -> ServiceError {
    ServiceError::Unsupported(message.into())
}

fn bad(message: impl Into<String>) -> ServiceError {
    ServiceError::BadFrame(message.into())
}

/// Decode+execute one `IrQuery` body; `scan(table)` returns the live
/// `(key, value bytes)` rows of one collection.
pub fn execute_ir_body<F>(payload: &[u8], mut scan: F) -> Result<Vec<u8>, ServiceError>
where
    F: FnMut(&str) -> Vec<(String, Vec<u8>)>,
{
    let (version, plan_bytes) = crate::queue::decode_ir_body(payload)?;
    if version != crate::queue::IR_BODY_VERSION {
        return Err(unsupported(format!(
            "IR body version {version} is not supported"
        )));
    }
    let reply = execute_ir_json(&plan_bytes, &mut scan)?;
    Ok(reply.into_bytes())
}

/// Decode the JSON plan bytes and execute, returning the JSON reply text.
pub fn execute_ir_json<F>(plan_bytes: &[u8], scan: &mut F) -> Result<String, ServiceError>
where
    F: FnMut(&str) -> Vec<(String, Vec<u8>)>,
{
    let json: Json = serde_json::from_slice(plan_bytes)
        .map_err(|e| bad(format!("IR plan is not valid JSON: {e}")))?;
    let plan = plan_from_json(&json)?;
    let reply = execute_plan_json(&plan, scan)?;
    serde_json::to_string(&reply).map_err(|e| ServiceError::Handler(format!("IR reply JSON: {e}")))
}

/// Convert the canonical-JSON plan hashref into the planner's `Plan`.
pub fn plan_from_json(json: &Json) -> Result<Plan, ServiceError> {
    let node = json
        .as_object()
        .ok_or_else(|| unsupported("IR plan must be a JSON object"))?;
    let kind = node
        .get("plan")
        .and_then(Json::as_str)
        .ok_or_else(|| unsupported("IR plan node needs a string 'plan' field"))?;
    match kind.to_ascii_lowercase().as_str() {
        "scan" => {
            let table = node
                .get("table")
                .and_then(Json::as_str)
                .ok_or_else(|| unsupported("IR scan needs a 'table'"))?
                .to_string();
            let mut columns = Vec::new();
            if let Some(items) = node.get("columns").and_then(Json::as_array) {
                for item in items {
                    match item {
                        Json::String(name) => columns.push(name.clone()),
                        Json::Object(_) => {
                            if let Some(name) = item
                                .get("name")
                                .or_else(|| item.get("column"))
                                .and_then(Json::as_str)
                            {
                                columns.push(name.to_string());
                            }
                        }
                        _ => {}
                    }
                }
            }
            Ok(Plan::Scan { table, columns })
        }
        "filter" => {
            let input = Box::new(plan_from_json(
                node.get("input")
                    .ok_or_else(|| unsupported("IR filter needs 'input'"))?,
            )?);
            let predicate = expr_from_json(
                node.get("predicate")
                    .ok_or_else(|| unsupported("IR filter needs 'predicate'"))?,
            )?;
            Ok(Plan::Filter { input, predicate })
        }
        "project" => {
            let input = Box::new(plan_from_json(
                node.get("input")
                    .ok_or_else(|| unsupported("IR project needs 'input'"))?,
            )?);
            let items = node
                .get("columns")
                .and_then(Json::as_array)
                .ok_or_else(|| unsupported("IR project needs 'columns'"))?;
            let mut columns = Vec::with_capacity(items.len());
            for item in items {
                columns.push(expr_from_json(item)?);
            }
            Ok(Plan::Project { input, columns })
        }
        "order" => {
            let input = Box::new(plan_from_json(
                node.get("input")
                    .ok_or_else(|| unsupported("IR order needs 'input'"))?,
            )?);
            let items = node
                .get("keys")
                .and_then(Json::as_array)
                .ok_or_else(|| unsupported("IR order needs 'keys'"))?;
            let mut keys = Vec::with_capacity(items.len());
            for item in items {
                let expr = expr_from_json(
                    item.get("expr")
                        .ok_or_else(|| unsupported("IR order key needs 'expr'"))?,
                )?;
                let desc = match item.get("desc") {
                    Some(Json::Bool(flag)) => *flag,
                    Some(Json::Number(n)) => n.as_i64().unwrap_or(0) != 0,
                    _ => false,
                };
                keys.push(OrderKey { expr, desc });
            }
            Ok(Plan::Order { input, keys })
        }
        "limit" => {
            let input = Box::new(plan_from_json(
                node.get("input")
                    .ok_or_else(|| unsupported("IR limit needs 'input'"))?,
            )?);
            let limit = node
                .get("limit")
                .and_then(Json::as_u64)
                .unwrap_or(0);
            let offset = node
                .get("offset")
                .and_then(Json::as_u64)
                .unwrap_or(0);
            Ok(Plan::Limit { input, limit, offset })
        }
        "aggregate" => {
            let input = Box::new(plan_from_json(
                node.get("input")
                    .ok_or_else(|| unsupported("IR aggregate needs 'input'"))?,
            )?);
            let mut group_by = Vec::new();
            if let Some(items) = node.get("group_by").and_then(Json::as_array) {
                for item in items {
                    group_by.push(expr_from_json(item)?);
                }
            }
            let mut aggs = Vec::new();
            if let Some(items) = node.get("aggs").and_then(Json::as_array) {
                for item in items {
                    if item.get("type").and_then(Json::as_str) == Some("aggregate") {
                        aggs.push(expr_from_json(item)?);
                    } else if let (Some(kind), Some(expr)) = (item.get("kind"), item.get("expr")) {
                        let kind = agg_kind(kind.as_str().unwrap_or(""))?;
                        aggs.push(Expr::Aggregate {
                            kind,
                            expr: Box::new(expr_from_json(expr)?),
                        });
                    } else {
                        return Err(unsupported(
                            "IR aggregate entry must be an aggregate expr or {kind, expr}",
                        ));
                    }
                }
            }
            Ok(Plan::Aggregate { input, group_by, aggs })
        }
        other => Err(unsupported(format!(
            "IR plan node '{other}' is not supported"
        ))),
    }
}

fn agg_kind(text: &str) -> Result<AggKind, ServiceError> {
    match text.to_ascii_lowercase().as_str() {
        "count" => Ok(AggKind::Count),
        "sum" => Ok(AggKind::Sum),
        "avg" => Ok(AggKind::Avg),
        "min" => Ok(AggKind::Min),
        "max" => Ok(AggKind::Max),
        other => Err(unsupported(format!(
            "IR aggregate kind '{other}' is not supported"
        ))),
    }
}

/// Convert one canonical-JSON expression node into `jawnql_planner::Expr`.
pub fn expr_from_json(json: &Json) -> Result<Expr, ServiceError> {
    let node = json
        .as_object()
        .ok_or_else(|| unsupported("IR expr must be a JSON object"))?;
    let kind = node
        .get("type")
        .and_then(Json::as_str)
        .ok_or_else(|| unsupported("IR expr needs a string 'type'"))?;
    match kind.to_ascii_lowercase().as_str() {
        "column" => {
            let name = node
                .get("name")
                .and_then(Json::as_str)
                .ok_or_else(|| unsupported("IR column expr needs 'name'"))?;
            Ok(Expr::Column(name.to_string()))
        }
        "literal" => {
            let value = node.get("value").unwrap_or(&Json::Null);
            Ok(Expr::Literal(plan_value(value)))
        }
        "binary" => {
            let op = bin_op(
                node.get("op")
                    .and_then(Json::as_str)
                    .ok_or_else(|| unsupported("IR binary expr needs 'op'"))?,
            )?;
            let left = Box::new(expr_from_json(
                node.get("left")
                    .ok_or_else(|| unsupported("IR binary expr needs 'left'"))?,
            )?);
            let right = Box::new(expr_from_json(
                node.get("right")
                    .ok_or_else(|| unsupported("IR binary expr needs 'right'"))?,
            )?);
            Ok(Expr::Binary { op, left, right })
        }
        "unary" => {
            let op = un_op(
                node.get("op")
                    .and_then(Json::as_str)
                    .ok_or_else(|| unsupported("IR unary expr needs 'op'"))?,
            )?;
            let expr = Box::new(expr_from_json(
                node.get("expr")
                    .or_else(|| node.get("operand"))
                    .ok_or_else(|| unsupported("IR unary expr needs 'expr'"))?,
            )?);
            Ok(Expr::Unary { op, expr })
        }
        "function" => {
            let name = node
                .get("name")
                .and_then(Json::as_str)
                .ok_or_else(|| unsupported("IR function expr needs 'name'"))?;
            let mut args = Vec::new();
            if let Some(items) = node.get("args").and_then(Json::as_array) {
                for item in items {
                    args.push(expr_from_json(item)?);
                }
            }
            Ok(Expr::Function {
                name: name.to_string(),
                args,
                distinct: node.get("distinct").and_then(Json::as_bool).unwrap_or(false),
            })
        }
        "aggregate" => {
            let kind = agg_kind(
                node.get("kind")
                    .or_else(|| node.get("agg"))
                    .and_then(Json::as_str)
                    .ok_or_else(|| unsupported("IR aggregate expr needs 'kind'"))?,
            )?;
            let expr = Box::new(expr_from_json(
                node.get("expr")
                    .or_else(|| node.get("arg"))
                    .ok_or_else(|| unsupported("IR aggregate expr needs 'expr'"))?,
            )?);
            Ok(Expr::Aggregate { kind, expr })
        }
        "cast" => {
            let expr = Box::new(expr_from_json(
                node.get("expr")
                    .ok_or_else(|| unsupported("IR cast expr needs 'expr'"))?,
            )?);
            let type_name = node
                .get("type_name")
                .or_else(|| node.get("as"))
                .and_then(Json::as_str)
                .ok_or_else(|| unsupported("IR cast expr needs 'type_name'"))?;
            Ok(Expr::Cast {
                expr,
                type_name: type_name.to_string(),
            })
        }
        other => Err(unsupported(format!(
            "IR expr type '{other}' is not supported"
        ))),
    }
}

fn bin_op(text: &str) -> Result<BinOp, ServiceError> {
    match text.to_ascii_lowercase().as_str() {
        "eq" | "=" => Ok(BinOp::Eq),
        "ne" | "!=" | "<>" => Ok(BinOp::Ne),
        "lt" | "<" => Ok(BinOp::Lt),
        "le" | "<=" => Ok(BinOp::Le),
        "gt" | ">" => Ok(BinOp::Gt),
        "ge" | ">=" => Ok(BinOp::Ge),
        "add" | "+" => Ok(BinOp::Add),
        "sub" | "-" => Ok(BinOp::Sub),
        "mul" | "*" => Ok(BinOp::Mul),
        "div" | "/" => Ok(BinOp::Div),
        "mod" | "%" => Ok(BinOp::Mod),
        "concat" | "||" => Ok(BinOp::Concat),
        "bitand" | "&" => Ok(BinOp::BitAnd),
        "bitor" | "|" => Ok(BinOp::BitOr),
        "shiftleft" | "<<" => Ok(BinOp::ShiftLeft),
        "shiftright" | ">>" => Ok(BinOp::ShiftRight),
        "and" => Ok(BinOp::And),
        "or" => Ok(BinOp::Or),
        "like" => Ok(BinOp::Like),
        "glob" => Ok(BinOp::Glob),
        "regexp" => Ok(BinOp::Regexp),
        other => Err(unsupported(format!(
            "IR binary operator '{other}' is not supported"
        ))),
    }
}

fn un_op(text: &str) -> Result<UnOp, ServiceError> {
    match text.to_ascii_lowercase().as_str() {
        "not" => Ok(UnOp::Not),
        "neg" => Ok(UnOp::Neg),
        "bitnot" => Ok(UnOp::BitNot),
        "isnull" => Ok(UnOp::IsNull),
        "isnotnull" => Ok(UnOp::IsNotNull),
        other => Err(unsupported(format!(
            "IR unary operator '{other}' is not supported"
        ))),
    }
}

fn plan_value(value: &Json) -> PlanValue {
    match value {
        Json::Null => PlanValue::Null,
        Json::Bool(flag) => PlanValue::Bool(*flag),
        Json::Number(number) => match number.as_i64() {
            Some(int) => PlanValue::Int(int),
            None => PlanValue::Float(number.as_f64().unwrap_or(0.0)),
        },
        Json::String(text) => PlanValue::Text(text.clone()),
        Json::Array(items) => PlanValue::Array(items.iter().map(plan_value).collect()),
        Json::Object(map) => PlanValue::Object(
            map.iter()
                .map(|(key, value)| (key.clone(), plan_value(value)))
                .collect(),
        ),
    }
}

fn exec_value(value: &Json) -> ExecValue {
    match value {
        Json::Null => ExecValue::Null,
        Json::Bool(flag) => ExecValue::Int(if *flag { 1 } else { 0 }),
        Json::Number(number) => match number.as_i64() {
            Some(int) => ExecValue::Int(int),
            None => ExecValue::Real(number.as_f64().unwrap_or(0.0)),
        },
        Json::String(text) => ExecValue::Text(text.clone()),
        Json::Array(_) | Json::Object(_) => {
            ExecValue::Text(serde_json::to_string(value).unwrap_or_default())
        }
    }
}

fn json_from_exec(value: &ExecValue) -> Json {
    match value {
        ExecValue::Null => Json::Null,
        ExecValue::Int(int) => json!(int),
        ExecValue::Real(real) => serde_json::Number::from_f64(*real)
            .map(Json::Number)
            .unwrap_or(Json::Null),
        ExecValue::Text(text) => Json::String(text.clone()),
        ExecValue::Blob(bytes) => Json::String(String::from_utf8_lossy(bytes).into_owned()),
    }
}

fn json_column_name(name: &str) -> Result<String, ServiceError> {
    if name.is_empty() {
        return Err(unsupported("IR column name is empty"));
    }
    Ok(name.to_string())
}

/// Every table name referenced by a plan, in first-seen order.
fn scanned_tables(plan: &Plan, out: &mut Vec<String>) {
    match plan {
        Plan::Scan { table, .. } => {
            if !out.iter().any(|t| t == table) {
                out.push(table.clone());
            }
        }
        Plan::Filter { input, .. }
        | Plan::Project { input, .. }
        | Plan::Order { input, .. }
        | Plan::Limit { input, .. }
        | Plan::Aggregate { input, .. } => scanned_tables(input, out),
        _ => {}
    }
}

/// Column names referenced anywhere in a plan (so empty tables still have a
/// usable schema for compilation).
fn referenced_columns(plan: &Plan, out: &mut Vec<String>) {
    fn expr_columns(expr: &Expr, out: &mut Vec<String>) {
        match expr {
            Expr::Column(name) => {
                if !out.iter().any(|c| c == name) {
                    out.push(name.clone());
                }
            }
            Expr::Binary { left, right, .. } => {
                expr_columns(left, out);
                expr_columns(right, out);
            }
            Expr::Unary { expr, .. } | Expr::Aggregate { expr, .. } | Expr::Cast { expr, .. } => {
                expr_columns(expr, out)
            }
            Expr::Function { args, .. } => {
                for arg in args {
                    expr_columns(arg, out);
                }
            }
            _ => {}
        }
    }
    match plan {
        Plan::Scan { columns, .. } => {
            for col in columns {
                if !out.iter().any(|c| c == col) {
                    out.push(col.clone());
                }
            }
        }
        Plan::Filter { input, predicate } => {
            referenced_columns(input, out);
            expr_columns(predicate, out);
        }
        Plan::Project { input, columns } => {
            referenced_columns(input, out);
            for col in columns {
                expr_columns(col, out);
            }
        }
        Plan::Order { input, keys } => {
            referenced_columns(input, out);
            for key in keys {
                expr_columns(&key.expr, out);
            }
        }
        Plan::Limit { input, .. } => referenced_columns(input, out),
        Plan::Aggregate { input, group_by, aggs } => {
            referenced_columns(input, out);
            for expr in group_by.iter().chain(aggs.iter()) {
                expr_columns(expr, out);
            }
        }
        _ => {}
    }
}

fn materialise_table(
    name: &str,
    rows: &[(String, Vec<u8>)],
    wanted: &[String],
) -> Result<jawnql_exec::Table, ServiceError> {
    // Parse each stored row: JSON object/array rows keep their shape; raw
    // bytes become a `{key, value}` document.
    let mut parsed: Vec<(String, Json)> = Vec::with_capacity(rows.len());
    for (key, bytes) in rows {
        let value = match serde_json::from_slice::<Json>(bytes) {
            Ok(value) => value,
            Err(_) => match std::str::from_utf8(bytes) {
                Ok(text) => json!({ "key": key, "value": text }),
                Err(_) => json!({ "key": key, "value": String::from_utf8_lossy(bytes) }),
            },
        };
        let value = match value {
            Json::Object(_) | Json::Array(_) => value,
            other => json!({ "key": key, "value": other }),
        };
        parsed.push((key.clone(), value));
    }

    let mut columns: Vec<String> = Vec::new();
    for (_, value) in &parsed {
        if let Json::Object(map) = value {
            for key in map.keys() {
                if !columns.iter().any(|c| c == key) {
                    columns.push(key.clone());
                }
            }
        }
    }
    if columns.is_empty() {
        // Array rows (or empty): use the columns the plan asks for, then the
        // shortest array width as c0..; never an empty table definition.
        for col in wanted {
            if !columns.iter().any(|c| c == col) {
                columns.push(col.clone());
            }
        }
    }
    if columns.is_empty() {
        if let Some((_, Json::Array(items))) = parsed.first() {
            for i in 0..items.len() {
                columns.push(format!("c{i}"));
            }
        }
    }
    if columns.is_empty() {
        columns.push("value".to_string());
    }
    let column_refs: Vec<&str> = columns.iter().map(|c| c.as_str()).collect();
    let mut table_rows: Vec<Vec<ExecValue>> = Vec::with_capacity(parsed.len());
    for (key, value) in &parsed {
        let mut cells = Vec::with_capacity(columns.len());
        for (idx, column) in columns.iter().enumerate() {
            let cell = match value {
                Json::Object(map) => match map.get(column) {
                    Some(value) => exec_value(value),
                    None if column == "key" => ExecValue::Text(key.clone()),
                    None => ExecValue::Null,
                },
                Json::Array(items) => items.get(idx).map(exec_value).unwrap_or(ExecValue::Null),
                other => {
                    if column == "key" {
                        ExecValue::Text(key.clone())
                    } else {
                        exec_value(other)
                    }
                }
            };
            cells.push(cell);
        }
        table_rows.push(cells);
    }
    let name = json_column_name(name)?;
    jawnql_exec::Table::new(&name, &column_refs, table_rows)
        .map_err(|e| ServiceError::Handler(format!("IR table {name}: {e}")))
}

/// Execute a decoded plan over `scan(table)` rows and build the JSON reply
/// `{columns, rows, rows_affected, last_insert_id}`.
pub fn execute_plan_json<F>(plan: &Plan, scan: &mut F) -> Result<Json, ServiceError>
where
    F: FnMut(&str) -> Vec<(String, Vec<u8>)>,
{
    let mut tables_names = Vec::new();
    scanned_tables(plan, &mut tables_names);
    let mut wanted = Vec::new();
    referenced_columns(plan, &mut wanted);

    let mut catalog = Catalog::new();
    let mut tables = Vec::new();
    for name in &tables_names {
        let raw = scan(name);
        let table = materialise_table(name, &raw, &wanted)?;
        let columns = table
            .columns
            .iter()
            .map(|col| ColumnDef {
                name: col.clone(),
                ty: "TEXT".to_string(),
                nullable: true,
            })
            .collect();
        catalog
            .create_table(TableDef {
                name: name.clone(),
                columns,
            })
            .map_err(|e| ServiceError::Handler(format!("IR catalog {name}: {e}")))?;
        tables.push(table);
    }

    let compiled = compile_plan(plan, &catalog).map_err(|e| match e {
        jawnql_exec::ExecError::UnsupportedPlan(_)
        | jawnql_exec::ExecError::UnknownTable(_)
        | jawnql_exec::ExecError::UnknownColumn(_) => unsupported(format!("IR plan: {e}")),
        other => ServiceError::Handler(format!("IR compile: {other}")),
    })?;
    let rows = jawnql_exec::execute(&compiled.plan, &tables)
        .map_err(|e| ServiceError::Handler(format!("IR exec: {e}")))?;
    let columns: Vec<Json> = compiled
        .columns
        .iter()
        .enumerate()
        .map(|(idx, name)| {
            let name = name
                .clone()
                .unwrap_or_else(|| format!("column{}", idx + 1));
            Json::String(name)
        })
        .collect();
    let json_rows: Vec<Json> = rows
        .iter()
        .map(|row| Json::Array(row.iter().map(json_from_exec).collect()))
        .collect();
    Ok(json!({
        "columns": columns,
        "rows": json_rows,
        "rows_affected": 0,
        "last_insert_id": 0,
    }))
}

#[cfg(test)]
mod tests {
    use super::*;

    fn scan_people(table: &str) -> Vec<(String, Vec<u8>)> {
        if table != "people" {
            return Vec::new();
        }
        vec![
            ("p1".to_string(), br#"{"id":2,"name":"grace","note":null}"#.to_vec()),
            ("p2".to_string(), br#"{"id":1,"name":"ada","note":"x"}"#.to_vec()),
            ("p3".to_string(), br#"{"id":3,"name":"ada","note":"y"}"#.to_vec()),
        ]
    }

    fn run(plan: Json) -> Json {
        let bytes = serde_json::to_vec(&plan).unwrap();
        let mut scan = scan_people;
        let text = execute_ir_json(&bytes, &mut scan).unwrap();
        serde_json::from_str(&text).unwrap()
    }

    #[test]
    fn scan_filter_project_order_limit_reply_shape() {
        let reply = run(json!({
            "plan": "limit",
            "limit": 2,
            "offset": 0,
            "input": {
                "plan": "project",
                "input": {
                    "plan": "filter",
                    "input": { "plan": "scan", "table": "people", "columns": [] },
                    "predicate": {
                        "type": "binary", "op": "Eq",
                        "left": { "type": "column", "name": "name" },
                        "right": { "type": "literal", "value": "ada" }
                    }
                },
                "columns": [
                    { "type": "column", "name": "id" },
                    { "type": "column", "name": "name" }
                ]
            },
            "keys": [ { "expr": { "type": "column", "name": "id" }, "desc": 0 } ]
        }));
        assert_eq!(reply["rows_affected"], 0);
        assert_eq!(reply["last_insert_id"], 0);
        assert_eq!(reply["columns"], json!(["id", "name"]));
        assert_eq!(reply["rows"], json!([[1, "ada"], [3, "ada"]]));
    }

    #[test]
    fn scan_star_and_aggregate_count_sum() {
        let star = run(json!({
            "plan": "scan", "table": "people", "columns": []
        }));
        assert_eq!(star["rows"].as_array().unwrap().len(), 3);
        assert_eq!(star["columns"], json!(["id", "name", "note"]));

        let agg = run(json!({
            "plan": "aggregate",
            "input": { "plan": "scan", "table": "people", "columns": [] },
            "group_by": [ { "type": "column", "name": "name" } ],
            "aggs": [
                { "kind": "Count", "expr": { "type": "column", "name": "id" } }
            ]
        }));
        assert_eq!(agg["rows"], json!([["grace", 1], ["ada", 2]]));
    }

    #[test]
    fn unsupported_plan_nodes_and_bad_json_are_refused() {
        let mut scan = scan_people;
        let bytes = serde_json::to_vec(&json!({ "plan": "insert", "table": "people" })).unwrap();
        let err = execute_ir_json(&bytes, &mut scan).unwrap_err();
        assert_eq!(err.code(), "SVC_UNSUPPORTED");
        assert!(err.to_string().contains("insert"));
        let err = execute_ir_json(b"{not json", &mut scan).unwrap_err();
        assert_eq!(err.code(), "SVC_BAD_FRAME");
    }

    #[test]
    fn envelope_version_and_round_trip() {
        let plan = json!({ "plan": "scan", "table": "people", "columns": [] });
        let body = crate::queue::encode_ir_body(&serde_json::to_vec(&plan).unwrap()).unwrap();
        let reply = execute_ir_body(&body, scan_people).unwrap();
        let parsed: Json = serde_json::from_slice(&reply).unwrap();
        assert_eq!(parsed["rows"].as_array().unwrap().len(), 3);
        let bad_version = {
            let mut body = body.clone();
            body[0] = 9;
            body
        };
        let err = execute_ir_body(&bad_version, scan_people).unwrap_err();
        assert_eq!(err.code(), "SVC_UNSUPPORTED");
    }
}
