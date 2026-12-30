//! Lower the SQLite AST into the typed logical plan IR.
//!
//! Unsupported constructs are errors, not best-effort plans: an executor must
//! never receive a plan that drops a clause, changes NULL semantics or ignores
//! a conflict action.

use std::fmt;

use jawnql_sql_parser::{
    BinaryOp, Expr as SqlExpr, Insert as SqlInsert, Literal as SqlLiteral,
    Statement as SqlStatement, Update as SqlUpdate, Delete as SqlDelete, Select as SqlSelect,
    SelectItem as SqlSelectItem, TableSource as SqlTableSource, UnaryOp as SqlUnaryOp,
};
use jawnql_types::Value;

use crate::{BinOp, Expr, OrderKey, Plan, UnOp};

/// Why SQL AST lowering was refused.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum LowerError {
    Unsupported(String),
    InvalidLiteral(String),
}

impl LowerError {
    pub fn code(&self) -> &'static str {
        match self {
            LowerError::Unsupported(_) => "PLAN_LOWER_UNSUPPORTED",
            LowerError::InvalidLiteral(_) => "PLAN_LOWER_INVALID_LITERAL",
        }
    }
}

impl fmt::Display for LowerError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            LowerError::Unsupported(message) => write!(f, "unsupported SQL lowering: {message}"),
            LowerError::InvalidLiteral(message) => write!(f, "invalid SQL literal: {message}"),
        }
    }
}

impl std::error::Error for LowerError {}

fn unsupported(message: impl Into<String>) -> LowerError {
    LowerError::Unsupported(message.into())
}

/// Lower one parsed statement. DDL, transactions and maintenance statements
/// remain explicit unsupported errors until their own plan/metadata APIs land.
pub fn lower_statement(statement: &SqlStatement) -> Result<Plan, LowerError> {
    match statement {
        SqlStatement::Select(select) => lower_select(select),
        SqlStatement::Insert(insert) => lower_insert(insert),
        SqlStatement::Update(update) => lower_update(update),
        SqlStatement::Delete(delete) => lower_delete(delete),
        _ => Err(unsupported("only SELECT/INSERT/UPDATE/DELETE are supported")),
    }
}

/// Lower a scalar expression in the context of one source table or alias.
pub fn lower_expr(expr: &SqlExpr, source: &str, table: &str) -> Result<Expr, LowerError> {
    match expr {
        SqlExpr::Literal(literal) => Ok(Expr::Literal(lower_literal(literal)?)),
        SqlExpr::Column { table: qualifier, name } => {
            if let Some(qualifier) = qualifier {
                if qualifier != source && qualifier != table {
                    return Err(unsupported(format!(
                        "qualified column {qualifier}.{name} is outside the source"
                    )));
                }
            }
            Ok(Expr::Column(name.clone()))
        }
        SqlExpr::Unary { op, expr } => {
            let inner = lower_expr(expr, source, table)?;
            match op {
                SqlUnaryOp::Not => Ok(Expr::Unary {
                    op: UnOp::Not,
                    expr: Box::new(inner),
                }),
                SqlUnaryOp::Neg => Ok(Expr::Unary {
                    op: UnOp::Neg,
                    expr: Box::new(inner),
                }),
                SqlUnaryOp::Pos => Ok(inner),
                SqlUnaryOp::BitNot => Err(unsupported("bitwise NOT")),
            }
        }
        SqlExpr::Binary { left, op, right } => {
            let op = match op {
                BinaryOp::Or => BinOp::Or,
                BinaryOp::And => BinOp::And,
                BinaryOp::Eq => BinOp::Eq,
                BinaryOp::Ne => BinOp::Ne,
                BinaryOp::Lt => BinOp::Lt,
                BinaryOp::Le => BinOp::Le,
                BinaryOp::Gt => BinOp::Gt,
                BinaryOp::Ge => BinOp::Ge,
                BinaryOp::Add => BinOp::Add,
                BinaryOp::Sub => BinOp::Sub,
                BinaryOp::Mul => BinOp::Mul,
                BinaryOp::Div => BinOp::Div,
                _ => return Err(unsupported("binary operator")),
            };
            Ok(Expr::Binary {
                op,
                left: Box::new(lower_expr(left, source, table)?),
                right: Box::new(lower_expr(right, source, table)?),
            })
        }
        SqlExpr::IsNull { expr, negated } => Ok(Expr::Unary {
            op: if *negated { UnOp::IsNotNull } else { UnOp::IsNull },
            expr: Box::new(lower_expr(expr, source, table)?),
        }),
        SqlExpr::Like {
            expr,
            pattern,
            escape,
            op,
            negated,
        } => {
            if escape.is_some() {
                return Err(unsupported("LIKE ESCAPE"));
            }
            if !matches!(op, jawnql_sql_parser::LikeOp::Like) {
                return Err(unsupported("GLOB/REGEXP/MATCH lowering"));
            }
            let comparison = Expr::Binary {
                op: BinOp::Like,
                left: Box::new(lower_expr(expr, source, table)?),
                right: Box::new(lower_expr(pattern, source, table)?),
            };
            if *negated {
                Ok(Expr::Unary {
                    op: UnOp::Not,
                    expr: Box::new(comparison),
                })
            } else {
                Ok(comparison)
            }
        }
        _ => Err(unsupported("expression form")),
    }
}

