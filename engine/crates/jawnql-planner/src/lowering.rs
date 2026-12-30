//! Lower the SQLite AST into the typed logical plan IR.
//!
//! Unsupported constructs are errors, not best-effort plans: an executor must
//! never receive a plan that drops a clause, changes NULL semantics or ignores
//! a conflict action.

use std::fmt;

use jawnql_sql_parser::{
    AlterAction, BinaryOp, ColumnConstraint, ColumnDef as SqlColumnDef, DropKind, Expr as SqlExpr,
    IndexedColumn, Insert as SqlInsert, Literal as SqlLiteral, SortDirection,
    Statement as SqlStatement, Update as SqlUpdate, Delete as SqlDelete, Select as SqlSelect,
    SelectItem as SqlSelectItem, TableSource as SqlTableSource, UnaryOp as SqlUnaryOp,
};
use jawnql_types::Value;

use crate::{
    catalog::Catalog, BinOp, ColumnDef, Expr, IndexDef, IndexKind, OrderKey, Plan, TableDef, UnOp,
};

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

/// Apply supported DDL to the in-memory catalog. Persistence remains with the
/// storage crate; unsupported constraints and actions are refused.
pub fn apply_ddl(catalog: &mut Catalog, statement: &SqlStatement) -> Result<(), LowerError> {
    match statement {
        SqlStatement::CreateTable(create) => {
            if create.temporary || create.without_rowid || create.strict || !create.constraints.is_empty() {
                return Err(unsupported("TEMP/WITHOUT ROWID/STRICT/table constraints"));
            }
            if create.if_not_exists && catalog.table(&create.name).is_some() {
                return Ok(());
            }
            let columns = create
                .columns
                .iter()
                .map(lower_column_def)
                .collect::<Result<Vec<_>, _>>()?;
            catalog
                .create_table(TableDef {
                    name: create.name.clone(),
                    columns,
                })
                .map_err(|error| unsupported(format!("catalog: {error}")))
        }
        SqlStatement::AlterTable(alter) => match &alter.action {
            AlterAction::AddColumn(column) => catalog
                .add_column(&alter.table, lower_column_def(column)?)
                .map_err(|error| unsupported(format!("catalog: {error}"))),
            AlterAction::RenameTo(new) => catalog
                .rename_table(&alter.table, new)
                .map_err(|error| unsupported(format!("catalog: {error}"))),
            _ => Err(unsupported(
                "ALTER TABLE action other than ADD COLUMN/RENAME TO",
            )),
        }
        SqlStatement::CreateIndex(create) => {
            if create.unique && create.where_clause.is_some() {
                return Err(unsupported("UNIQUE partial index metadata"));
            }
            if create.if_not_exists && catalog.index(&create.name).is_some() {
                return Ok(());
            }
            let mut expression = false;
            let mut columns = Vec::with_capacity(create.columns.len());
            for indexed in &create.columns {
                let (key, is_expression) = lower_index_key(indexed)?;
                expression |= is_expression;
                columns.push(key);
            }
            let kind = if expression {
                IndexKind::Expression
            } else if create.where_clause.is_some() {
                IndexKind::Partial
            } else if create.unique {
                IndexKind::Unique
            } else {
                IndexKind::BTree
            };
            let predicate = create
                .where_clause
                .as_ref()
                .map(expr_to_sql_text)
                .transpose()?;
            catalog
                .create_index(IndexDef {
                    name: create.name.clone(),
                    table: create.table.clone(),
                    columns,
                    kind,
                    predicate,
                })
                .map_err(|error| unsupported(format!("catalog: {error}")))
        }
        SqlStatement::Drop(drop) => {
            for name in &drop.names {
                match drop.kind {
                    DropKind::Table => {
                        if drop.if_exists && catalog.table(name).is_none() {
                            continue;
                        }
                        catalog
                            .drop_table(name)
                            .map_err(|error| unsupported(format!("catalog: {error}")))?;
                    }
                    DropKind::Index => {
                        if drop.if_exists && catalog.index(name).is_none() {
                            continue;
                        }
                        catalog
                            .drop_index(name)
                            .map_err(|error| unsupported(format!("catalog: {error}")))?;
                    }
                    _ => return Err(unsupported("DROP VIEW/TRIGGER")),
                }
            }
            Ok(())
        }
        _ => Err(unsupported(
            "only CREATE TABLE/ALTER TABLE ADD COLUMN/CREATE INDEX/DROP TABLE/INDEX are supported",
        )),
    }
}

