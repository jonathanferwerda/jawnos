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
    let plan_bytes = decode_ir_plan_bytes(payload)?;
    let reply = execute_ir_json(&plan_bytes, &mut scan)?;
    Ok(reply.into_bytes())
}

/// Decode an `IrQuery` body and return the JSON plan bytes, enforcing the
/// envelope version. A write plan (insert/update/delete) is parsed by
/// [`write_plan_from_json`] before the read-plan path.
pub fn decode_ir_plan_bytes(payload: &[u8]) -> Result<Vec<u8>, ServiceError> {
    let (version, plan_bytes) = crate::queue::decode_ir_body(payload)?;
    if version != crate::queue::IR_BODY_VERSION {
        return Err(unsupported(format!(
            "IR body version {version} is not supported"
        )));
    }
    Ok(plan_bytes)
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
        "group_concat" => Ok(AggKind::GroupConcat),
        "count_distinct" => Ok(AggKind::CountDistinct),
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

/// A canonical-JSON write plan sent by `JawnOS::DB` direct CRUD
/// (`insert`/`update`/`delete` on the jawnql engine).
#[derive(Debug, Clone)]
pub enum WritePlan {
    /// Insert rows into a collection.
    Insert {
        /// Collection name.
        table: String,
        /// Column names in row-value order.
        columns: Vec<String>,
        /// Row values as plain JSON values.
        rows: Vec<Vec<Json>>,
    },
    /// Update matching rows with typed assignments.
    Update {
        /// Collection name.
        table: String,
        /// `(column, value)` assignments.
        assignments: Vec<(String, Json)>,
        /// Optional row predicate.
        predicate: Option<Expr>,
    },
    /// Delete matching rows.
    Delete {
        /// Collection name.
        table: String,
        /// Optional row predicate.
        predicate: Option<Expr>,
    },
}

/// One row mutation computed from a write plan.
#[derive(Debug, Clone, PartialEq)]
pub enum WriteChange {
    /// Insert or replace one row key.
    Put {
        /// Collection name.
        table: String,
        /// Row key.
        key: String,
        /// Encoded JSON row bytes.
        value: Vec<u8>,
    },
    /// Remove one row key.
    Delete {
        /// Collection name.
        table: String,
        /// Row key.
        key: String,
    },
}

/// Parse a canonical-JSON write plan; returns `Ok(None)` for a read plan.
pub fn write_plan_from_json(json: &Json) -> Result<Option<WritePlan>, ServiceError> {
    let node = match json.as_object() {
        Some(node) => node,
        None => return Ok(None),
    };
    let kind = node
        .get("plan")
        .and_then(Json::as_str)
        .unwrap_or("")
        .to_ascii_lowercase();
    if kind != "insert" && kind != "update" && kind != "delete" {
        return Ok(None);
    }
    let table = node
        .get("table")
        .and_then(Json::as_str)
        .ok_or_else(|| unsupported("IR write plan needs a 'table'"))?
        .to_string();
    match kind.as_str() {
        "insert" => {
            let columns = node
                .get("columns")
                .and_then(Json::as_array)
                .ok_or_else(|| unsupported("IR insert needs 'columns'"))?
                .iter()
                .filter_map(Json::as_str)
                .map(str::to_string)
                .collect::<Vec<_>>();
            let rows = node
                .get("rows")
                .and_then(Json::as_array)
                .ok_or_else(|| unsupported("IR insert needs 'rows'"))?
                .iter()
                .map(|row| row.as_array().cloned().unwrap_or_default())
                .collect::<Vec<_>>();
            Ok(Some(WritePlan::Insert { table, columns, rows }))
        }
        "update" => {
            let mut assignments = Vec::new();
            for pair in node
                .get("assignments")
                .and_then(Json::as_array)
                .ok_or_else(|| unsupported("IR update needs 'assignments'"))?
            {
                let items = pair.as_array().ok_or_else(|| {
                    unsupported("IR update assignment must be [column, value]")
                })?;
                let name = items
                    .first()
                    .and_then(Json::as_str)
                    .ok_or_else(|| unsupported("IR update assignment needs a column name"))?;
                assignments.push((name.to_string(), items.get(1).cloned().unwrap_or(Json::Null)));
            }
            let predicate = match node.get("predicate") {
                Some(p) if !p.is_null() => Some(expr_from_json(p)?),
                _ => None,
            };
            Ok(Some(WritePlan::Update { table, assignments, predicate }))
        }
        "delete" => {
            let predicate = match node.get("predicate") {
                Some(p) if !p.is_null() => Some(expr_from_json(p)?),
                _ => None,
            };
            Ok(Some(WritePlan::Delete { table, predicate }))
        }
        _ => Ok(None),
    }
}

/// Collection a write plan targets.
pub fn write_plan_table(plan: &WritePlan) -> &str {
    match plan {
        WritePlan::Insert { table, .. }
        | WritePlan::Update { table, .. }
        | WritePlan::Delete { table, .. } => table.as_str(),
    }
}

fn insert_object(columns: &[String], row: &[Json]) -> Json {
    let mut map = serde_json::Map::new();
    for (index, name) in columns.iter().enumerate() {
        map.insert(name.clone(), row.get(index).cloned().unwrap_or(Json::Null));
    }
    Json::Object(map)
}

fn write_row_key(table: &str, object: &Json) -> String {
    if let Some(uuid) = object.get("uuid").and_then(Json::as_str) {
        if !uuid.is_empty() {
            return uuid.to_string();
        }
    }
    use std::collections::hash_map::DefaultHasher;
    use std::hash::{Hash, Hasher};
    let mut hasher = DefaultHasher::new();
    table.hash(&mut hasher);
    serde_json::to_string(object).unwrap_or_default().hash(&mut hasher);
    format!("row-{:016x}", hasher.finish())
}

fn json_truthy(value: &Json) -> bool {
    match value {
        Json::Null => false,
        Json::Bool(flag) => *flag,
        Json::Number(number) => number.as_f64().unwrap_or(0.0) != 0.0,
        Json::String(text) => !text.is_empty(),
        _ => true,
    }
}

fn json_number(value: &Json) -> Option<f64> {
    match value {
        Json::Number(number) => number.as_f64(),
        Json::Bool(flag) => Some(if *flag { 1.0 } else { 0.0 }),
        _ => None,
    }
}

fn json_equal(left: &Json, right: &Json) -> bool {
    if left.is_null() || right.is_null() {
        return left.is_null() && right.is_null();
    }
    if let (Some(a), Some(b)) = (json_number(left), json_number(right)) {
        return a == b;
    }
    left == right
}

fn json_order(left: &Json, right: &Json) -> Option<std::cmp::Ordering> {
    if let (Some(a), Some(b)) = (json_number(left), json_number(right)) {
        return a.partial_cmp(&b);
    }
    match (left, right) {
        (Json::String(a), Json::String(b)) => Some(a.cmp(b)),
        (Json::Bool(a), Json::Bool(b)) => Some(a.cmp(b)),
        _ => None,
    }
}

fn plan_value_json(value: &PlanValue) -> Json {
    match value {
        PlanValue::Null => Json::Null,
        PlanValue::Bool(flag) => Json::Bool(*flag),
        PlanValue::Int(int) => Json::Number((*int).into()),
        PlanValue::Float(float) => serde_json::Number::from_f64(*float)
            .map(Json::Number)
            .unwrap_or(Json::Null),
        PlanValue::Text(text) => Json::String(text.clone()),
        PlanValue::Bytes(bytes) => Json::String(String::from_utf8_lossy(bytes).to_string()),
        PlanValue::Array(items) => Json::Array(items.iter().map(plan_value_json).collect()),
        PlanValue::Object(entries) => {
            let mut map = serde_json::Map::new();
            for (key, value) in entries {
                map.insert(key.clone(), plan_value_json(value));
            }
            Json::Object(map)
        }
        _ => Json::Null,
    }
}

fn eval_row_expr(expr: &Expr, row: &Json) -> Json {
    match expr {
        Expr::Column(name) => row.get(name).cloned().unwrap_or(Json::Null),
        Expr::Literal(value) => plan_value_json(value),
        Expr::Binary { op, left, right } => {
            let l = eval_row_expr(left, row);
            let r = eval_row_expr(right, row);
            match op {
                BinOp::And => Json::Bool(json_truthy(&l) && json_truthy(&r)),
                BinOp::Or => Json::Bool(json_truthy(&l) || json_truthy(&r)),
                BinOp::Eq => Json::Bool(json_equal(&l, &r)),
                BinOp::Ne => Json::Bool(!json_equal(&l, &r)),
                BinOp::Lt => Json::Bool(matches!(
                    json_order(&l, &r),
                    Some(std::cmp::Ordering::Less)
                )),
                BinOp::Le => Json::Bool(matches!(
                    json_order(&l, &r),
                    Some(std::cmp::Ordering::Less | std::cmp::Ordering::Equal)
                )),
                BinOp::Gt => Json::Bool(matches!(
                    json_order(&l, &r),
                    Some(std::cmp::Ordering::Greater)
                )),
                BinOp::Ge => Json::Bool(matches!(
                    json_order(&l, &r),
                    Some(std::cmp::Ordering::Greater | std::cmp::Ordering::Equal)
                )),
                _ => Json::Null,
            }
        }
        Expr::Unary { op, expr } => {
            let value = eval_row_expr(expr, row);
            match op {
                UnOp::Not => Json::Bool(!json_truthy(&value)),
                UnOp::IsNull => Json::Bool(value.is_null()),
                UnOp::IsNotNull => Json::Bool(!value.is_null()),
                _ => Json::Null,
            }
        }
        _ => Json::Null,
    }
}

fn row_matches(predicate: &Option<Expr>, row: &Json) -> bool {
    match predicate {
        None => true,
        Some(expr) => json_truthy(&eval_row_expr(expr, row)),
    }
}

/// Whether the live cold columnar registry (slice 8b) enables this
/// collection. Currently `power_bucket` and `window_events` (`ColdEnablement::live()`).
pub fn cold_live_enabled(table: &str) -> bool {
    jawnql_cold::ColdEnablement::live().is_enabled(table)
}

/// Run stored JSON rows through the cold columnar store: infer each column's
/// cold kind from the typed JSON values, append the rows to a `ColdTable`
/// segment, scan the segment back and re-encode the rows as JSON objects.
pub fn cold_roundtrip_rows(
    rows: &[(String, Vec<u8>)],
) -> Result<Vec<(String, Vec<u8>)>, ServiceError> {
    use jawnql_cold::{ColdTable, ColumnKind, ColumnSchema, ColumnValue};

    fn value_kind(value: &Json) -> Option<ColumnKind> {
        match value {
            Json::Null => None,
            Json::Bool(_) => Some(ColumnKind::Bool),
            Json::Number(number) => {
                if number.is_i64() || number.is_u64() {
                    Some(ColumnKind::Int)
                } else {
                    Some(ColumnKind::Float)
                }
            }
            _ => Some(ColumnKind::Text),
        }
    }

    let mut parsed: Vec<(String, serde_json::Map<String, Json>)> = Vec::new();
    let mut column_names: Vec<String> = Vec::new();
    for (key, bytes) in rows {
        let value: Json = serde_json::from_slice(bytes)
            .map_err(|e| bad(format!("cold row is not JSON: {e}")))?;
        if let Json::Object(map) = value {
            for name in map.keys() {
                if !column_names.iter().any(|c| c == name) {
                    column_names.push(name.clone());
                }
            }
            parsed.push((key.clone(), map));
        }
    }
    if parsed.is_empty() {
        return Ok(Vec::new());
    }
    let mut schema = Vec::with_capacity(column_names.len());
    for name in &column_names {
        let mut kind: Option<ColumnKind> = None;
        for (_, map) in &parsed {
            let Some(value) = map.get(name) else { continue };
            let Some(next) = value_kind(value) else { continue };
            kind = Some(match (kind, next) {
                (None, next) => next,
                (Some(ColumnKind::Int), ColumnKind::Int) => ColumnKind::Int,
                (Some(ColumnKind::Int), ColumnKind::Float)
                | (Some(ColumnKind::Float), ColumnKind::Int)
                | (Some(ColumnKind::Float), ColumnKind::Float) => ColumnKind::Float,
                (Some(ColumnKind::Bool), ColumnKind::Bool) => ColumnKind::Bool,
                _ => ColumnKind::Text,
            });
        }
        schema.push(ColumnSchema::new(name, kind.unwrap_or(ColumnKind::Text)));
    }
    let mut cold_rows: Vec<Vec<ColumnValue>> = Vec::with_capacity(parsed.len());
    for (_, map) in &parsed {
        let mut cells = Vec::with_capacity(schema.len());
        for column in &schema {
            let value = map.get(&column.name).cloned().unwrap_or(Json::Null);
            let cell = match (column.kind, value) {
                (ColumnKind::Int, Json::Number(number)) => number
                    .as_i64()
                    .map(ColumnValue::Int)
                    .unwrap_or(ColumnValue::Null),
                (ColumnKind::Float, Json::Number(number)) => number
                    .as_f64()
                    .map(ColumnValue::Float)
                    .unwrap_or(ColumnValue::Null),
                (ColumnKind::Bool, Json::Bool(flag)) => ColumnValue::Bool(flag),
                (ColumnKind::Text, Json::String(text)) => ColumnValue::Text(text),
                (_, Json::Null) => ColumnValue::Null,
                (ColumnKind::Text, other) => ColumnValue::Text(other.to_string()),
                _ => ColumnValue::Null,
            };
            cells.push(cell);
        }
        cold_rows.push(cells);
    }
    let mut table = ColdTable::new(&schema);
    table
        .append_rows(&cold_rows)
        .map_err(|e| bad(format!("cold append: {e:?}")))?;
    let projection: Vec<usize> = (0..schema.len()).collect();
    let scanned = table
        .scan_all(&projection)
        .map_err(|e| bad(format!("cold scan: {e:?}")))?;
    let mut out = Vec::with_capacity(parsed.len());
    for (index, (key, _)) in parsed.iter().enumerate() {
        let mut map = serde_json::Map::new();
        if let Some(cells) = scanned.get(index) {
            for (column, cell) in schema.iter().zip(cells.iter()) {
                let value = match cell {
                    ColumnValue::Null => Json::Null,
                    ColumnValue::Int(int) => Json::Number((*int).into()),
                    ColumnValue::Float(float) => serde_json::Number::from_f64(*float)
                        .map(Json::Number)
                        .unwrap_or(Json::Null),
                    ColumnValue::Text(text) => Json::String(text.clone()),
                    ColumnValue::Bool(flag) => Json::Bool(*flag),
                };
                map.insert(column.name.clone(), value);
            }
        }
        let bytes = serde_json::to_vec(&Json::Object(map))
            .map_err(|e| ServiceError::Handler(format!("cold row encode: {e}")))?;
        out.push((key.clone(), bytes));
    }
    Ok(out)
}

/// Read rows through the cold columnar store when the collection is enabled
/// live; otherwise return them as stored.
pub fn maybe_cold_rows(table: &str, rows: Vec<(String, Vec<u8>)>) -> Vec<(String, Vec<u8>)> {
    if !cold_live_enabled(table) {
        return rows;
    }
    cold_roundtrip_rows(&rows).unwrap_or(rows)
}

/// Compute the row mutations a write plan applies over the table's current
/// `(key, value bytes)` rows. The insert path validates and re-encodes typed
/// rows through the live cold columnar store when `ColdEnablement::live()`
/// enables the collection (slice 8b).
pub fn plan_write_changes(
    plan: &WritePlan,
    rows: &[(String, Vec<u8>)],
) -> Result<Vec<WriteChange>, ServiceError> {
    let mut changes = Vec::new();
    match plan {
        WritePlan::Insert { table, columns, rows: inserts } => {
            let mut encoded: Vec<(String, Vec<u8>)> = Vec::with_capacity(inserts.len());
            for values in inserts {
                let object = insert_object(columns, values);
                let key = write_row_key(table, &object);
                let bytes = serde_json::to_vec(&object)
                    .map_err(|e| ServiceError::Handler(format!("IR insert encode: {e}")))?;
                encoded.push((key, bytes));
            }
            if cold_live_enabled(table) && !encoded.is_empty() {
                encoded = cold_roundtrip_rows(&encoded)?;
            }
            for (key, value) in encoded {
                changes.push(WriteChange::Put { table: table.clone(), key, value });
            }
        }
        WritePlan::Update { table, assignments, predicate } => {
            for (key, bytes) in rows {
                let mut object = match serde_json::from_slice::<Json>(bytes) {
                    Ok(Json::Object(map)) => map,
                    _ => continue,
                };
                if !row_matches(predicate, &Json::Object(object.clone())) {
                    continue;
                }
                for (name, value) in assignments {
                    object.insert(name.clone(), value.clone());
                }
                let bytes = serde_json::to_vec(&Json::Object(object))
                    .map_err(|e| ServiceError::Handler(format!("IR update encode: {e}")))?;
                changes.push(WriteChange::Put {
                    table: table.clone(),
                    key: key.clone(),
                    value: bytes,
                });
            }
        }
        WritePlan::Delete { table, predicate } => {
            for (key, bytes) in rows {
                let object = match serde_json::from_slice::<Json>(bytes) {
                    Ok(value @ Json::Object(_)) => value,
                    _ => continue,
                };
                if row_matches(predicate, &object) {
                    changes.push(WriteChange::Delete { table: table.clone(), key: key.clone() });
                }
            }
        }
    }
    Ok(changes)
}

/// Reply body `JawnOS::DB` expects for a write plan.
pub fn write_reply_json(rows_affected: u64) -> String {
    json!({
        "columns": [],
        "rows": [],
        "rows_affected": rows_affected,
        "last_insert_id": 0
    })
    .to_string()
}

// --- transactions (job 00001354) --------------------------------------------

/// Transaction control plan: `JawnOS::DB->tx` over the real daemon sends
/// `{"plan":"tx_begin"}`, `{"plan":"tx_commit","tx":"<token>"}` and
/// `{"plan":"tx_rollback","tx":"<token>"}` as ordinary IR plans through
/// `DBD::JawnQL::Backend`. The handler mints the random token at begin and
/// every plan inside the transaction carries it in `_tx`, so another
/// connection cannot reach the staged transaction.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum TxControl {
    /// Open a staged transaction and return its random token.
    Begin,
    /// Apply every staged change in one durable transaction.
    Commit { tx: String },
    /// Drop the staged changes (nothing was written before the commit).
    Rollback { tx: String },
}