fn lower_literal(literal: &SqlLiteral) -> Result<Value, LowerError> {
    match literal {
        SqlLiteral::Null => Ok(Value::Null),
        SqlLiteral::True => Ok(Value::Bool(true)),
        SqlLiteral::False => Ok(Value::Bool(false)),
        SqlLiteral::Integer(value) => Ok(Value::Int(*value)),
        SqlLiteral::Real(text) => text
            .parse::<f64>()
            .map(Value::Float)
            .map_err(|_| LowerError::InvalidLiteral(format!("REAL {text:?}"))),
        SqlLiteral::String(text) => Ok(Value::Text(text.clone())),
        SqlLiteral::Blob(_) | SqlLiteral::Keyword(_) => {
            Err(unsupported("blob/keyword literal"))
        }
    }
}

fn literal_value(expr: &SqlExpr) -> Result<Value, LowerError> {
    match expr {
        SqlExpr::Literal(literal) => lower_literal(literal),
        _ => Err(unsupported("non-literal value in this plan position")),
    }
}

fn literal_u64(expr: &SqlExpr) -> Result<u64, LowerError> {
    match literal_value(expr)? {
        Value::Int(value) if value >= 0 => Ok(value as u64),
        _ => Err(LowerError::InvalidLiteral(
            "LIMIT/OFFSET must be a non-negative integer".to_string(),
        )),
    }
}

fn lower_select(select: &SqlSelect) -> Result<Plan, LowerError> {
    if select.with.is_some() || select.distinct || !select.compounds.is_empty() {
        return Err(unsupported("WITH/DISTINCT/compound SELECT"));
    }
    if !select.group_by.is_empty() || select.having.is_some() {
        return Err(unsupported("GROUP BY/HAVING"));
    }
    if select.from.len() != 1 {
        return Err(unsupported("SELECT requires exactly one FROM source"));
    }
    let from = &select.from[0];
    if !from.joins.is_empty() || from.indexed_by.is_some() {
        return Err(unsupported("joins/INDEXED BY"));
    }
    let (table, source) = match &from.source {
        SqlTableSource::Table { schema, name } => {
            if schema.is_some() {
                return Err(unsupported("schema-qualified tables"));
            }
            (name.clone(), from.alias.clone().unwrap_or_else(|| name.clone()))
        }
        _ => return Err(unsupported("subquery/table-function FROM source")),
    };

    let mut project = Vec::new();
    let mut wildcard = false;
    for item in &select.columns {
        match item {
            SqlSelectItem::Wildcard => wildcard = true,
            SqlSelectItem::TableWildcard(qualifier) => {
                if qualifier != &source && qualifier != &table {
                    return Err(unsupported("unknown table wildcard"));
                }
                wildcard = true;
            }
            SqlSelectItem::Expr { expr, .. } => {
                if wildcard {
                    return Err(unsupported("mixed wildcard and expression result columns"));
                }
                project.push(lower_expr(expr, &source, &table)?);
            }
        }
    }
    if wildcard && !project.is_empty() {
        return Err(unsupported("mixed wildcard and expression result columns"));
    }

    let mut plan = Plan::scan(&table);
    if let Some(predicate) = &select.where_clause {
        plan = plan.filter(lower_expr(predicate, &source, &table)?);
    }
    if !project.is_empty() {
        plan = plan.project(project);
    }
    if !select.order_by.is_empty() {
        let mut keys = Vec::with_capacity(select.order_by.len());
        for order in &select.order_by {
            if order.nulls.is_some() {
                return Err(unsupported("ORDER BY NULLS FIRST/LAST"));
            }
            keys.push(OrderKey {
                expr: lower_expr(&order.expr, &source, &table)?,
                desc: matches!(order.direction, Some(jawnql_sql_parser::SortDirection::Desc)),
            });
        }
        plan = plan.order(keys);
    }
    if select.limit.is_some() {
        let limit = literal_u64(select.limit.as_ref().unwrap())?;
        let offset = select
            .offset
            .as_ref()
            .map(literal_u64)
            .transpose()?
            .unwrap_or(0);
        plan = Plan::Limit {
            input: Box::new(plan),
            limit,
            offset,
        };
    } else if select.offset.is_some() {
        return Err(unsupported("OFFSET without LIMIT"));
    }
    Ok(plan)
}