fn lower_column_def(column: &SqlColumnDef) -> Result<ColumnDef, LowerError> {
    let mut nullable = true;
    for constraint in &column.constraints {
        match constraint {
            ColumnConstraint::NotNull => nullable = false,
            ColumnConstraint::Null => nullable = true,
            _ => return Err(unsupported("column constraint")),
        }
    }
    Ok(ColumnDef {
        name: column.name.clone(),
        ty: column
            .type_name
            .clone()
            .unwrap_or_else(|| "TEXT".to_string()),
        nullable,
    })
}

fn lower_index_key(indexed: &IndexedColumn) -> Result<(String, bool), LowerError> {
    if indexed.collate.is_some()
        || matches!(indexed.direction, Some(SortDirection::Desc))
    {
        return Err(unsupported("index COLLATE/DESC metadata"));
    }
    let is_expression = !matches!(indexed.expr, SqlExpr::Column { .. });
    let key = match &indexed.expr {
        SqlExpr::Column { name, .. } => name.clone(),
        expr => expr_to_sql_text(expr)?,
    };
    Ok((key, is_expression))
}

fn expr_to_sql_text(expr: &SqlExpr) -> Result<String, LowerError> {
    match expr {
        SqlExpr::Column { name, .. } => Ok(name.clone()),
        SqlExpr::Literal(literal) => literal_to_sql_text(literal),
        SqlExpr::Binary { left, op, right } => {
            let op = match op {
                BinaryOp::Eq => "=",
                BinaryOp::Ne => "<>",
                BinaryOp::Lt => "<",
                BinaryOp::Le => "<=",
                BinaryOp::Gt => ">",
                BinaryOp::Ge => ">=",
                BinaryOp::And => "AND",
                BinaryOp::Or => "OR",
                BinaryOp::Add => "+",
                BinaryOp::Sub => "-",
                BinaryOp::Mul => "*",
                BinaryOp::Div => "/",
                BinaryOp::Mod => "%",
                BinaryOp::Concat => "||",
                BinaryOp::BitAnd => "&",
                BinaryOp::BitOr => "|",
                BinaryOp::ShiftLeft => "<<",
                BinaryOp::ShiftRight => ">>",
                _ => return Err(unsupported("expression index/partial predicate operator")),
            };
            Ok(format!(
                "{} {} {}",
                expr_to_sql_text(left)?,
                op,
                expr_to_sql_text(right)?
            ))
        }
        SqlExpr::IsNull { expr, negated } => Ok(format!(
            "{} IS {}NULL",
            expr_to_sql_text(expr)?,
            if *negated { "NOT " } else { "" }
        )),
        _ => Err(unsupported("expression index/partial predicate form")),
    }
}