fn tx_token(node: &serde_json::Map<String, Json>, what: &str) -> Result<String, ServiceError> {
    match node.get("tx").and_then(Json::as_str) {
        Some(token) if !token.is_empty() && token.len() <= 128 => Ok(token.to_string()),
        _ => Err(bad(format!("IR {what} needs a string 'tx' token"))),
    }
}

/// Parse a transaction control plan; `Ok(None)` for an ordinary plan.
pub fn tx_control_from_json(json: &Json) -> Result<Option<TxControl>, ServiceError> {
    let Some(node) = json.as_object() else {
        return Ok(None);
    };
    let kind = node
        .get("plan")
        .and_then(Json::as_str)
        .unwrap_or("")
        .to_ascii_lowercase();
    Ok(match kind.as_str() {
        "tx_begin" => Some(TxControl::Begin),
        "tx_commit" => Some(TxControl::Commit { tx: tx_token(node, "tx_commit")? }),
        "tx_rollback" => Some(TxControl::Rollback { tx: tx_token(node, "tx_rollback")? }),
        _ => None,
    })
}

/// The open transaction a plan belongs to (`"_tx"`): set by
/// `DBD::JawnQL::Backend::run_ir` on every plan while its transaction is open.
pub fn plan_tx(json: &Json) -> Option<String> {
    json.get("_tx")
        .and_then(Json::as_str)
        .filter(|token| !token.is_empty())
        .map(str::to_string)
}