fn lower_insert(insert: &SqlInsert) -> Result<Plan, LowerError> {
    if insert.or.is_some() || !insert.returning.is_empty() {
        return Err(unsupported("INSERT conflict actions/RETURNING"));
    }
    let jawnql_sql_parser::InsertSource::Values(source_rows) = &insert.source else {
        return Err(unsupported("INSERT SELECT/DEFAULT VALUES"));
    };
    let mut rows = Vec::with_capacity(source_rows.len());
    for row in source_rows {
        let mut values = Vec::with_capacity(row.len());
        for expr in row {
            values.push(literal_value(expr)?);
        }
        rows.push(values);
    }
    Ok(Plan::Insert {
        table: insert.table.clone(),
        columns: insert.columns.clone(),
        rows,
    })
}

fn lower_update(update: &SqlUpdate) -> Result<Plan, LowerError> {
    if update.or.is_some()
        || update.alias.is_some()
        || !update.order_by.is_empty()
        || update.limit.is_some()
    {
        return Err(unsupported("UPDATE conflict/alias/ORDER BY/LIMIT"));
    }
    let mut assignments = Vec::with_capacity(update.assignments.len());
    for (column, expr) in &update.assignments {
        assignments.push((column.clone(), literal_value(expr)?));
    }
    let predicate = update
        .where_clause
        .as_ref()
        .map(|predicate| lower_expr(predicate, &update.table, &update.table))
        .transpose()?;
    Ok(Plan::Update {
        table: update.table.clone(),
        assignments,
        predicate,
    })
}

fn lower_delete(delete: &SqlDelete) -> Result<Plan, LowerError> {
    if delete.alias.is_some() || !delete.order_by.is_empty() || delete.limit.is_some() {
        return Err(unsupported("DELETE alias/ORDER BY/LIMIT"));
    }
    let predicate = delete
        .where_clause
        .as_ref()
        .map(|predicate| lower_expr(predicate, &delete.table, &delete.table))
        .transpose()?;
    Ok(Plan::Delete {
        table: delete.table.clone(),
        predicate,
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use jawnql_sql_parser::parse_statement;

    #[test]
    fn lowers_select_filter_project_order_and_limit() {
        let statement = parse_statement(
            "select url from tickets where uuid = 'abc' order by server_time desc limit 1",
        )
        .unwrap();
        let plan = lower_statement(&statement).unwrap();
        let Plan::Limit {
            limit: 1,
            offset: 0,
            input,
        } = plan
        else {
            panic!("expected Limit, got {plan:?}");
        };
        let Plan::Order { keys, input } = *input else {
            panic!("expected Order");
        };
        assert!(keys[0].desc);
        let Plan::Project { columns, input } = *input else {
            panic!("expected Project");
        };
        assert_eq!(columns, vec![Expr::Column("url".to_string())]);
        let Plan::Filter { predicate, input } = *input else {
            panic!("expected Filter");
        };
        assert!(matches!(predicate, Expr::Binary { op: BinOp::Eq, .. }));
        assert!(matches!(*input, Plan::Scan { ref table, .. } if table == "tickets"));
    }

    #[test]
    fn lowers_literal_insert_update_and_delete() {
        let insert = parse_statement("insert into items (a, b) values (1, 'x'), (2, NULL)")
            .unwrap();
        let Plan::Insert { rows, .. } = lower_statement(&insert).unwrap() else {
            panic!("expected Insert");
        };
        assert_eq!(
            rows,
            vec![
                vec![Value::Int(1), Value::Text("x".to_string())],
                vec![Value::Int(2), Value::Null],
            ]
        );

        let update = parse_statement("update items set a = 2 where b = 3").unwrap();
        let Plan::Update {
            assignments,
            predicate: Some(_),
            ..
        } = lower_statement(&update).unwrap()
        else {
            panic!("expected Update with predicate");
        };
        assert_eq!(assignments, vec![("a".to_string(), Value::Int(2))]);

        let delete = parse_statement("delete from items where a = 1").unwrap();
        assert!(matches!(
            lower_statement(&delete).unwrap(),
            Plan::Delete {
                predicate: Some(_),
                ..
            }
        ));
    }

    #[test]
    fn unsupported_shapes_are_errors() {
        let statement = parse_statement("select * from items where a in (1, 2)").unwrap();
        assert!(lower_statement(&statement).is_err());
        let statement = parse_statement("select distinct a from items").unwrap();
        assert!(lower_statement(&statement).is_err());
    }
}