fn literal_to_sql_text(literal: &SqlLiteral) -> Result<String, LowerError> {
    match literal {
        SqlLiteral::Null => Ok("NULL".to_string()),
        SqlLiteral::True => Ok("TRUE".to_string()),
        SqlLiteral::False => Ok("FALSE".to_string()),
        SqlLiteral::Integer(value) => Ok(value.to_string()),
        SqlLiteral::Real(text) | SqlLiteral::Keyword(text) => Ok(text.clone()),
        SqlLiteral::String(text) => Ok(format!("'{}'", text.replace('\'', "''"))),
        SqlLiteral::Blob(text) => Ok(format!("X'{}'", text)),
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
                SqlUnaryOp::BitNot => Ok(Expr::Unary {
                    op: UnOp::BitNot,
                    expr: Box::new(inner),
                }),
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
                BinaryOp::Mod => BinOp::Mod,
                BinaryOp::Concat => BinOp::Concat,
                BinaryOp::BitAnd => BinOp::BitAnd,
                BinaryOp::BitOr => BinOp::BitOr,
                BinaryOp::ShiftLeft => BinOp::ShiftLeft,
                BinaryOp::ShiftRight => BinOp::ShiftRight,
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
            let op = match op {
                jawnql_sql_parser::LikeOp::Like => BinOp::Like,
                jawnql_sql_parser::LikeOp::Glob => BinOp::Glob,
                jawnql_sql_parser::LikeOp::Regexp => BinOp::Regexp,
                jawnql_sql_parser::LikeOp::Match => {
                    return Err(unsupported("MATCH lowering"));
                }
            };
            let comparison = Expr::Binary {
                op,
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
        SqlExpr::Is { left, right, negated } => {
            if matches!(&**right, SqlExpr::Literal(SqlLiteral::Null)) {
                return Ok(Expr::Unary {
                    op: if *negated { UnOp::IsNotNull } else { UnOp::IsNull },
                    expr: Box::new(lower_expr(left, source, table)?),
                });
            }
            Ok(Expr::Binary {
                op: if *negated { BinOp::Ne } else { BinOp::Eq },
                left: Box::new(lower_expr(left, source, table)?),
                right: Box::new(lower_expr(right, source, table)?),
            })
        }
        SqlExpr::Between { expr, low, high, negated } => {
            let value = lower_expr(expr, source, table)?;
            let low = lower_expr(low, source, table)?;
            let high = lower_expr(high, source, table)?;
            let between = Expr::Binary {
                op: BinOp::And,
                left: Box::new(Expr::Binary {
                    op: BinOp::Ge,
                    left: Box::new(value.clone()),
                    right: Box::new(low),
                }),
                right: Box::new(Expr::Binary {
                    op: BinOp::Le,
                    left: Box::new(value),
                    right: Box::new(high),
                }),
            };
            if *negated {
                Ok(Expr::Unary {
                    op: UnOp::Not,
                    expr: Box::new(between),
                })
            } else {
                Ok(between)
            }
        }
        SqlExpr::InList { expr, list, negated } => {
            let value = lower_expr(expr, source, table)?;
            let mut result: Option<Expr> = None;
            for item in list {
                let comparison = Expr::Binary {
                    op: BinOp::Eq,
                    left: Box::new(value.clone()),
                    right: Box::new(lower_expr(item, source, table)?),
                };
                result = Some(match result {
                    None => comparison,
                    Some(previous) => Expr::Binary {
                        op: BinOp::Or,
                        left: Box::new(previous),
                        right: Box::new(comparison),
                    },
                });
            }
            let result = result.unwrap_or(Expr::Literal(Value::Bool(false)));
            if *negated {
                Ok(Expr::Unary {
                    op: UnOp::Not,
                    expr: Box::new(result),
                })
            } else {
                Ok(result)
            }
        }
        SqlExpr::Case {
            operand,
            whens,
            else_expr,
        } => {
            let operand = operand
                .as_ref()
                .map(|expr| lower_expr(expr, source, table))
                .transpose()?;
            let mut result = match else_expr {
                Some(expr) => lower_expr(expr, source, table)?,
                None => Expr::Literal(Value::Null),
            };
            for (when, then) in whens.iter().rev() {
                let condition = match &operand {
                    Some(operand) => {
                        Expr::eq(operand.clone(), lower_expr(when, source, table)?)
                    }
                    None => lower_expr(when, source, table)?,
                };
                result = Expr::Case {
                    when: Box::new(condition),
                    then: Box::new(lower_expr(then, source, table)?),
                    otherwise: Box::new(result),
                };
            }
            Ok(result)
        }
        SqlExpr::Cast { expr, type_name } => Ok(Expr::Cast {
            expr: Box::new(lower_expr(expr, source, table)?),
            type_name: type_name.clone(),
        }),
        SqlExpr::Function(function) => {
            let mut args = Vec::with_capacity(function.args.len());
            for arg in &function.args {
                match arg {
                    jawnql_sql_parser::FunctionArg::Expr(expr) => {
                        args.push(lower_expr(expr, source, table)?);
                    }
                    jawnql_sql_parser::FunctionArg::Star => {
                        return Err(unsupported("function * arguments"));
                    }
                }
            }
            Ok(Expr::Function {
                name: function.name.clone(),
                args,
                distinct: function.distinct,
            })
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
        SqlLiteral::Blob(hex) => Ok(Value::Bytes(decode_blob_literal(hex)?)),
        SqlLiteral::Keyword(_) => Err(unsupported("keyword literal")),
    }
}

fn decode_blob_literal(hex: &str) -> Result<Vec<u8>, LowerError> {
    let invalid = || LowerError::InvalidLiteral(format!("BLOB x'{hex}'"));
    if hex.len() % 2 != 0 {
        return Err(invalid());
    }
    let bytes = (0..hex.len())
        .step_by(2)
        .map(|i| u8::from_str_radix(&hex[i..i + 2], 16).map_err(|_| invalid()))
        .collect::<Result<Vec<_>, _>>()?;
    Ok(bytes)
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
    fn lowers_between_in_case_cast_and_functions() {
        let statement = parse_statement(
            "select case when a > 1 then 'yes' else 'no' end, cast(a as text), coalesce(a, 0) from items where a between 1 and 3 and a in (1, 2)",
        )
        .unwrap();
        let plan = lower_statement(&statement).unwrap();
        let Plan::Project { columns, .. } = plan else {
            panic!("expected Project, got {plan:?}");
        };
        assert!(matches!(columns[0], Expr::Case { .. }));
        assert!(matches!(columns[1], Expr::Cast { .. }));
        assert!(matches!(columns[2], Expr::Function { .. }));
    }

    #[test]
    fn lowers_mod_concat_and_in_list() {
        let statement =
            parse_statement("select a % 2, a || 'x' from items where a in (1, 2)").unwrap();
        let plan = lower_statement(&statement).unwrap();
        let Plan::Project { columns, input } = plan else {
            panic!("expected Project, got {plan:?}");
        };
        assert!(matches!(columns[0], Expr::Binary { op: BinOp::Mod, .. }));
        assert!(matches!(columns[1], Expr::Binary { op: BinOp::Concat, .. }));
        assert!(matches!(*input, Plan::Filter { .. }));
    }

    #[test]
    fn lowers_bitwise_operators_and_blob_literals() {
        let statement = parse_statement(
            "select claims & 3, claims | flags, claims << 2, claims >> 1, ~claims, x'0102ff' from items where claims & mask <> 0",
        )
        .unwrap();
        let plan = lower_statement(&statement).unwrap();
        let Plan::Project { columns, input } = plan else {
            panic!("expected Project, got {plan:?}");
        };
        let binop = |expr: &Expr| match expr {
            Expr::Binary { op, .. } => Some(*op),
            _ => None,
        };
        assert_eq!(binop(&columns[0]), Some(BinOp::BitAnd));
        assert_eq!(binop(&columns[1]), Some(BinOp::BitOr));
        assert_eq!(binop(&columns[2]), Some(BinOp::ShiftLeft));
        assert_eq!(binop(&columns[3]), Some(BinOp::ShiftRight));
        assert!(matches!(
            columns[4],
            Expr::Unary { op: UnOp::BitNot, .. }
        ));
        assert_eq!(
            columns[5],
            Expr::Literal(Value::Bytes(vec![0x01, 0x02, 0xff]))
        );
        assert!(matches!(
            *input,
            Plan::Filter { .. }
        ));

        let bad_blob = parse_statement("select x'0g' from items").unwrap();
        assert!(matches!(
            lower_statement(&bad_blob),
            Err(LowerError::InvalidLiteral(_))
        ));
    }

    #[test]
    fn applies_create_alter_index_and_drop_ddl() {
        let mut catalog = Catalog::new();
        let create = parse_statement("create table items (a integer not null, b text)").unwrap();
        apply_ddl(&mut catalog, &create).unwrap();
        assert!(catalog.table("items").is_some());

        let alter = parse_statement("alter table items add column c real").unwrap();
        apply_ddl(&mut catalog, &alter).unwrap();
        assert_eq!(catalog.table("items").unwrap().columns.len(), 3);

        let index = parse_statement("create unique index items_a on items(a)").unwrap();
        apply_ddl(&mut catalog, &index).unwrap();
        assert_eq!(catalog.index("items_a").unwrap().kind, IndexKind::Unique);

        let partial =
            parse_statement("create index items_b_partial on items(b) where b is not null")
                .unwrap();
        apply_ddl(&mut catalog, &partial).unwrap();
        assert_eq!(
            catalog.index("items_b_partial").unwrap().kind,
            IndexKind::Partial
        );

        let drop = parse_statement("drop table items").unwrap();
        apply_ddl(&mut catalog, &drop).unwrap();
        assert!(catalog.table("items").is_none());
        assert!(catalog.index("items_a").is_none());
        assert!(catalog.index("items_b_partial").is_none());
    }

    #[test]
    fn renames_tables_and_updates_index_metadata() {
        let mut catalog = Catalog::new();
        let create = parse_statement("create table items (a integer)").unwrap();
        apply_ddl(&mut catalog, &create).unwrap();
        let index = parse_statement("create index items_a on items(a)").unwrap();
        apply_ddl(&mut catalog, &index).unwrap();

        let rename = parse_statement("alter table items rename to items_new").unwrap();
        apply_ddl(&mut catalog, &rename).unwrap();
        assert!(catalog.table("items").is_none());
        assert_eq!(catalog.table("items_new").unwrap().name, "items_new");
        assert_eq!(catalog.index("items_a").unwrap().table, "items_new");
    }

    #[test]
    fn ddl_rejects_unsupported_constraints() {
        let mut catalog = Catalog::new();
        let statement = parse_statement("create table items (a integer primary key)").unwrap();
        assert!(apply_ddl(&mut catalog, &statement).is_err());
    }

    #[test]
    fn unsupported_shapes_are_errors() {
        let statement =
            parse_statement("select * from items where exists (select 1 from items)").unwrap();
        assert!(lower_statement(&statement).is_err());
        let statement = parse_statement("select distinct a from items").unwrap();
        assert!(lower_statement(&statement).is_err());
    }
}