/// Mint a random 128-bit transaction token (hex) for `tx_begin` from the OS
/// CSPRNG. Returns `None` when the CSPRNG is unavailable: the handler refuses
/// the begin rather than issuing a predictable token.
pub fn mint_tx_token() -> Option<String> {
    let mut bytes = [0u8; 16];
    jawnql_crypto::fill_random(&mut bytes).ok()?;
    Some(bytes.iter().map(|b| format!("{b:02x}")).collect())
}

/// One open transaction staged on the handler: `tx_begin` opens it with a
/// random token, write plans append their computed changes, reads see the
/// staged overlay, `tx_commit` applies every change in one durable
/// transaction and `tx_rollback` drops the buffer (nothing was written before
/// the commit).
#[derive(Debug, Clone, PartialEq)]
pub struct StagedTx {
    /// Random transaction token minted at begin and handed to the client.
    pub id: String,
    /// Staged row mutations in statement order.
    pub changes: Vec<WriteChange>,
}

impl StagedTx {
    /// Open an empty transaction with this token.
    pub fn new(id: String) -> Self {
        Self { id, changes: Vec::new() }
    }

    /// The rows of one collection a read inside the transaction sees: the
    /// stored rows with this transaction's staged puts/deletes applied in
    /// statement order.
    pub fn overlay(&self, table: &str, rows: Vec<(String, Vec<u8>)>) -> Vec<(String, Vec<u8>)> {
        if !self.changes.iter().any(|change| change.table() == table) {
            return rows;
        }
        let mut out = rows;
        for change in &self.changes {
            match change {
                WriteChange::Put { table: target, key, value } if target == table => {
                    match out.iter_mut().find(|(k, _)| k == key) {
                        Some(slot) => slot.1 = value.clone(),
                        None => out.push((key.clone(), value.clone())),
                    }
                }
                WriteChange::Delete { table: target, key } if target == table => {
                    out.retain(|(k, _)| k != key);
                }
                _ => {}
            }
        }
        out
    }
}

impl WriteChange {
    /// Collection the change touches.
    pub fn table(&self) -> &str {
        match self {
            WriteChange::Put { table, .. } | WriteChange::Delete { table, .. } => {
                table.as_str()
            }
        }
    }
}

/// Reply body for a transaction control plan. `state` is `begin`, `commit` or
/// `rollback`; `rows_affected` counts the changes a commit applied.
pub fn write_tx_reply_json(state: &str, tx: &str, rows_affected: u64) -> String {
    json!({
        "columns": [],
        "rows": [],
        "rows_affected": rows_affected,
        "last_insert_id": 0,
        "tx": tx,
        "tx_state": state
    })
    .to_string()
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
        // Non-UTF-8 TEXT bytes are carried as Latin-1 chars (one per byte) — the
        // shape the bench JSON export and Perl byte strings use (job 00001272).
        ExecValue::RawText(bytes) => Json::String(bytes.iter().map(|&b| b as char).collect()),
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
    fn typed_builder_plan_filters_on_a_column_it_does_not_project() {
        // The JawnOS::DB typed select builder (and its SQL subset) emits a
        // full-column scan, then Filter, then Project, so a WHERE can test a
        // column the select list does not name (job 00001352).
        let reply = run(json!({
            "plan": "order",
            "keys": [ { "expr": { "type": "column", "name": "name" }, "desc": 0 } ],
            "input": {
                "plan": "project",
                "columns": [ { "type": "column", "name": "name" } ],
                "input": {
                    "plan": "filter",
                    "input": { "plan": "scan", "table": "people", "columns": [] },
                    "predicate": {
                        "type": "binary", "op": "Eq",
                        "left": { "type": "column", "name": "note" },
                        "right": { "type": "literal", "value": "x" }
                    }
                }
            }
        }));
        assert_eq!(reply["columns"], json!(["name"]));
        assert_eq!(reply["rows"], json!([["ada"]]));

        // A scan narrowed to the projected column hides `note` from the filter:
        // the shape the builder used to emit before 00001352.
        let err = execute_ir_json(
            &serde_json::to_vec(&json!({
                "plan": "filter",
                "input": { "plan": "scan", "table": "people", "columns": ["name"] },
                "predicate": {
                    "type": "binary", "op": "Eq",
                    "left": { "type": "column", "name": "note" },
                    "right": { "type": "literal", "value": "x" }
                }
            }))
            .unwrap(),
            &mut scan_people,
        )
        .unwrap_err();
        assert!(
            err.to_string().contains("no such column: note"),
            "{err}"
        );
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
        // GROUP BY without ORDER BY returns groups in SQLite's key-sorted order.
        assert_eq!(agg["rows"], json!([["ada", 2], ["grace", 1]]));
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

    #[test]
    fn cold_live_enabled_covers_power_bucket_and_window_events() {
        assert!(cold_live_enabled("power_bucket"));
        assert!(cold_live_enabled("window_events"));
        assert!(!cold_live_enabled("continent"));
        assert!(!cold_live_enabled("mcp_calls"));
        let rows = vec![(
            "w1".to_string(),
            serde_json::to_vec(&json!({
                "uuid": "w1",
                "app": "settings",
                "event": "focus",
                "timestamp": 1000
            }))
            .unwrap(),
        )];
        let read_back = maybe_cold_rows("window_events", rows);
        assert_eq!(read_back.len(), 1);
        assert_eq!(read_back[0].0, "w1");
        let stored: Json = serde_json::from_slice(&read_back[0].1).unwrap();
        assert_eq!(stored["app"], json!("settings"));
        assert_eq!(stored["timestamp"], json!(1000));
    }
}
