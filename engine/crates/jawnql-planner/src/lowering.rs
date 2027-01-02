//! Lower the SQLite AST into the typed logical plan IR.
//!
//! Unsupported constructs are errors, not best-effort plans: an executor must
//! never receive a plan that drops a clause, changes NULL semantics or ignores
//! a conflict action.

use std::collections::BTreeMap;
use std::fmt;

use jawnql_sql_parser::{
    AlterAction, BinaryOp, ColumnConstraint, ColumnDef as SqlColumnDef, CompoundOp as SqlCompoundOp,
    DropKind, Expr as SqlExpr, ForeignKeyAction as SqlForeignKeyAction, ForeignKeyRef,
    IndexedColumn, Insert as SqlInsert, JoinKind as SqlJoinKind, Literal as SqlLiteral,
    PragmaStatement, PragmaValue, SortDirection, Statement as SqlStatement, TableConstraint,
    Update as SqlUpdate, Delete as SqlDelete, Select as SqlSelect, SelectItem as SqlSelectItem,
    ValuesStatement as SqlValues,
    TableSource as SqlTableSource, UnaryOp as SqlUnaryOp,
};
use jawnql_types::Value;

use crate::{
    catalog::Catalog, AggKind, BinOp, ColumnConstraintMeta, ColumnDef, CompoundOp, ConflictPolicy,
    Expr, ForeignKeyRefDef, GeneratedColumn, IndexDef, IndexKind, IndexedKeyDef, JoinKind,
    OrderKey, Plan, SearchKind, TableConstraintDef, TableDef, TableOptions, TableSchema, UnOp,
    ViewDef,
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
        SqlStatement::Values(values) => lower_values(values),
        SqlStatement::Insert(insert) => lower_insert(insert),
        SqlStatement::Update(update) => lower_update(update),
        SqlStatement::Delete(delete) => lower_delete(delete),
        SqlStatement::Pragma(pragma) => lower_pragma(pragma),
        _ => Err(unsupported("only SELECT/INSERT/UPDATE/DELETE/PRAGMA are supported")),
    }
}

/// Apply supported DDL to the in-memory catalog. Persistence remains with the
/// storage crate; unsupported constraints and actions are refused.
pub fn apply_ddl(catalog: &mut Catalog, statement: &SqlStatement) -> Result<(), LowerError> {
    match statement {
        SqlStatement::CreateTable(create) => {
            if create.if_not_exists && catalog.table(&create.name).is_some() {
                return Ok(());
            }
            let mut columns = Vec::with_capacity(create.columns.len());
            let mut column_constraints = BTreeMap::new();
            for column in &create.columns {
                let (definition, constraints) = lower_column_def(column)?;
                columns.push(definition);
                if !constraints.is_default() {
                    column_constraints.insert(column.name.clone(), constraints);
                }
            }
            let constraints = create
                .constraints
                .iter()
                .map(lower_table_constraint)
                .collect::<Result<Vec<_>, _>>()?;
            let schema = TableSchema {
                options: TableOptions {
                    temporary: create.temporary,
                    without_rowid: create.without_rowid,
                    strict: create.strict,
                },
                constraints,
            };
            catalog
                .create_table_with(
                    TableDef {
                        name: create.name.clone(),
                        columns,
                    },
                    schema,
                    column_constraints,
                )
                .map_err(|error| unsupported(format!("catalog: {error}")))
        }
        SqlStatement::CreateVirtualTable(create) => {
            if !create.module.eq_ignore_ascii_case("fts5") {
                return Err(unsupported("virtual table module (only fts5)"));
            }
            if create.if_not_exists && catalog.table(&create.name).is_some() {
                return Ok(());
            }
            let mut columns: Vec<ColumnDef> = Vec::new();
            for arg in &create.args {
                for part in arg.split(',') {
                    let part = part.trim();
                    if part.is_empty() || part.contains('=') {
                        continue;
                    }
                    let name = part
                        .trim_matches(|ch| matches!(ch, '"' | '\'' | '`' | '[' | ']'))
                        .to_string();
                    if name.is_empty()
                        || columns.iter().any(|column| column.name.eq_ignore_ascii_case(&name))
                    {
                        continue;
                    }
                    columns.push(ColumnDef {
                        name,
                        ty: "TEXT".to_string(),
                        nullable: true,
                    });
                }
            }
            if columns.is_empty() {
                return Err(unsupported("fts5 virtual table has no columns"));
            }
            catalog
                .create_table_with(
                    TableDef {
                        name: create.name.clone(),
                        columns,
                    },
                    TableSchema {
                        options: TableOptions {
                            temporary: false,
                            without_rowid: false,
                            strict: false,
                        },
                        constraints: Vec::new(),
                    },
                    BTreeMap::new(),
                )
                .map_err(|error| unsupported(format!("catalog: {error}")))
        }
        SqlStatement::AlterTable(alter) => match &alter.action {
            AlterAction::AddColumn(column) => {
                let (definition, constraints) = lower_column_def(column)?;
                catalog
                    .add_column_with(&alter.table, definition, constraints)
                    .map_err(|error| unsupported(format!("catalog: {error}")))
            }
            AlterAction::RenameTo(new) => catalog
                .rename_table(&alter.table, new)
                .map_err(|error| unsupported(format!("catalog: {error}"))),
            AlterAction::RenameColumn { old, new } => catalog
                .rename_column(&alter.table, old, new)
                .map_err(|error| unsupported(format!("catalog: {error}"))),
            AlterAction::DropColumn(column) => catalog
                .drop_column(&alter.table, column)
                .map_err(|error| unsupported(format!("catalog: {error}"))),
        }
        SqlStatement::CreateView(view) => {
            if view.if_not_exists && catalog.view(&view.name).is_some() {
                return Ok(());
            }
            let plan = lower_select(&view.select)?;
            catalog
                .create_view(ViewDef {
                    name: view.name.clone(),
                    temporary: view.temporary,
                    columns: view.columns.clone(),
                    output_names: view_output_names(&view.select),
                    plan,
                })
                .map_err(|error| unsupported(format!("catalog: {error}")))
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
            let mut descending = Vec::with_capacity(create.columns.len());
            let mut collations = Vec::with_capacity(create.columns.len());
            for indexed in &create.columns {
                let (key, is_expression, desc, collate) = lower_index_key(indexed)?;
                expression |= is_expression;
                columns.push(key);
                descending.push(desc);
                collations.push(collate);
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
                    descending,
                    collations,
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
                    DropKind::View => {
                        if drop.if_exists && catalog.view(name).is_none() {
                            continue;
                        }
                        catalog
                            .drop_view(name)
                            .map_err(|error| unsupported(format!("catalog: {error}")))?;
                    }
                    _ => {
                        return Err(unsupported(
                            "DROP TRIGGER (refused by design: native FTS index maintenance and the change feed replace triggers)",
                        ))
                    }
                }
            }
            Ok(())
        }
        _ => Err(unsupported(
            "only CREATE TABLE/VIEW/ALTER TABLE/CREATE INDEX/DROP TABLE/INDEX/VIEW are supported",
        )),
    }
}

fn lower_column_def(column: &SqlColumnDef) -> Result<(ColumnDef, ColumnConstraintMeta), LowerError> {
    let mut nullable = true;
    let mut meta = ColumnConstraintMeta::default();
    for constraint in &column.constraints {
        match constraint {
            ColumnConstraint::NotNull => nullable = false,
            ColumnConstraint::Null => nullable = true,
            ColumnConstraint::PrimaryKey {
                direction,
                autoincrement,
            } => {
                meta.primary_key = true;
                meta.primary_key_desc = matches!(direction, Some(SortDirection::Desc));
                meta.autoincrement = *autoincrement;
            }
            ColumnConstraint::Unique => meta.unique = true,
            ColumnConstraint::Default(expr) => {
                meta.default = Some(expr_to_sql_text(expr)?);
            }
            ColumnConstraint::Collate(name) => meta.collate = Some(name.clone()),
            ColumnConstraint::Check(expr) => meta.check = Some(expr_to_sql_text(expr)?),
            ColumnConstraint::References(reference) => {
                meta.references = Some(lower_foreign_key_ref(reference));
            }
            ColumnConstraint::Generated { expr, stored } => {
                meta.generated = Some(GeneratedColumn {
                    expr: expr_to_sql_text(expr)?,
                    stored: *stored,
                });
            }
            ColumnConstraint::Named { inner, .. } => match inner.as_ref() {
                ColumnConstraint::NotNull => nullable = false,
                ColumnConstraint::Null => nullable = true,
                ColumnConstraint::PrimaryKey {
                    direction,
                    autoincrement,
                } => {
                    meta.primary_key = true;
                    meta.primary_key_desc = matches!(direction, Some(SortDirection::Desc));
                    meta.autoincrement = *autoincrement;
                }
                ColumnConstraint::Unique => meta.unique = true,
                ColumnConstraint::Default(expr) => {
                    meta.default = Some(expr_to_sql_text(expr)?);
                }
                ColumnConstraint::Collate(name) => meta.collate = Some(name.clone()),
                ColumnConstraint::Check(expr) => meta.check = Some(expr_to_sql_text(expr)?),
                ColumnConstraint::References(reference) => {
                    meta.references = Some(lower_foreign_key_ref(reference));
                }
                ColumnConstraint::Generated { expr, stored } => {
                    meta.generated = Some(GeneratedColumn {
                        expr: expr_to_sql_text(expr)?,
                        stored: *stored,
                    });
                }
                ColumnConstraint::Named { inner, .. } => {
                    return Err(unsupported("nested named column constraint"));
                }
            },
        }
    }
    Ok((
        ColumnDef {
            name: column.name.clone(),
            ty: column
                .type_name
                .clone()
                .unwrap_or_else(|| "TEXT".to_string()),
            nullable,
        },
        meta,
    ))
}

fn foreign_key_action_name(action: &SqlForeignKeyAction) -> &'static str {
    match action {
        SqlForeignKeyAction::SetNull => "SET NULL",
        SqlForeignKeyAction::SetDefault => "SET DEFAULT",
        SqlForeignKeyAction::Cascade => "CASCADE",
        SqlForeignKeyAction::Restrict => "RESTRICT",
        SqlForeignKeyAction::NoAction => "NO ACTION",
    }
}

fn lower_foreign_key_ref(reference: &ForeignKeyRef) -> ForeignKeyRefDef {
    ForeignKeyRefDef {
        table: reference.table.clone(),
        columns: reference.columns.clone(),
        on_delete: reference.on_delete.as_ref().map(foreign_key_action_name).map(str::to_string),
        on_update: reference.on_update.as_ref().map(foreign_key_action_name).map(str::to_string),
    }
}

fn lower_indexed_key(indexed: &IndexedColumn) -> Result<IndexedKeyDef, LowerError> {
    let column = match &indexed.expr {
        SqlExpr::Column { name, .. } => name.clone(),
        expr => expr_to_sql_text(expr)?,
    };
    Ok(IndexedKeyDef {
        column,
        collate: indexed.collate.clone(),
        descending: matches!(indexed.direction, Some(SortDirection::Desc)),
    })
}

fn lower_table_constraint(constraint: &TableConstraint) -> Result<TableConstraintDef, LowerError> {
    match constraint {
        TableConstraint::PrimaryKey { columns } => Ok(TableConstraintDef::PrimaryKey(
            columns
                .iter()
                .map(lower_indexed_key)
                .collect::<Result<Vec<_>, _>>()?,
        )),
        TableConstraint::Unique { columns } => Ok(TableConstraintDef::Unique(
            columns
                .iter()
                .map(lower_indexed_key)
                .collect::<Result<Vec<_>, _>>()?,
        )),
        TableConstraint::Check(expr) => Ok(TableConstraintDef::Check(expr_to_sql_text(expr)?)),
        TableConstraint::ForeignKey { columns, references } => Ok(TableConstraintDef::ForeignKey {
            columns: columns.clone(),
            references: lower_foreign_key_ref(references),
        }),
        TableConstraint::Named { name, inner } => Ok(TableConstraintDef::Named {
            name: name.clone(),
            inner: Box::new(lower_table_constraint(inner)?),
        }),
    }
}

fn lower_index_key(indexed: &IndexedColumn) -> Result<(String, bool, bool, Option<String>), LowerError> {
    let desc = matches!(indexed.direction, Some(SortDirection::Desc));
    let is_expression = !matches!(indexed.expr, SqlExpr::Column { .. });
    let key = match &indexed.expr {
        SqlExpr::Column { name, .. } => name.clone(),
        expr => expr_to_sql_text(expr)?,
    };
    Ok((key, is_expression, desc, indexed.collate.clone()))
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
        SqlExpr::Unary { op, expr } => {
            let inner = expr_to_sql_text(expr)?;
            let text = match op {
                SqlUnaryOp::Not => format!("NOT ({inner})"),
                SqlUnaryOp::Neg => format!("-({inner})"),
                SqlUnaryOp::Pos => format!("+({inner})"),
                SqlUnaryOp::BitNot => format!("~({inner})"),
            };
            Ok(text)
        }
        SqlExpr::Function(function) => {
            let mut args = Vec::with_capacity(function.args.len());
            for arg in &function.args {
                match arg {
                    jawnql_sql_parser::FunctionArg::Expr(expr) => args.push(expr_to_sql_text(expr)?),
                    jawnql_sql_parser::FunctionArg::Star => args.push("*".to_string()),
                }
            }
            let distinct = if function.distinct { "DISTINCT " } else { "" };
            Ok(format!("{}({distinct}{})", function.name, args.join(", ")))
        }
        SqlExpr::Collate { expr, collation } => {
            Ok(format!("{} COLLATE {collation}", expr_to_sql_text(expr)?))
        }
        SqlExpr::Case {
            operand,
            whens,
            else_expr,
        } => {
            let mut text = "CASE".to_string();
            if let Some(operand) = operand {
                text.push(' ');
                text.push_str(&expr_to_sql_text(operand)?);
            }
            for (when, then) in whens {
                text.push_str(" WHEN ");
                text.push_str(&expr_to_sql_text(when)?);
                text.push_str(" THEN ");
                text.push_str(&expr_to_sql_text(then)?);
            }
            if let Some(else_expr) = else_expr {
                text.push_str(" ELSE ");
                text.push_str(&expr_to_sql_text(else_expr)?);
            }
            text.push_str(" END");
            Ok(text)
        }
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
    let sources = [FromSource {
        table: table.to_string(),
        alias: source.to_string(),
        prefix: table.to_string(),
    }];
    lower_expr_ctx(expr, &sources, false)
}

/// One FROM/join source: the SQL alias, its real table name and the
/// canonical qualifier its joined columns carry (`table`, or `table#N` for a
/// self-join repetition).
#[derive(Debug, Clone, PartialEq)]
struct FromSource {
    table: String,
    alias: String,
    prefix: String,
}

fn lower_expr_ctx(
    expr: &SqlExpr,
    sources: &[FromSource],
    joined: bool,
) -> Result<Expr, LowerError> {
    match expr {
        SqlExpr::Literal(literal) => Ok(Expr::Literal(lower_literal(literal)?)),
        SqlExpr::Column { table: qualifier, name } => match qualifier {
            Some(qualifier) => {
                if let Some(source) = sources
                    .iter()
                    .find(|s| &s.alias == qualifier || &s.table == qualifier)
                {
                    // A qualified reference to an inner FROM source keeps its
                    // qualifier in the plan (`table.col`) so the executor
                    // resolves it in this query's own scope and never lets a
                    // missing inner column fall through to an enclosing
                    // query's same-named column (job 00001199).
                    Ok(Expr::Column(format!("{}.{}", source.prefix, name)))
                } else {
                    Ok(Expr::OuterColumn(format!("{qualifier}.{name}")))
                }
            }
            None => Ok(Expr::Column(name.clone())),
        },
        SqlExpr::Unary { op, expr } => {
            let inner = lower_expr_ctx(expr, sources, joined)?;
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
            if matches!(&**left, SqlExpr::RowValue(_)) || matches!(&**right, SqlExpr::RowValue(_)) {
                let (SqlExpr::RowValue(litems), SqlExpr::RowValue(ritems)) = (&**left, &**right) else {
                    return Err(unsupported("row value comparison form"));
                };
                let row_op = match op {
                    BinaryOp::Eq => BinOp::Eq,
                    BinaryOp::Ne => BinOp::Ne,
                    _ => return Err(unsupported("row value comparison other than =/!=")),
                };
                let l = lower_row_values(litems, sources, joined)?;
                let r = lower_row_values(ritems, sources, joined)?;
                return row_equality(&l, &r, row_op);
            }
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
                left: Box::new(lower_expr_ctx(left, sources, joined)?),
                right: Box::new(lower_expr_ctx(right, sources, joined)?),
            })
        }
        SqlExpr::IsNull { expr, negated } => Ok(Expr::Unary {
            op: if *negated { UnOp::IsNotNull } else { UnOp::IsNull },
            expr: Box::new(lower_expr_ctx(expr, sources, joined)?),
        }),
        SqlExpr::Like {
            expr,
            pattern,
            escape,
            op,
            negated,
        } => {
            if escape.is_some() && !matches!(op, jawnql_sql_parser::LikeOp::Like) {
                return Err(unsupported("ESCAPE on a non-LIKE operator"));
            }
            let op = match op {
                jawnql_sql_parser::LikeOp::Like => BinOp::Like,
                jawnql_sql_parser::LikeOp::Glob => BinOp::Glob,
                jawnql_sql_parser::LikeOp::Regexp => BinOp::Regexp,
                jawnql_sql_parser::LikeOp::Match => {
                    if *negated {
                        return Err(unsupported("negated MATCH"));
                    }
                    let query = match &**pattern {
                        SqlExpr::Literal(SqlLiteral::String(text)) => text.clone(),
                        _ => {
                            return Err(unsupported(
                                "MATCH needs a string literal query (bind the parameter first)",
                            ))
                        }
                    };
                    let table = match &**expr {
                        SqlExpr::Column { name, table: qualifier, .. } => sources
                            .iter()
                            .find(|source| source.alias == *name || source.table == *name)
                            .map(|source| source.table.clone())
                            .or_else(|| qualifier.clone()),
                        _ => None,
                    };
                    return Ok(Expr::Search {
                        kind: SearchKind::Fts,
                        query,
                        table,
                    });
                }
            };
            if let Some(escape_expr) = escape {
                // SQLite: `x LIKE p ESCAPE e` is the `like(p, x, e)` function
                // (job 00001283); the escape char quotes the next pattern char
                // literally and a NULL escape yields NULL.
                let comparison = Expr::Function {
                    name: "like".to_string(),
                    args: vec![
                        lower_expr_ctx(pattern, sources, joined)?,
                        lower_expr_ctx(expr, sources, joined)?,
                        lower_expr_ctx(escape_expr, sources, joined)?,
                    ],
                    distinct: false,
                };
                return if *negated {
                    Ok(Expr::Unary {
                        op: UnOp::Not,
                        expr: Box::new(comparison),
                    })
                } else {
                    Ok(comparison)
                };
            }
            let comparison = Expr::Binary {
                op,
                left: Box::new(lower_expr_ctx(expr, sources, joined)?),
                right: Box::new(lower_expr_ctx(pattern, sources, joined)?),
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
                    expr: Box::new(lower_expr_ctx(left, sources, joined)?),
                });
            }
            Ok(Expr::Binary {
                op: if *negated { BinOp::Ne } else { BinOp::Eq },
                left: Box::new(lower_expr_ctx(left, sources, joined)?),
                right: Box::new(lower_expr_ctx(right, sources, joined)?),
            })
        }
        SqlExpr::Between { expr, low, high, negated } => {
            let value = lower_expr_ctx(expr, sources, joined)?;
            let low = lower_expr_ctx(low, sources, joined)?;
            let high = lower_expr_ctx(high, sources, joined)?;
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
            if let SqlExpr::RowValue(litems) = &**expr {
                let left = lower_row_values(litems, sources, joined)?;
                let mut result: Option<Expr> = None;
                for item in list {
                    let SqlExpr::RowValue(ritems) = item else {
                        return Err(unsupported("row value IN needs row list"));
                    };
                    let right = lower_row_values(ritems, sources, joined)?;
                    let comparison = row_equality(&left, &right, BinOp::Eq)?;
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
                return if *negated {
                    Ok(Expr::Unary {
                        op: UnOp::Not,
                        expr: Box::new(result),
                    })
                } else {
                    Ok(result)
                };
            }
            let value = lower_expr_ctx(expr, sources, joined)?;
            let mut result: Option<Expr> = None;
            for item in list {
                let comparison = Expr::Binary {
                    op: BinOp::Eq,
                    left: Box::new(value.clone()),
                    right: Box::new(lower_expr_ctx(item, sources, joined)?),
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
                .map(|expr| lower_expr_ctx(expr, sources, joined))
                .transpose()?;
            let mut result = match else_expr {
                Some(expr) => lower_expr_ctx(expr, sources, joined)?,
                None => Expr::Literal(Value::Null),
            };
            for (when, then) in whens.iter().rev() {
                let condition = match &operand {
                    Some(operand) => {
                        Expr::eq(operand.clone(), lower_expr_ctx(when, sources, joined)?)
                    }
                    None => lower_expr_ctx(when, sources, joined)?,
                };
                result = Expr::Case {
                    when: Box::new(condition),
                    then: Box::new(lower_expr_ctx(then, sources, joined)?),
                    otherwise: Box::new(result),
                };
            }
            Ok(result)
        }
        SqlExpr::Cast { expr, type_name } => Ok(Expr::Cast {
            expr: Box::new(lower_expr_ctx(expr, sources, joined)?),
            type_name: type_name.clone(),
        }),
        SqlExpr::Function(function) => {
            let lowered_name = function.name.to_ascii_lowercase();
            if let Some(spec) = &function.window {
                // Window function call (job 00001286): lower `OVER (PARTITION BY
                // ... ORDER BY ...)`; ROW_NUMBER() and COUNT(*) are executable,
                // other window functions are refused by name.
                let star = function.args.len() == 1
                    && matches!(function.args[0], jawnql_sql_parser::FunctionArg::Star);
                let supported = (lowered_name == "row_number" && function.args.is_empty())
                    || (lowered_name == "count" && star);
                if !supported {
                    return Err(unsupported(format!(
                        "window function {} OVER",
                        function.name
                    )));
                }
                let mut partition_by = Vec::with_capacity(spec.partition_by.len());
                for expr in &spec.partition_by {
                    partition_by.push(lower_expr_ctx(expr, sources, joined)?);
                }
                let mut order_by = Vec::with_capacity(spec.order_by.len());
                for order in &spec.order_by {
                    if order.nulls.is_some() {
                        return Err(unsupported("ORDER BY NULLS FIRST/LAST"));
                    }
                    order_by.push(OrderKey {
                        expr: lower_expr_ctx(&order.expr, sources, joined)?,
                        desc: matches!(
                            order.direction,
                            Some(jawnql_sql_parser::SortDirection::Desc)
                        ),
                    });
                }
                return Ok(Expr::Window {
                    name: lowered_name,
                    star,
                    partition_by,
                    order_by,
                });
            }
            if let Some(kind) = aggregate_kind(&lowered_name) {
                // SQLite's min()/max() are scalar functions when called with two or
                // more arguments (max(a, b) picks the larger argument, NULL if any
                // argument is NULL); only the one-argument form is the aggregate
                // (job 00001293). DISTINCT keeps the aggregate path and its refusal.
                let variadic_scalar = matches!(kind, AggKind::Min | AggKind::Max)
                    && function.args.len() >= 2
                    && !function.distinct;
                if !variadic_scalar {
                    let kind = if function.distinct {
                        if kind == AggKind::Count {
                            AggKind::CountDistinct
                        } else {
                            return Err(unsupported("DISTINCT aggregate function"));
                        }
                    } else {
                        kind
                    };
                    let arg = match function.args.as_slice() {
                        [jawnql_sql_parser::FunctionArg::Star] if kind == AggKind::Count => {
                            // COUNT(*) counts rows; a non-null constant per row does that.
                            Expr::Literal(Value::Int(1))
                        }
                        [jawnql_sql_parser::FunctionArg::Star] => {
                            return Err(unsupported(format!("{} with *", function.name)));
                        }
                        [jawnql_sql_parser::FunctionArg::Expr(arg)] => {
                            lower_expr_ctx(arg, sources, joined)?
                        }
                        _ => {
                            return Err(unsupported(format!(
                                "aggregate {} argument count",
                                function.name
                            )))
                        }
                    };
                    return Ok(Expr::Aggregate {
                        kind,
                        expr: Box::new(arg),
                    });
                }
            }
            let mut args = Vec::with_capacity(function.args.len());
            for arg in &function.args {
                match arg {
                    jawnql_sql_parser::FunctionArg::Expr(expr) => {
                        args.push(lower_expr_ctx(expr, sources, joined)?);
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
        SqlExpr::Collate { expr, collation } => {
            let inner = lower_expr_ctx(expr, sources, joined)?;
            if collation.eq_ignore_ascii_case("BINARY") {
                // BINARY is SQLite's default comparison and the executor
                // compares bytewise, so the clause is a no-op on the typed IR.
                Ok(inner)
            } else if collation.eq_ignore_ascii_case("NOCASE") {
                // NOCASE (job 00001283) is carried to the executor, which folds
                // text ASCII case-insensitively for the enclosing comparison or
                // ORDER BY key.
                Ok(Expr::Collate {
                    expr: Box::new(inner),
                    collation: "NOCASE".to_string(),
                })
            } else {
                Err(unsupported(format!(
                    "COLLATE {collation} (only BINARY and NOCASE match executor comparison)"
                )))
            }
        }
        SqlExpr::Exists(query) => Ok(Expr::Exists {
            plan: Box::new(lower_select(query)?),
        }),
        SqlExpr::Subquery(query) => Ok(Expr::ScalarSubquery(Box::new(lower_select(query)?))),
        SqlExpr::InSubquery { expr, query, negated } => {
            if let SqlExpr::RowValue(items) = &**expr {
                let exprs = lower_row_values(items, sources, joined)?;
                return Ok(Expr::RowInSubquery {
                    exprs,
                    plan: Box::new(lower_select(query)?),
                    negated: *negated,
                });
            }
            Ok(Expr::InSubquery {
                expr: Box::new(lower_expr_ctx(expr, sources, joined)?),
                plan: Box::new(lower_select(query)?),
                negated: *negated,
            })
        }
        SqlExpr::InTable {
            expr,
            table,
            negated,
        } => {
            let name = table_source(table, "IN")?;
            let plan = Box::new(Plan::scan(&name));
            if let SqlExpr::RowValue(items) = &**expr {
                let exprs = lower_row_values(items, sources, joined)?;
                return Ok(Expr::RowInSubquery {
                    exprs,
                    plan,
                    negated: *negated,
                });
            }
            Ok(Expr::InSubquery {
                expr: Box::new(lower_expr_ctx(expr, sources, joined)?),
                plan,
                negated: *negated,
            })
        }
        SqlExpr::RowValue(_) => Err(unsupported("bare row value expression")),
        SqlExpr::Parameter(name) => Ok(Expr::Param(name.clone())),
        _ => Err(unsupported("expression form")),
    }
}

fn lower_row_values(
    items: &[SqlExpr],
    sources: &[FromSource],
    joined: bool,
) -> Result<Vec<Expr>, LowerError> {
    items
        .iter()
        .map(|item| lower_expr_ctx(item, sources, joined))
        .collect()
}

fn row_equality(left: &[Expr], right: &[Expr], op: BinOp) -> Result<Expr, LowerError> {
    if left.len() != right.len() || left.is_empty() {
        return Err(unsupported("row value arity mismatch"));
    }
    let mut result: Option<Expr> = None;
    for (l, r) in left.iter().zip(right.iter()) {
        let comparison = Expr::Binary {
            op: BinOp::Eq,
            left: Box::new(l.clone()),
            right: Box::new(r.clone()),
        };
        result = Some(match result {
            None => comparison,
            Some(previous) => Expr::Binary {
                op: BinOp::And,
                left: Box::new(previous),
                right: Box::new(comparison),
            },
        });
    }
    let equality = result.unwrap();
    match op {
        BinOp::Eq => Ok(equality),
        BinOp::Ne => Ok(Expr::Unary {
            op: UnOp::Not,
            expr: Box::new(equality),
        }),
        _ => Err(unsupported("row value comparison other than =/!=")),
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

/// Lower a signed LIMIT/OFFSET integer literal: the parser keeps `-1` as a
/// unary negation over the literal, so fold the sign the way SQLite does.
fn limit_offset_literal(expr: &SqlExpr) -> Result<i64, LowerError> {
    let invalid = || LowerError::InvalidLiteral("LIMIT/OFFSET must be an integer".to_string());
    let value = match expr {
        SqlExpr::Unary {
            op: SqlUnaryOp::Neg,
            expr,
        } => match literal_value(expr)? {
            Value::Int(value) => value.checked_neg().ok_or_else(invalid)?,
            _ => return Err(invalid()),
        },
        SqlExpr::Unary {
            op: SqlUnaryOp::Pos,
            expr,
        } => match literal_value(expr)? {
            Value::Int(value) => value,
            _ => return Err(invalid()),
        },
        _ => match literal_value(expr)? {
            Value::Int(value) => value,
            _ => return Err(invalid()),
        },
    };
    Ok(value)
}

/// SQLite reads a negative LIMIT as no upper bound (`Plan::Limit.limit`
/// `u64::MAX` here) while still applying OFFSET (job 00001282).
fn literal_limit(expr: &SqlExpr) -> Result<u64, LowerError> {
    let value = limit_offset_literal(expr)?;
    Ok(if value < 0 { u64::MAX } else { value as u64 })
}

/// SQLite treats a negative OFFSET as zero (job 00001282).
fn literal_offset(expr: &SqlExpr) -> Result<u64, LowerError> {
    let value = limit_offset_literal(expr)?;
    Ok(if value < 0 { 0 } else { value as u64 })
}

/// Wrap a plan in its SELECT's LIMIT/OFFSET (job 00001331 factored this out so
/// a compound SELECT and a plain SELECT share the same rule).
fn apply_select_limit(
    plan: Plan,
    limit: Option<&SqlExpr>,
    offset: Option<&SqlExpr>,
) -> Result<Plan, LowerError> {
    if let Some(limit_expr) = limit {
        let limit = literal_limit(limit_expr)?;
        let offset = offset.map(literal_offset).transpose()?.unwrap_or(0);
        Ok(Plan::Limit {
            input: Box::new(plan),
            limit,
            offset,
        })
    } else if offset.is_some() {
        Err(unsupported("OFFSET without LIMIT"))
    } else {
        Ok(plan)
    }
}

/// The parser attaches the ORDER BY / LIMIT / OFFSET written after the last
/// branch of a compound SELECT to that branch's Select. SQLite applies that
/// trailing clause to the whole compound result (job 00001331), so lift it
/// off the branch and wrap the compound with it.
fn split_compound_trailing(
    branch: &SqlSelect,
) -> (
    SqlSelect,
    Vec<jawnql_sql_parser::OrderBy>,
    Option<SqlExpr>,
    Option<SqlExpr>,
) {
    let mut stripped = branch.clone();
    let order_by = std::mem::take(&mut stripped.order_by);
    let limit = stripped.limit.take();
    let offset = stripped.offset.take();
    (stripped, order_by, limit, offset)
}

/// Resolve a compound SELECT's ORDER BY terms against the first branch's
/// result columns, as SQLite does: a result alias, a column name, or a 1-based
/// ordinal. Any other expression fails with SQLite's "does not match any
/// column in the result set" rule (job 00001331).
fn compound_order_keys(
    order_by: &[jawnql_sql_parser::OrderBy],
    output_names: &[Option<String>],
    wildcards: bool,
    aliases: &[(String, Expr)],
) -> Result<Vec<OrderKey>, LowerError> {
    let mut keys = Vec::with_capacity(order_by.len());
    for order in order_by {
        if order.nulls.is_some() {
            return Err(unsupported("ORDER BY NULLS FIRST/LAST"));
        }
        let key_expr = match &order.expr {
            SqlExpr::Literal(jawnql_sql_parser::Literal::Integer(n)) => {
                let idx = if *n >= 1 { (*n as usize) - 1 } else { usize::MAX };
                match output_names.get(idx).and_then(|name| name.clone()) {
                    Some(name) => Expr::Column(name),
                    None => {
                        return Err(unsupported(
                            "compound ORDER BY term does not match any column in the result set",
                        ))
                    }
                }
            }
            SqlExpr::Column { name, .. } => {
                let alias_hit = aliases
                    .iter()
                    .find(|(alias, _)| alias.eq_ignore_ascii_case(name));
                match alias_hit {
                    Some((_, Expr::Column(target))) => Expr::Column(target.clone()),
                    Some(_) => {
                        return Err(unsupported("compound ORDER BY over a computed result column"))
                    }
                    None => {
                        let named = output_names
                            .iter()
                            .flatten()
                            .find(|col| col.eq_ignore_ascii_case(name))
                            .cloned();
                        match named {
                            Some(col) => Expr::Column(col),
                            None if wildcards => Expr::Column(name.clone()),
                            None => {
                                return Err(unsupported(
                                    "compound ORDER BY term does not match any column in the result set",
                                ))
                            }
                        }
                    }
                }
            }
            _ => {
                return Err(unsupported(
                    "compound ORDER BY term does not match any column in the result set",
                ))
            }
        };
        keys.push(OrderKey {
            expr: key_expr,
            desc: matches!(
                order.direction,
                Some(jawnql_sql_parser::SortDirection::Desc)
            ),
        });
    }
    Ok(keys)
}

fn aggregate_kind(name: &str) -> Option<AggKind> {
    match name {
        "count" => Some(AggKind::Count),
        "sum" => Some(AggKind::Sum),
        "avg" => Some(AggKind::Avg),
        "min" => Some(AggKind::Min),
        "max" => Some(AggKind::Max),
        "group_concat" => Some(AggKind::GroupConcat),
        _ => None,
    }
}

fn contains_aggregate(expr: &Expr) -> bool {
    match expr {
        Expr::Aggregate { .. } => true,
        Expr::Binary { left, right, .. } => contains_aggregate(left) || contains_aggregate(right),
        Expr::Unary { expr, .. } => contains_aggregate(expr),
        Expr::Case {
            when,
            then,
            otherwise,
        } => contains_aggregate(when) || contains_aggregate(then) || contains_aggregate(otherwise),
        Expr::Cast { expr, .. } => contains_aggregate(expr),
        Expr::Collate { expr, .. } => contains_aggregate(expr),
        Expr::Function { args, .. } => args.iter().any(contains_aggregate),
        Expr::PathExtract { doc, .. } => contains_aggregate(doc),
        Expr::InSubquery { expr, .. } => contains_aggregate(expr),
        Expr::RowInSubquery { exprs, .. } => exprs.iter().any(contains_aggregate),
        Expr::Literal(_) | Expr::Column(_) | Expr::Wildcard | Expr::Search { .. } | Expr::Param(_) | Expr::OuterColumn(_) => false,
        Expr::Exists { .. } | Expr::ScalarSubquery(_) => false,
        Expr::Window { .. } => false,
    }
}

fn collect_aggregates(expr: &Expr, out: &mut Vec<Expr>) {
    match expr {
        Expr::Window { .. } => {}
        Expr::Aggregate { .. } => {
            if !out.contains(expr) {
                out.push(expr.clone());
            }
        }
        Expr::Binary { left, right, .. } => {
            collect_aggregates(left, out);
            collect_aggregates(right, out);
        }
        Expr::Unary { expr, .. } => collect_aggregates(expr, out),
        Expr::Case {
            when,
            then,
            otherwise,
        } => {
            collect_aggregates(when, out);
            collect_aggregates(then, out);
            collect_aggregates(otherwise, out);
        }
        Expr::Cast { expr, .. } => collect_aggregates(expr, out),
        Expr::Collate { expr, .. } => collect_aggregates(expr, out),
        Expr::Function { args, .. } => {
            for arg in args {
                collect_aggregates(arg, out);
            }
        }
        Expr::PathExtract { .. } | Expr::Literal(_) | Expr::Column(_) | Expr::Wildcard | Expr::Search { .. } | Expr::Param(_) | Expr::OuterColumn(_) => {}
        Expr::InSubquery { expr, .. } => collect_aggregates(expr, out),
        Expr::RowInSubquery { exprs, .. } => {
            for expr in exprs {
                collect_aggregates(expr, out);
            }
        }
        Expr::Exists { .. } | Expr::ScalarSubquery(_) => {}
    }
}

/// A SELECT alias substitutes for a bare column name in GROUP BY, HAVING and
/// ORDER BY (SQLite resolves output aliases there), as long as it names a
/// select item; otherwise the expression lowers normally.
fn lower_constant_select(
    select: &SqlSelect,
    ctes: Option<Vec<(String, Option<Vec<String>>, Plan)>>,
) -> Result<Plan, LowerError> {
    if select.where_clause.is_some() || !select.group_by.is_empty() || select.having.is_some() {
        return Err(unsupported(
            "WHERE/GROUP BY/HAVING on a SELECT without FROM",
        ));
    }
    if !select.order_by.is_empty() {
        return Err(unsupported("ORDER BY on a SELECT without FROM"));
    }
    let mut columns = Vec::with_capacity(select.columns.len());
    let mut exprs = Vec::with_capacity(select.columns.len());
    let mut all_literal = true;
    for (idx, item) in select.columns.iter().enumerate() {
        let SqlSelectItem::Expr { expr, alias } = item else {
            return Err(unsupported("wildcard in a SELECT without FROM"));
        };
        let lowered = lower_expr_ctx(expr, &[], false)?;
        if !matches!(lowered, Expr::Literal(_)) {
            all_literal = false;
        }
        columns.push(alias.clone().unwrap_or_else(|| format!("column{}", idx + 1)));
        exprs.push(lowered);
    }
    let output_names: Vec<Option<String>> = columns.iter().cloned().map(Some).collect();
    // A FROM-less SELECT whose items are plain literals stays Plan::Values;
    // any other constant expression (date(), strftime(), json_set(), 2 + 3,
    // a bound parameter, ...) lowers onto Plan::ValueRows so the executor's
    // scalar evaluator runs it once per row, like SQLite (job 00001284).
    let mut plan = if all_literal {
        let row = exprs
            .into_iter()
            .map(|expr| match expr {
                Expr::Literal(value) => value,
                _ => unreachable!("all_literal checked every item"),
            })
            .collect();
        Plan::Values { columns, rows: vec![row] }
    } else {
        Plan::ValueRows { columns, rows: vec![exprs] }
    };
    if select.limit.is_some() {
        let limit = literal_limit(select.limit.as_ref().unwrap())?;
        let offset = select
            .offset
            .as_ref()
            .map(literal_offset)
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
    let mut trailing_order: Vec<jawnql_sql_parser::OrderBy> = Vec::new();
    let mut trailing_limit: Option<SqlExpr> = None;
    let mut trailing_offset: Option<SqlExpr> = None;
    for (idx, (op, rhs)) in select.compounds.iter().enumerate() {
        let plan_op = match op {
            SqlCompoundOp::Union => CompoundOp::Union,
            SqlCompoundOp::UnionAll => CompoundOp::UnionAll,
            SqlCompoundOp::Intersect => CompoundOp::Intersect,
            SqlCompoundOp::Except => CompoundOp::Except,
        };
        let right = if idx == select.compounds.len() - 1 {
            let (branch, order_by, limit, offset) = split_compound_trailing(rhs);
            trailing_order = order_by;
            trailing_limit = limit;
            trailing_offset = offset;
            lower_select(&branch)?
        } else {
            lower_select(rhs)?
        };
        plan = Plan::Compound {
            op: plan_op,
            left: Box::new(plan),
            right: Box::new(right),
        };
    }
    if !trailing_order.is_empty() {
        let keys = compound_order_keys(&trailing_order, &output_names, false, &[])?;
        plan = plan.order(keys);
    }
    plan = apply_select_limit(plan, trailing_limit.as_ref(), trailing_offset.as_ref())?;
    if let Some(ctes) = ctes {
        plan = Plan::With {
            ctes,
            body: Box::new(plan),
        };
    }
    Ok(plan)
}

fn lower_clause_expr(
    expr: &SqlExpr,
    aliases: &[(String, Expr)],
    sources: &[FromSource],
    joined: bool,
) -> Result<Expr, LowerError> {
    if let SqlExpr::Column { table: None, name } = expr {
        if let Some((_, lowered)) = aliases.iter().find(|(alias, _)| alias == name) {
            return Ok(lowered.clone());
        }
    }
    let lowered = lower_expr_ctx(expr, sources, joined)?;
    Ok(substitute_aliases(lowered, aliases))
}

/// Replace bare `Expr::Column` names matching a SELECT alias anywhere in a
/// lowered GROUP BY / HAVING / ORDER BY expression (SQLite resolves aliases in
/// those clauses, including nested forms such as `HAVING c > 1`).
fn substitute_aliases(expr: Expr, aliases: &[(String, Expr)]) -> Expr {
    if aliases.is_empty() {
        return expr;
    }
    let find = |name: &str| aliases.iter().find(|(alias, _)| alias == name).map(|(_, e)| e.clone());
    match expr {
        Expr::Column(name) => match find(&name) {
            Some(found) => found,
            None => Expr::Column(name),
        },
        Expr::Binary { op, left, right } => Expr::Binary {
            op,
            left: Box::new(substitute_aliases(*left, aliases)),
            right: Box::new(substitute_aliases(*right, aliases)),
        },
        Expr::Unary { op, expr } => Expr::Unary {
            op,
            expr: Box::new(substitute_aliases(*expr, aliases)),
        },
        Expr::Case {
            when,
            then,
            otherwise,
        } => Expr::Case {
            when: Box::new(substitute_aliases(*when, aliases)),
            then: Box::new(substitute_aliases(*then, aliases)),
            otherwise: Box::new(substitute_aliases(*otherwise, aliases)),
        },
        Expr::Cast { expr, type_name } => Expr::Cast {
            expr: Box::new(substitute_aliases(*expr, aliases)),
            type_name,
        },
        Expr::Function {
            name,
            args,
            distinct,
        } => Expr::Function {
            name,
            args: args
                .into_iter()
                .map(|arg| substitute_aliases(arg, aliases))
                .collect(),
            distinct,
        },
        Expr::Window {
            name,
            star,
            partition_by,
            order_by,
        } => Expr::Window {
            name,
            star,
            partition_by: partition_by
                .into_iter()
                .map(|expr| substitute_aliases(expr, aliases))
                .collect(),
            order_by: order_by
                .into_iter()
                .map(|key| OrderKey {
                    expr: substitute_aliases(key.expr, aliases),
                    desc: key.desc,
                })
                .collect(),
        },
        Expr::Aggregate { kind, expr } => Expr::Aggregate {
            kind,
            expr: Box::new(substitute_aliases(*expr, aliases)),
        },
        Expr::PathExtract { doc, path } => Expr::PathExtract {
            doc: Box::new(substitute_aliases(*doc, aliases)),
            path,
        },
        Expr::InSubquery {
            expr,
            plan,
            negated,
        } => Expr::InSubquery {
            expr: Box::new(substitute_aliases(*expr, aliases)),
            plan,
            negated,
        },
        Expr::RowInSubquery {
            exprs,
            plan,
            negated,
        } => Expr::RowInSubquery {
            exprs: exprs
                .into_iter()
                .map(|e| substitute_aliases(e, aliases))
                .collect(),
            plan,
            negated,
        },
        other => other,
    }
}

fn table_source(source: &SqlTableSource, clause: &str) -> Result<String, LowerError> {
    match source {
        SqlTableSource::Table { schema: None, name } => Ok(name.clone()),
        SqlTableSource::Table { schema: Some(schema), name } => {
            // SQLite's `main` is the database itself and `temp` the connection's
            // temp tables; jawnql keeps one catalog (CREATE TEMP TABLE records
            // the temporary option on it), so a `main.`/`temp.` qualifier is
            // dropped and the catalog resolves the name (a missing table still
            // fails as no such table). An attached-database schema is refused
            // with the schema named (job 00001297).
            if schema.eq_ignore_ascii_case("main") || schema.eq_ignore_ascii_case("temp") {
                Ok(name.clone())
            } else {
                Err(unsupported(format!(
                    "schema-qualified tables in {clause} (attached schema {schema})"
                )))
            }
        }
        _ => Err(unsupported(format!(
            "subquery/table-function {clause} source"
        ))),
    }
}

fn push_source(
    sources: &mut Vec<FromSource>,
    table: String,
    alias: Option<String>,
) -> FromSource {
    let alias = alias.unwrap_or_else(|| table.clone());
    let occurrences = sources.iter().filter(|source| source.table == table).count();
    let prefix = if occurrences == 0 {
        table.clone()
    } else {
        format!("{table}#{}", occurrences + 1)
    };
    let source = FromSource {
        table,
        alias,
        prefix,
    };
    sources.push(source.clone());
    source
}

/// Attach a WHERE predicate to the plan. An FTS5 `MATCH` lowers to
/// `Expr::Search` and becomes a [`Plan::Search`] over the scanned table; an
/// AND keeps its other conjuncts as a Filter above the search. A search under
/// OR or NOT is refused rather than guessed.
/// Split a WHERE predicate at the AND boundary, flattening nested ANDs.
fn split_and_conjuncts(expr: Expr, out: &mut Vec<Expr>) {
    match expr {
        Expr::Binary {
            op: BinOp::And,
            left,
            right,
        } => {
            split_and_conjuncts(*left, out);
            split_and_conjuncts(*right, out);
        }
        other => out.push(other),
    }
}

fn join_and_conjuncts(mut conjuncts: Vec<Expr>) -> Option<Expr> {
    let first = conjuncts.first().cloned()?;
    Some(
        conjuncts
            .drain(1..)
            .fold(first, |left, right| Expr::Binary {
                op: BinOp::And,
                left: Box::new(left),
                right: Box::new(right),
            }),
    )
}

/// True when a conjunct references only qualified columns of sources that
/// exist BEFORE a lateral `json_each` expansion (no column of the json_each
/// alias, no unqualified name that could be one of its columns), and carries
/// nothing that must stay above the expansion (aggregate, subquery, outer
/// reference, search).
fn pushable_below_json_each(expr: &Expr, json_alias: &str) -> bool {
    fn walk(expr: &Expr, json_alias: &str) -> bool {
        match expr {
            Expr::Literal(_) | Expr::Param(_) => true,
            Expr::Column(name) => match name.split_once('.') {
                Some((prefix, _)) => !prefix.eq_ignore_ascii_case(json_alias),
                None => false,
            },
            Expr::Binary { left, right, .. } => {
                walk(left, json_alias) && walk(right, json_alias)
            }
            Expr::Unary { expr, .. } => walk(expr, json_alias),
            Expr::Cast { expr, .. } => walk(expr, json_alias),
            Expr::Function { args, .. } => args.iter().all(|arg| walk(arg, json_alias)),
            Expr::Case {
                when,
                then,
                otherwise,
            } => {
                walk(when, json_alias) && walk(then, json_alias) && walk(otherwise, json_alias)
            }
            Expr::PathExtract { doc, .. } => walk(doc, json_alias),
            _ => false,
        }
    }
    walk(expr, json_alias)
}

/// Evaluate the WHERE conjuncts that only read the rows built before a lateral
/// `json_each(...)` expansion on those rows instead of on every emitted
/// element. `FROM a, json_each(a.measures) j WHERE a.measures is not null and
/// json_valid(a.measures)` otherwise re-checks the base-row guard for each
/// array element (job 00001250: the steps_daily view).
fn push_where_below_json_each(plan: Plan, predicate: Expr) -> (Plan, Expr) {
    let Plan::JsonEach {
        input,
        value,
        path,
        alias,
    } = plan
    else {
        return (plan, predicate);
    };
    let mut conjuncts = Vec::new();
    split_and_conjuncts(predicate, &mut conjuncts);
    let mut base = Vec::new();
    let mut above = Vec::new();
    for conjunct in conjuncts {
        if pushable_below_json_each(&conjunct, &alias) {
            base.push(conjunct);
        } else {
            above.push(conjunct);
        }
    }
    let inner = match join_and_conjuncts(base) {
        Some(predicate) => Plan::Filter {
            input,
            predicate,
        },
        None => *input,
    };
    let json_each = Plan::JsonEach {
        input: Box::new(inner),
        value,
        path,
        alias,
    };
    let remaining = join_and_conjuncts(above).unwrap_or(Expr::Literal(Value::Bool(true)));
    (json_each, remaining)
}

fn apply_where(plan: Plan, predicate: Expr) -> Result<Plan, LowerError> {
    let (plan, predicate) = push_where_below_json_each(plan, predicate);
    match predicate {
        Expr::Search { kind, query, table } => {
            if let Plan::Join {
                left,
                right,
                kind: join_kind,
                on,
            } = plan
            {
                if let Some(name) = table.as_deref() {
                    if matches!(left.as_ref(), Plan::Scan { table: scanned, .. } if scanned.eq_ignore_ascii_case(name)) {
                        let searched = Plan::Search {
                            input: left,
                            kind,
                            query,
                        };
                        return Ok(Plan::Join {
                            left: Box::new(searched),
                            right,
                            kind: join_kind,
                            on,
                        });
                    }
                    if matches!(right.as_ref(), Plan::Scan { table: scanned, .. } if scanned.eq_ignore_ascii_case(name)) {
                        let searched = Plan::Search {
                            input: right,
                            kind,
                            query,
                        };
                        return Ok(Plan::Join {
                            left,
                            right: Box::new(searched),
                            kind: join_kind,
                            on,
                        });
                    }
                }
                return Err(unsupported("MATCH over a join must name a joined FTS table"));
            }
            Ok(Plan::Search {
                input: Box::new(plan),
                kind,
                query,
            })
        }
        Expr::Binary {
            op: BinOp::And,
            left,
            right,
        } => {
            if !contains_search(&left) && !contains_search(&right) {
                return Ok(plan.filter(Expr::Binary {
                    op: BinOp::And,
                    left,
                    right,
                }));
            }
            let plan = apply_where(plan, *left)?;
            apply_where(plan, *right)
        }
        other => {
            if contains_search(&other) {
                return Err(unsupported("MATCH inside a non-AND predicate"));
            }
            Ok(plan.filter(other))
        }
    }
}

/// True when the expression contains an FTS/vector search predicate.
fn contains_search(expr: &Expr) -> bool {
    match expr {
        Expr::Search { .. } => true,
        Expr::Binary { left, right, .. } => contains_search(left) || contains_search(right),
        Expr::Unary { expr, .. } | Expr::Aggregate { expr, .. } => contains_search(expr),
        Expr::PathExtract { doc, .. } => contains_search(doc),
        Expr::Cast { expr, .. } => contains_search(expr),
        Expr::Function { args, .. } => args.iter().any(contains_search),
        Expr::Case {
            when,
            then,
            otherwise,
        } => contains_search(when) || contains_search(then) || contains_search(otherwise),
        _ => false,
    }
}

/// Standalone `VALUES (expr, ...), ...`: SQLite treats it as a row source with
/// `column1`, `column2`, ... output names, the rows in written order. Each cell
/// is lowered like an expression with no source tables, so literals, bound
/// parameters and scalar expressions work; every row must have the same width.
fn lower_values(values: &SqlValues) -> Result<Plan, LowerError> {
    if values.rows.is_empty() {
        return Err(unsupported("empty VALUES list"));
    }
    let width = values.rows[0].len();
    if width == 0 {
        return Err(unsupported("VALUES row with no terms"));
    }
    let mut rows = Vec::with_capacity(values.rows.len());
    for row in &values.rows {
        if row.len() != width {
            return Err(LowerError::InvalidLiteral(
                "all VALUES must have the same number of terms".to_string(),
            ));
        }
        let mut lowered = Vec::with_capacity(width);
        for expr in row {
            lowered.push(lower_expr_ctx(expr, &[], false)?);
        }
        rows.push(lowered);
    }
    let columns: Vec<String> = (1..=width).map(|index| format!("column{}", index)).collect();
    let mut plan = Plan::ValueRows {
        columns: columns.clone(),
        rows,
    };
    if !values.order_by.is_empty() {
        let aliases: Vec<(String, Expr)> = columns
            .iter()
            .map(|name| (name.clone(), Expr::Column(name.clone())))
            .collect();
        let mut keys = Vec::with_capacity(values.order_by.len());
        for order in &values.order_by {
            keys.push(OrderKey {
                expr: lower_values_order_expr(&order.expr, &aliases, &columns)?,
                desc: matches!(order.direction, Some(SortDirection::Desc)),
            });
        }
        plan = Plan::Order {
            input: Box::new(plan),
            keys,
        };
    }
    if values.limit.is_some() || values.offset.is_some() {
        if values.limit.is_none() {
            return Err(unsupported("OFFSET without LIMIT"));
        }
        let limit = literal_limit(values.limit.as_ref().unwrap())?;
        let offset = values
            .offset
            .as_ref()
            .map(literal_offset)
            .transpose()?
            .unwrap_or(0);
        plan = Plan::Limit {
            input: Box::new(plan),
            limit,
            offset,
        };
    }
    Ok(plan)
}

/// One `ORDER BY` term over a VALUES row source: an integer literal selects
/// the output column by position (SQLite `ORDER BY 1`), anything else resolves
/// against the `column1..columnN` names (aliases) or a constant expression.
fn lower_values_order_expr(
    expr: &SqlExpr,
    aliases: &[(String, Expr)],
    columns: &[String],
) -> Result<Expr, LowerError> {
    if let SqlExpr::Literal(SqlLiteral::Integer(position)) = expr {
        let position = *position;
        if position < 1 || position as usize > columns.len() {
            return Err(LowerError::InvalidLiteral(format!(
                "ORDER BY position {} is outside the {} VALUES columns",
                position,
                columns.len()
            )));
        }
        return Ok(Expr::Column(columns[position as usize - 1].clone()));
    }
    lower_clause_expr(expr, aliases, &[], false)
}

/// Output column names of a view's SELECT list the way SQLite exposes them:
/// an explicit alias, else the bare column name of a plain column reference.
/// A wildcard (or anything else unnamed) returns an empty list so the
/// compiled query layout names the view's columns instead (job 00001334).
fn view_output_names(select: &SqlSelect) -> Vec<Option<String>> {
    let mut names = Vec::with_capacity(select.columns.len());
    for item in &select.columns {
        match item {
            SqlSelectItem::Wildcard | SqlSelectItem::TableWildcard(_) => return Vec::new(),
            SqlSelectItem::Expr { expr, alias } => names.push(match alias {
                Some(alias) => Some(alias.clone()),
                None => match expr {
                    SqlExpr::Column { name, .. } => Some(name.clone()),
                    _ => None,
                },
            }),
        }
    }
    names
}

fn lower_select(select: &SqlSelect) -> Result<Plan, LowerError> {
    let ctes = match &select.with {
        Some(with) => {
            if with.recursive {
                return Err(unsupported("recursive CTE"));
            }
            let mut lowered = Vec::with_capacity(with.ctes.len());
            for cte in &with.ctes {
                let plan = lower_select(&cte.query)?;
                let columns = if cte.columns.is_empty() {
                    None
                } else {
                    Some(cte.columns.clone())
                };
                lowered.push((cte.name.clone(), columns, plan));
            }
            Some(lowered)
        }
        None => None,
    };
    if select.from.is_empty() {
        return lower_constant_select(select, ctes);
    }
    let from = &select.from[0];
    // `INDEXED BY name` / `NOT INDEXED` is a planner hint only (SQLite uses it
    // to force an index; results never depend on it). jawnql accepts and
    // ignores it, like the SQLite planner would when the hint is not needed
    // (job 00001296).
    let extra_from = &select.from[1..];
    let joined = !extra_from.is_empty() || !from.joins.is_empty();
    let mut sources = Vec::new();
    let (base_table, mut plan) = match &from.source {
        SqlTableSource::TableFunction { name, args } if name.eq_ignore_ascii_case("json_each") => {
            let (value, path) = lower_json_each_arguments(args, &sources, joined)?;
            let alias = from.alias.clone().unwrap_or_else(|| "json_each".to_string());
            let plan = Plan::JsonEach {
                input: Box::new(Plan::Values {
                    columns: Vec::new(),
                    rows: vec![Vec::new()],
                }),
                value,
                path,
                alias: alias.clone(),
            };
            (alias, plan)
        }
        SqlTableSource::TableFunction { name, args } => {
            let plan = lower_pragma_table_function(name, args)?;
            let name_text = from.alias.clone().unwrap_or_else(|| name.clone());
            (name_text, plan)
        }
        other => {
            let base_table = table_source(other, "FROM")?;
            let plan = Plan::scan(&base_table);
            (base_table, plan)
        }
    };
    let base = push_source(&mut sources, base_table, from.alias.clone());
    for join in &from.joins {
        if join.natural || !join.using.is_empty() {
            return Err(unsupported("NATURAL/USING/INDEXED BY join"));
        }
        let kind = match join.kind {
            SqlJoinKind::Inner => JoinKind::Inner,
            SqlJoinKind::Left | SqlJoinKind::LeftOuter => JoinKind::Left,
            SqlJoinKind::Cross => JoinKind::Cross,
            SqlJoinKind::Right | SqlJoinKind::Full => {
                return Err(unsupported("RIGHT/FULL JOIN"));
            }
        };
        let right_table = table_source(&join.source, "JOIN")?;
        push_source(&mut sources, right_table.clone(), join.alias.clone());
        let on = match &join.on {
            Some(expr) => lower_expr_ctx(expr, &sources, true)?,
            None if kind == JoinKind::Cross => Expr::Literal(Value::Bool(true)),
            None => return Err(unsupported("JOIN without ON")),
        };
        plan = Plan::Join {
            left: Box::new(plan),
            right: Box::new(Plan::scan(&right_table)),
            kind,
            on,
        };
    }
    // Comma-separated FROM entries are cross joins; a `json_each(...)` entry is
    // a correlated lateral source expanded over the rows built so far.
    for extra in extra_from {
        match &extra.source {
            SqlTableSource::TableFunction { name, args } if name.eq_ignore_ascii_case("json_each") => {
                let (value, path) = lower_json_each_arguments(args, &sources, true)?;
                let alias = extra.alias.clone().unwrap_or_else(|| "json_each".to_string());
                push_source(&mut sources, alias.clone(), extra.alias.clone());
                plan = Plan::JsonEach {
                    input: Box::new(plan),
                    value,
                    path,
                    alias,
                };
            }
            SqlTableSource::TableFunction { name, args } => {
                let right = lower_pragma_table_function(name, args)?;
                let name_text = extra.alias.clone().unwrap_or_else(|| name.clone());
                push_source(&mut sources, name_text, extra.alias.clone());
                plan = Plan::Join {
                    left: Box::new(plan),
                    right: Box::new(right),
                    kind: JoinKind::Cross,
                    on: Expr::Literal(Value::Bool(true)),
                };
            }
            other => {
                let right_table = table_source(other, "FROM")?;
                push_source(&mut sources, right_table.clone(), extra.alias.clone());
                plan = Plan::Join {
                    left: Box::new(plan),
                    right: Box::new(Plan::scan(&right_table)),
                    kind: JoinKind::Cross,
                    on: Expr::Literal(Value::Bool(true)),
                };
            }
        }
        for join in &extra.joins {
            if join.natural || !join.using.is_empty() {
                return Err(unsupported("NATURAL/USING/INDEXED BY join"));
            }
            let kind = match join.kind {
                SqlJoinKind::Inner => JoinKind::Inner,
                SqlJoinKind::Left | SqlJoinKind::LeftOuter => JoinKind::Left,
                SqlJoinKind::Cross => JoinKind::Cross,
                SqlJoinKind::Right | SqlJoinKind::Full => {
                    return Err(unsupported("RIGHT/FULL JOIN"));
                }
            };
            let right_table = table_source(&join.source, "JOIN")?;
            push_source(&mut sources, right_table.clone(), join.alias.clone());
            let on = match &join.on {
                Some(expr) => lower_expr_ctx(expr, &sources, true)?,
                None if kind == JoinKind::Cross => Expr::Literal(Value::Bool(true)),
                None => return Err(unsupported("JOIN without ON")),
            };
            plan = Plan::Join {
                left: Box::new(plan),
                right: Box::new(Plan::scan(&right_table)),
                kind,
                on,
            };
        }
    }
    if let Some(predicate) = &select.where_clause {
        let lowered = lower_expr_ctx(predicate, &sources, joined)?;
        plan = apply_where(plan, lowered)?;
    }

    let mut project = Vec::new();
    let mut wildcard = false;
    let mut aliases: Vec<(String, Expr)> = Vec::new();
    for item in &select.columns {
        match item {
            SqlSelectItem::Wildcard => {
                wildcard = true;
                project.push(Expr::Wildcard);
            }
            SqlSelectItem::TableWildcard(qualifier) => {
                if joined {
                    return Err(unsupported("qualified wildcard over a join"));
                }
                if qualifier != &base.alias && qualifier != &base.table {
                    return Err(unsupported("unknown table wildcard"));
                }
                wildcard = true;
                project.push(Expr::Wildcard);
            }
            SqlSelectItem::Expr { expr, alias } => {
                let lowered = lower_expr_ctx(expr, &sources, joined)?;
                if let Some(alias) = alias {
                    aliases.push((alias.clone(), lowered.clone()));
                }
                project.push(lowered);
            }
        }
    }
    // A lone wildcard (`SELECT *`, `SELECT t.*`) is the plain scan layout and
    // needs no projection; a wildcard mixed with expressions (or repeated) is
    // kept as a placeholder the executor compiler expands in place.
    if wildcard && project.len() == 1 {
        project.clear();
    }
    let wildcard_columns = project.iter().any(|expr| matches!(expr, Expr::Wildcard));
    // Result-column names of the first branch, for a compound SELECT's
    // trailing ORDER BY resolution (job 00001331); captured before the
    // projection takes ownership of `project`.
    let output_names: Vec<Option<String>> = project
        .iter()
        .map(|expr| match expr {
            Expr::Column(name) => Some(name.rsplit('.').next().unwrap_or(name).to_string()),
            _ => None,
        })
        .collect();

    let mut group_by = Vec::with_capacity(select.group_by.len());
    for expr in &select.group_by {
        let lowered = lower_clause_expr(expr, &aliases, &sources, joined)?;
        if contains_aggregate(&lowered) {
            return Err(unsupported("aggregate in GROUP BY"));
        }
        group_by.push(lowered);
    }
    let having = select
        .having
        .as_ref()
        .map(|expr| lower_clause_expr(expr, &aliases, &sources, joined))
        .transpose()?;
    let mut order_keys = Vec::with_capacity(select.order_by.len());
    for order in &select.order_by {
        if order.nulls.is_some() {
            return Err(unsupported("ORDER BY NULLS FIRST/LAST"));
        }
        order_keys.push(OrderKey {
            expr: lower_clause_expr(&order.expr, &aliases, &sources, joined)?,
            desc: matches!(order.direction, Some(jawnql_sql_parser::SortDirection::Desc)),
        });
    }

    let mut aggs = Vec::new();
    for expr in &project {
        collect_aggregates(expr, &mut aggs);
    }
    if let Some(predicate) = &having {
        collect_aggregates(predicate, &mut aggs);
    }
    for key in &order_keys {
        collect_aggregates(&key.expr, &mut aggs);
    }
    if wildcard_columns && (!group_by.is_empty() || having.is_some() || !aggs.is_empty()) {
        return Err(unsupported("wildcard with GROUP BY/aggregate result columns"));
    }
    if !group_by.is_empty() || having.is_some() || !aggs.is_empty() {
        plan = Plan::Aggregate {
            input: Box::new(plan),
            group_by,
            aggs,
        };
        if let Some(predicate) = having {
            plan = plan.filter(predicate);
        }
    }
    if !project.is_empty() {
        plan = plan.project(project);
    }
    if select.distinct {
        plan = Plan::Distinct {
            input: Box::new(plan),
        };
    }
    if !order_keys.is_empty() {
        plan = plan.order(order_keys);
    }
    if select.limit.is_some() {
        let limit = literal_limit(select.limit.as_ref().unwrap())?;
        let offset = select
            .offset
            .as_ref()
            .map(literal_offset)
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
    let select_wildcards = wildcard || wildcard_columns;
    let mut trailing_order: Vec<jawnql_sql_parser::OrderBy> = Vec::new();
    let mut trailing_limit: Option<SqlExpr> = None;
    let mut trailing_offset: Option<SqlExpr> = None;
    for (idx, (op, rhs)) in select.compounds.iter().enumerate() {
        let plan_op = match op {
            SqlCompoundOp::Union => CompoundOp::Union,
            SqlCompoundOp::UnionAll => CompoundOp::UnionAll,
            SqlCompoundOp::Intersect => CompoundOp::Intersect,
            SqlCompoundOp::Except => CompoundOp::Except,
        };
        let right = if idx == select.compounds.len() - 1 {
            let (branch, order_by, limit, offset) = split_compound_trailing(rhs);
            trailing_order = order_by;
            trailing_limit = limit;
            trailing_offset = offset;
            lower_select(&branch)?
        } else {
            lower_select(rhs)?
        };
        plan = Plan::Compound {
            op: plan_op,
            left: Box::new(plan),
            right: Box::new(right),
        };
    }
    if !trailing_order.is_empty() {
        let keys = compound_order_keys(
            &trailing_order,
            &output_names,
            select_wildcards,
            &aliases,
        )?;
        plan = plan.order(keys);
    }
    plan = apply_select_limit(plan, trailing_limit.as_ref(), trailing_offset.as_ref())?;
    if let Some(ctes) = ctes {
        plan = Plan::With {
            ctes,
            body: Box::new(plan),
        };
    }
    Ok(plan)
}

fn lower_json_each_arguments(
    args: &[SqlExpr],
    sources: &[FromSource],
    joined: bool,
) -> Result<(Expr, Option<Expr>), LowerError> {
    if args.is_empty() || args.len() > 2 {
        return Err(unsupported("json_each takes one or two arguments"));
    }
    let value = lower_expr_ctx(&args[0], sources, joined)?;
    let path = if args.len() == 2 {
        Some(lower_expr_ctx(&args[1], sources, joined)?)
    } else {
        None
    };
    Ok((value, path))
}

fn lower_pragma_argument(expr: &SqlExpr) -> Result<Expr, LowerError> {
    match expr {
        SqlExpr::Parameter(name) => Ok(Expr::Param(name.clone())),
        SqlExpr::Literal(literal) => Ok(Expr::Literal(lower_literal(literal)?)),
        SqlExpr::Column { name, .. } => Ok(Expr::Literal(Value::Text(name.clone()))),
        _ => Err(unsupported("PRAGMA argument form")),
    }
}

fn pragma_function_name(name: &str) -> Option<&'static str> {
    match name.to_ascii_lowercase().as_str() {
        "pragma_table_info" | "pragma_table_xinfo" => Some("table_info"),
        "pragma_table_list" => Some("table_list"),
        "pragma_index_list" => Some("index_list"),
        "pragma_index_info" => Some("index_info"),
        "pragma_foreign_key_list" => Some("foreign_key_list"),
        _ => None,
    }
}

fn lower_pragma_table_function(name: &str, args: &[SqlExpr]) -> Result<Plan, LowerError> {
    let pragma = pragma_function_name(name)
        .ok_or_else(|| unsupported(format!("table-valued function {name}")))?;
    let args = args
        .iter()
        .map(lower_pragma_argument)
        .collect::<Result<Vec<_>, _>>()?;
    pragma_plan(pragma, args)
}

fn pragma_plan(name: &str, args: Vec<Expr>) -> Result<Plan, LowerError> {
    match name {
        "table_info" | "table_xinfo" | "index_list" | "index_info" | "foreign_key_list" => {
            if args.len() != 1 {
                return Err(unsupported(format!("PRAGMA {name} needs one argument")));
            }
        }
        "table_list" => {
            if !args.is_empty() {
                return Err(unsupported("PRAGMA table_list takes no argument"));
            }
        }
        _ => return Err(refuse_pragma(name)),
    }
    Ok(Plan::Pragma {
        name: name.to_string(),
        args,
    })
}

fn refuse_pragma(name: &str) -> LowerError {
    if let Some(tooling) = maintenance_pragma_tooling(name) {
        return unsupported(format!(
            "PRAGMA {name} is a maintenance/tuning pragma refused on the query path: use {tooling}"
        ));
    }
    unsupported(format!("PRAGMA {name}"))
}

/// Maintenance and tuning PRAGMAs that SQLite callers use and jawnql refuses on
/// the query path by design (job 00001339): a store integrity check needs the
/// store and its key, compaction is `jawnql store compact`, and the tuning
/// knobs are service/storage connection policy, not SQL. Returns the tooling
/// replacement named in the refusal. The corpus classification
/// (`scripts/jawnql_sql_corpus.pl` feature `pragma_maintenance`) lists the same
/// set as engine-tooling, and `scripts/jawnql_usability.pl` records the
/// expected refusal on the `pragma_integrity_check` and `pragma_foreign_keys`
/// probes.
fn maintenance_pragma_tooling(name: &str) -> Option<&'static str> {
    match name {
        "integrity_check" => Some("`jawnql store check` (or `jawnql doctor`)"),
        "quick_check" => Some("`jawnql store check --quick` (or `jawnql doctor`)"),
        "optimize" | "analysis_limit" | "wal_checkpoint" | "incremental_vacuum" | "auto_vacuum" => {
            Some("`jawnql store compact` / `jawnql doctor`")
        }
        "foreign_keys" | "defer_foreign_keys" | "recursive_triggers" | "ignore_check_constraints" => {
            Some("the store/service write path (connection policy, not SQL)")
        }
        "journal_mode" | "synchronous" | "cache_size" | "busy_timeout" | "mmap_size"
        | "temp_store" | "locking_mode" | "query_only" | "journal_size_limit" | "cache_spill"
        | "max_page_count" | "page_size" | "encoding" | "user_version" | "application_id"
        | "schema_version" | "read_uncommitted" | "secure_delete" | "trusted_schema"
        | "reverse_unordered_selects" | "case_sensitive_like" | "legacy_file_format"
        | "legacy_alter_table" | "automatic_index" | "cell_size_check"
        | "checkpoint_fullfsync" | "threads" | "writable_schema" | "hard_heap_limit"
        | "soft_heap_limit" | "page_count" | "freelist_count" => {
            Some("the store/service connection policy, not SQL")
        }
        _ => None,
    }
}

fn lower_pragma(pragma: &PragmaStatement) -> Result<Plan, LowerError> {
    let name = pragma.name.to_ascii_lowercase();
    let args: Vec<Expr> = match &pragma.value {
        None => Vec::new(),
        Some(PragmaValue::Call(exprs)) => exprs
            .iter()
            .map(lower_pragma_argument)
            .collect::<Result<Vec<_>, _>>()?,
        Some(PragmaValue::Assign(_)) => {
            return Err(if let Some(tooling) = maintenance_pragma_tooling(&name) {
                unsupported(format!(
                    "PRAGMA {name} = <value> is a maintenance/tuning pragma refused on the query path: use {tooling}"
                ))
            } else {
                unsupported("PRAGMA assignment")
            });
        }
    };
    pragma_plan(&name, args)
}

fn number_params(expr: &mut Expr, counter: &mut usize) {
    match expr {
        Expr::Param(name) if name == "?" => {
            *counter += 1;
            *name = format!("?{counter}");
        }
        Expr::Param(name) if name.starts_with('?') => {
            if let Ok(index) = name[1..].parse::<usize>() {
                if index > *counter {
                    *counter = index;
                }
            }
        }
        Expr::Binary { left, right, .. } => {
            number_params(left, counter);
            number_params(right, counter);
        }
        Expr::Unary { expr, .. } => number_params(expr, counter),
        Expr::Case {
            when,
            then,
            otherwise,
        } => {
            number_params(when, counter);
            number_params(then, counter);
            number_params(otherwise, counter);
        }
        Expr::Cast { expr, .. } => number_params(expr, counter),
        Expr::Function { args, .. } => {
            for arg in args {
                number_params(arg, counter);
            }
        }
        Expr::InSubquery { expr, .. } => number_params(expr, counter),
        Expr::RowInSubquery { exprs, .. } => {
            for expr in exprs {
                number_params(expr, counter);
            }
        }
        _ => {}
    }
}

/// Lower a column `DEFAULT` clause's recorded SQL text to a constant value
/// for `INSERT ... DEFAULT VALUES` (job 00001295). A plain literal (including
/// a signed number) is evaluated; an expression that needs the executor
/// returns `None` so the write compiler can refuse it by name instead of
/// storing a wrong value.
pub fn lower_default_literal(text: &str) -> Option<Value> {
    let statement = jawnql_sql_parser::parse_statement(&format!("SELECT {text}")).ok()?;
    let SqlStatement::Select(select) = statement else {
        return None;
    };
    if !select.from.is_empty() || !select.compounds.is_empty() || select.columns.len() != 1 {
        return None;
    }
    let SqlSelectItem::Expr { expr, .. } = &select.columns[0] else {
        return None;
    };
    match lower_expr_ctx(expr, &[], false).ok()? {
        Expr::Literal(value) => Some(value),
        Expr::Unary { op: UnOp::Neg, expr } => match *expr {
            Expr::Literal(Value::Int(number)) => Some(Value::Int(-number)),
            Expr::Literal(Value::Float(number)) => Some(Value::Float(-number)),
            _ => None,
        },
        _ => None,
    }
}

fn lower_insert(insert: &SqlInsert) -> Result<Plan, LowerError> {
    let conflict = lower_conflict_policy(insert.or, "INSERT")?;
    let returning = lower_returning(&insert.returning, &insert.table)?;
    let mut counter = 0usize;
    let source = match &insert.source {
        jawnql_sql_parser::InsertSource::Values(source_rows) => {
            let mut rows = Vec::with_capacity(source_rows.len());
            for row in source_rows {
                let mut values = Vec::with_capacity(row.len());
                for expr in row {
                    values.push(lower_expr_ctx(expr, &[], false)?);
                }
                rows.push(values);
            }
            for row in &mut rows {
                for expr in row {
                    number_params(expr, &mut counter);
                }
            }
            if insert.columns.len() == 1
                && insert.columns[0].eq_ignore_ascii_case(&insert.table)
                && rows.len() == 1
                && rows[0].len() == 1
            {
                if let Expr::Literal(Value::Text(command)) = &rows[0][0] {
                    if command.eq_ignore_ascii_case("optimize") {
                        // FTS5 `INSERT INTO <fts>(<fts>) VALUES('optimize')` is an
                        // engine-native index maintenance command; the native FTS
                        // index is maintained on every change, so accepting the
                        // command is a no-op plan.
                        return Ok(Plan::Values {
                            columns: Vec::new(),
                            rows: Vec::new(),
                        });
                    }
                }
            }
            crate::InsertSource::Values(rows)
        }
        // `INSERT ... SELECT`: lower the query body as its own plan; the
        // executor evaluates it to the rows to insert (job 00001295).
        jawnql_sql_parser::InsertSource::Select(select) => {
            crate::InsertSource::Select(Box::new(lower_select(select)?))
        }
        // `INSERT ... DEFAULT VALUES`: one row of the catalog's column
        // defaults, resolved against the table at write-compile time.
        jawnql_sql_parser::InsertSource::DefaultValues => {
            crate::InsertSource::DefaultValues
        }
    };
    let mut returning = returning;
    for expr in &mut returning {
        number_params(expr, &mut counter);
    }
    Ok(Plan::Insert {
        table: insert.table.clone(),
        columns: insert.columns.clone(),
        source,
        conflict,
        returning,
    })
}

/// Map the parser's `OR <action>` onto the planner's conflict policy (job
/// 00001292): ABORT is the default and REPLACE/IGNORE are implemented; FAIL
/// and ROLLBACK are refused rather than silently treated as ABORT.
fn lower_conflict_policy(
    action: Option<jawnql_sql_parser::ConflictAction>,
    clause: &str,
) -> Result<ConflictPolicy, LowerError> {
    use jawnql_sql_parser::ConflictAction;
    Ok(match action {
        None | Some(ConflictAction::Abort) => ConflictPolicy::Abort,
        Some(ConflictAction::Replace) => ConflictPolicy::Replace,
        Some(ConflictAction::Ignore) => ConflictPolicy::Ignore,
        Some(ConflictAction::Fail) => {
            return Err(unsupported(format!("{clause} conflict action FAIL")))
        }
        Some(ConflictAction::Rollback) => {
            return Err(unsupported(format!("{clause} conflict action ROLLBACK")))
        }
    })
}

/// Lower a `RETURNING` list (job 00001292) over the statement's table row:
/// `*` becomes `Expr::Wildcard` (the executor's compiled write plan expands it
/// to the table's columns) and every other item lowers like a SELECT
/// expression with the table as its only source.
fn lower_returning(items: &[SqlSelectItem], table: &str) -> Result<Vec<Expr>, LowerError> {
    if items.is_empty() {
        return Ok(Vec::new());
    }
    let sources = [FromSource {
        table: table.to_string(),
        alias: table.to_string(),
        prefix: table.to_string(),
    }];
    let mut out = Vec::with_capacity(items.len());
    for item in items {
        match item {
            SqlSelectItem::Wildcard => out.push(Expr::Wildcard),
            SqlSelectItem::TableWildcard(qualifier) => {
                if qualifier != table {
                    return Err(unsupported("RETURNING wildcard for another table"));
                }
                out.push(Expr::Wildcard);
            }
            SqlSelectItem::Expr { expr, .. } => out.push(lower_expr_ctx(expr, &sources, false)?),
        }
    }
    Ok(out)
}

fn lower_update(update: &SqlUpdate) -> Result<Plan, LowerError> {
    let conflict = lower_conflict_policy(update.or, "UPDATE")?;
    if update.alias.is_some() || !update.order_by.is_empty() || update.limit.is_some() {
        return Err(unsupported("UPDATE alias/ORDER BY/LIMIT"));
    }
    let returning = lower_returning(&update.returning, &update.table)?;
    let mut assignments = Vec::with_capacity(update.assignments.len());
    let sources = [FromSource {
        table: update.table.clone(),
        alias: update.alias.clone().unwrap_or_else(|| update.table.clone()),
        prefix: update.table.clone(),
    }];
    for (column, expr) in &update.assignments {
        assignments.push((column.clone(), lower_expr_ctx(expr, &sources, false)?));
    }
    let predicate = update
        .where_clause
        .as_ref()
        .map(|predicate| lower_expr_ctx(predicate, &sources, false))
        .transpose()?;
    let mut predicate = predicate;
    let mut returning = returning;
    let mut counter = 0usize;
    for (_, expr) in &mut assignments {
        number_params(expr, &mut counter);
    }
    if let Some(predicate) = &mut predicate {
        number_params(predicate, &mut counter);
    }
    for expr in &mut returning {
        number_params(expr, &mut counter);
    }
    Ok(Plan::Update {
        table: update.table.clone(),
        assignments,
        predicate,
        conflict,
        returning,
    })
}

fn lower_delete(delete: &SqlDelete) -> Result<Plan, LowerError> {
    if delete.alias.is_some() || !delete.order_by.is_empty() || delete.limit.is_some() {
        return Err(unsupported("DELETE alias/ORDER BY/LIMIT"));
    }
    let mut returning = lower_returning(&delete.returning, &delete.table)?;
    let predicate = delete
        .where_clause
        .as_ref()
        .map(|predicate| lower_expr(predicate, &delete.table, &delete.table))
        .transpose()?;
    let mut counter = 0usize;
    let mut predicate = predicate;
    if let Some(predicate) = &mut predicate {
        number_params(predicate, &mut counter);
    }
    for expr in &mut returning {
        number_params(expr, &mut counter);
    }
    Ok(Plan::Delete {
        table: delete.table.clone(),
        predicate,
        returning,
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use jawnql_sql_parser::parse_statement;

    #[test]
    fn schema_qualified_from_tables_resolve_main_and_temp() {
        // job 00001297: `main.` and `temp.` FROM qualifiers resolve to the one
        // catalog name (CREATE TEMP TABLE keeps the temporary option on it); an
        // attached-database schema is refused naming the schema.
        for (with, without) in [
            (
                "select a from main.items where a = 7",
                "select a from items where a = 7",
            ),
            (
                "select a from temp.items where a = 7",
                "select a from items where a = 7",
            ),
            (
                "select a.a from main.items a join temp.items b on a.a = b.a",
                "select a.a from items a join items b on a.a = b.a",
            ),
            (
                "select a from main.items a, temp.items b where a.a = b.a",
                "select a from items a, items b where a.a = b.a",
            ),
        ] {
            let qualified = lower_statement(&parse_statement(with).unwrap()).unwrap();
            let plain = lower_statement(&parse_statement(without).unwrap()).unwrap();
            assert_eq!(format!("{qualified:?}"), format!("{plain:?}"), "{with}");
        }
        let err = lower_statement(&parse_statement("select a from other.items").unwrap()).unwrap_err();
        let text = format!("{err:?}");
        assert!(text.contains("attached schema other"), "{text}");
    }

    #[test]
    fn indexed_by_hint_lowers_like_no_hint() {
        // job 00001296: INDEXED BY / NOT INDEXED is a planner hint only, so
        // the lowered plan is identical with or without it.
        for (with, without) in [
            (
                "select a from items indexed by idx_items_a where a = 7",
                "select a from items where a = 7",
            ),
            (
                "select a from items not indexed where a = 7",
                "select a from items where a = 7",
            ),
            (
                "select a.a from items a indexed by ia join items b indexed by ib on a.a = b.a",
                "select a.a from items a join items b on a.a = b.a",
            ),
            (
                "select a.a from items a, items b indexed by ib where a.a = b.a",
                "select a.a from items a, items b where a.a = b.a",
            ),
        ] {
            let statement = parse_statement(with).unwrap();
            let hinted = lower_statement(&statement).unwrap();
            let plain = lower_statement(&parse_statement(without).unwrap()).unwrap();
            assert_eq!(format!("{hinted:?}"), format!("{plain:?}"), "{with}");
        }
    }

    #[test]
    fn lowers_binary_collate_and_refuses_unsupported_expression_forms() {
        if let Ok(statement) = parse_statement("select a collate binary from items") {
            let plan = lower_statement(&statement).unwrap();
            let Plan::Project { columns, .. } = plan else {
                panic!("expected Project, got {plan:?}");
            };
            assert_eq!(columns, vec![Expr::Column("a".to_string())]);
        }
        // COLLATE NOCASE is carried to the executor (job 00001283).
        if let Ok(statement) = parse_statement("select count(*) from people where name = 'testing' collate nocase") {
            let plan = lower_statement(&statement).unwrap();
            let debug = format!("{plan:?}");
            assert!(debug.contains("Collate"), "{debug}");
            assert!(debug.contains("NOCASE"), "{debug}");
        }
        // LIKE ... ESCAPE lowers to SQLite's like(pattern, string, escape).
        if let Ok(statement) = parse_statement(
            "select setting from settings where setting like 'workspace\\_desk\\_%' escape '\\'",
        ) {
            let plan = lower_statement(&statement).unwrap();
            let Plan::Project { input, .. } = plan else {
                panic!("expected Project, got {plan:?}");
            };
            let Plan::Filter { predicate, .. } = *input else {
                panic!("expected Filter, got {input:?}");
            };
            match predicate {
                Expr::Function { name, args, .. } => {
                    assert_eq!(name, "like");
                    assert_eq!(args.len(), 3, "like(pattern, string, escape)");
                }
                other => panic!("expected the like() function, got {other:?}"),
            }
        }
        let cases = [
            ("select a collate rtrim from items", "COLLATE RTRIM"),
            ("select (a, b) from items", "row value expression"),
            (
                "select a from items where (a, b) < (1, 2)",
                "row value comparison other than",
            ),
            ("select sum(*) from items", "sum with *"),
        ];
        for (sql, expected) in cases {
            let Ok(statement) = parse_statement(sql) else {
                continue;
            };
            match lower_statement(&statement) {
                Err(LowerError::Unsupported(message)) => {
                    assert!(
                        message.to_ascii_uppercase().contains(&expected.to_ascii_uppercase()),
                        "{sql}: {message} should name {expected}"
                    );
                }
                other => panic!(
                    "{sql}: expected a documented refusal naming {expected}, got {other:?}"
                ),
            }
        }
    }


    #[test]
    fn lowers_conflict_policies_and_returning() {
        // job 00001292: INSERT/UPDATE OR REPLACE/IGNORE and RETURNING lower
        // onto the plan; FAIL and ROLLBACK are refused rather than downgraded.
        let statement = parse_statement(
            "insert or replace into items (a) values (1) returning a, a || '!' as shout",
        )
        .unwrap();
        let Plan::Insert { conflict, returning, source, .. } = lower_statement(&statement).unwrap()
        else {
            panic!("expected Insert");
        };
        assert_eq!(conflict, ConflictPolicy::Replace);
        let crate::InsertSource::Values(rows) = source else {
            panic!("expected a VALUES source");
        };
        assert_eq!(rows.len(), 1);
        assert_eq!(returning.len(), 2);

        let statement = parse_statement("insert or ignore into items (a) values (1)").unwrap();
        let Plan::Insert { conflict, .. } = lower_statement(&statement).unwrap() else {
            panic!("expected Insert");
        };
        assert_eq!(conflict, ConflictPolicy::Ignore);

        for (sql, needle) in [
            ("insert or fail into items (a) values (1)", "FAIL"),
            ("insert or rollback into items (a) values (1)", "ROLLBACK"),
        ] {
            let statement = parse_statement(sql).unwrap();
            match lower_statement(&statement) {
                Err(LowerError::Unsupported(message)) => assert!(
                    message.to_ascii_uppercase().contains(needle),
                    "{sql}: {message} should name {needle}"
                ),
                other => panic!("{sql}: expected a refusal naming {needle}, got {other:?}"),
            }
        }

        let statement =
            parse_statement("update or ignore items set a = 1 where a = ? returning *").unwrap();
        let Plan::Update { conflict, returning, predicate, .. } = lower_statement(&statement).unwrap()
        else {
            panic!("expected Update");
        };
        assert_eq!(conflict, ConflictPolicy::Ignore);
        assert_eq!(returning, vec![Expr::Wildcard]);
        assert!(predicate.is_some());

        let statement = parse_statement("delete from items where a = 1 returning a").unwrap();
        let Plan::Delete { returning, predicate, .. } = lower_statement(&statement).unwrap() else {
            panic!("expected Delete");
        };
        assert_eq!(returning.len(), 1);
        assert!(predicate.is_some());

        let statement = parse_statement("update items set a = 1 returning other.*").unwrap();
        match lower_statement(&statement) {
            Err(LowerError::Unsupported(message)) => {
                assert!(message.contains("RETURNING wildcard"), "{message}")
            }
            other => panic!("expected a refusal, got {other:?}"),
        }
    }

    #[test]
    fn lowers_fts_match_to_a_search_node() {
        let statement = parse_statement(
            "select rowid from appointments_fts where appointments_fts match 'needle' limit 5",
        )
        .unwrap();
        let plan = lower_statement(&statement).unwrap();
        let Plan::Limit { input, .. } = plan else {
            panic!("expected Limit, got {plan:?}");
        };
        let Plan::Project { input, .. } = *input else {
            panic!("expected Project");
        };
        let Plan::Search { input, kind, query } = *input else {
            panic!("expected Search, got {input:?}");
        };
        assert_eq!(kind, SearchKind::Fts);
        assert_eq!(query, "needle");
        assert!(
            matches!(*input, Plan::Scan { ref table, .. } if table == "appointments_fts")
        );

        let and_statement = parse_statement(
            r#"select id from chunk_fts where chunk_fts match '"new"' and id > 2"#,
        )
        .unwrap();
        let and_plan = lower_statement(&and_statement).unwrap();
        let Plan::Project { input, .. } = and_plan else {
            panic!("expected Project");
        };
        let Plan::Filter { input, predicate } = *input else {
            panic!("expected a Filter over the Search");
        };
        assert!(matches!(predicate, Expr::Binary { op: BinOp::Gt, .. }));
        assert!(matches!(*input, Plan::Search { .. }));

        let or_statement = parse_statement(
            "select id from chunk_fts where chunk_fts match 'new' or id = 1",
        )
        .unwrap();
        match lower_statement(&or_statement) {
            Err(LowerError::Unsupported(message)) => {
                assert!(message.contains("MATCH inside"), "{message}");
            }
            other => panic!("expected a MATCH refusal, got {other:?}"),
        }
    }

    #[test]
    fn lowers_fts5_ddl_optimize_and_join_match() {
        let mut catalog = Catalog::new();
        let create = parse_statement(
            "create virtual table probe_fts using fts5(body, tokenize='unicode61')",
        )
        .unwrap();
        apply_ddl(&mut catalog, &create).unwrap();
        let def = catalog.table("probe_fts").expect("fts5 table in catalog");
        assert_eq!(def.columns.len(), 1);
        assert_eq!(def.columns[0].name, "body");

        let optimize = parse_statement("insert into probe_fts (probe_fts) values ('optimize')").unwrap();
        let plan = lower_statement(&optimize).unwrap();
        assert!(
            matches!(plan, Plan::Values { ref columns, ref rows } if columns.is_empty() && rows.is_empty()),
            "optimize is accepted as a no-op plan: {plan:?}"
        );

        let join = parse_statement(
            "select n.uuid from notes_fts f join notes n on n.rowid = f.rowid where notes_fts match 'alpha' order by bm25(notes_fts) limit 5",
        )
        .unwrap();
        let plan = lower_statement(&join).unwrap();
        let Plan::Limit { input, .. } = plan else {
            panic!("expected Limit, got {plan:?}");
        };
        let Plan::Order { input, .. } = *input else {
            panic!("expected Order");
        };
        let Plan::Project { input, .. } = *input else {
            panic!("expected Project");
        };
        let Plan::Join { left, .. } = *input else {
            panic!("expected Join, got {input:?}");
        };
        assert!(
            matches!(*left, Plan::Search { ref query, .. } if query == "alpha"),
            "MATCH is pushed onto the FTS side of the join: {left:?}"
        );
    }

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
    fn lowers_negative_limit_as_unbounded_and_negative_offset_as_zero() {
        // Job 00001282: the EvaluationHistory.pm query ends in
        // `limit -1 offset ?`; SQLite reads a negative LIMIT as no upper
        // bound (Plan::Limit carries u64::MAX) and still applies OFFSET,
        // while a negative OFFSET is treated as zero.
        let statement = parse_statement(
            "select rowid from evaluation_history where app = 'testing' order by cast(timestamp as integer) desc limit -1 offset 5",
        )
        .unwrap();
        let plan = lower_statement(&statement).unwrap();
        let Plan::Limit { limit, offset, .. } = plan else {
            panic!("expected Limit, got {plan:?}");
        };
        assert_eq!(limit, u64::MAX);
        assert_eq!(offset, 5);

        let statement = parse_statement("select 1 limit -7 offset -3").unwrap();
        let plan = lower_statement(&statement).unwrap();
        let Plan::Limit { limit, offset, .. } = plan else {
            panic!("expected Limit, got {plan:?}");
        };
        assert_eq!(limit, u64::MAX);
        assert_eq!(offset, 0);

        let statement = parse_statement("select a from items limit +2").unwrap();
        let plan = lower_statement(&statement).unwrap();
        let Plan::Limit { limit, offset, .. } = plan else {
            panic!("expected Limit, got {plan:?}");
        };
        assert_eq!(limit, 2);
        assert_eq!(offset, 0);
    }

    #[test]
    fn lowers_variadic_max_and_min_as_scalar_functions() {
        // Job 00001293: SQLite's max(x, y)/min(x, y) with two or more
        // arguments are scalar functions (NULL when any argument is NULL);
        // only the one-argument form is the aggregate.
        let statement = parse_statement("select max(a, 0), min(a, b) from items").unwrap();
        let plan = lower_statement(&statement).unwrap();
        let Plan::Project { columns, .. } = plan else {
            panic!("expected Project, got {plan:?}");
        };
        assert!(matches!(
            &columns[0],
            Expr::Function { name, args, distinct: false } if name == "max" && args.len() == 2
        ));
        assert!(matches!(
            &columns[1],
            Expr::Function { name, args, distinct: false } if name == "min" && args.len() == 2
        ));

        let statement = parse_statement("select max(a), min(b) from items").unwrap();
        let plan = lower_statement(&statement).unwrap();
        let Plan::Project { columns, .. } = plan else {
            panic!("expected Project, got {plan:?}");
        };
        assert!(matches!(&columns[0], Expr::Aggregate { kind: AggKind::Max, .. }));
        assert!(matches!(&columns[1], Expr::Aggregate { kind: AggKind::Min, .. }));

        // The corpus shape from Run.pm: an UPDATE assignment with the
        // two-argument max() lowers instead of refusing the argument count.
        let statement = parse_statement(
            "update ai_spend_daily set tokens_cached = max(coalesce(tokens_cached, 0), cast(? as integer)) where day = ?",
        )
        .unwrap();
        let Plan::Update { assignments, .. } = lower_statement(&statement).unwrap() else {
            panic!("expected Update");
        };
        assert!(matches!(
            &assignments[0].1,
            Expr::Function { name, args, .. } if name == "max" && args.len() == 2
        ));
    }

    #[test]
    fn lowers_insert_select_and_default_values() {
        // job 00001295: INSERT ... SELECT lowers its query as a nested plan;
        // DEFAULT VALUES marks a single row of catalog defaults.
        let statement =
            parse_statement("insert into items (a, b) select a, b from other where a > 1")
                .unwrap();
        let Plan::Insert { source: crate::InsertSource::Select(plan), columns, .. } =
            lower_statement(&statement).unwrap()
        else {
            panic!("expected Insert with a SELECT source");
        };
        assert_eq!(columns, vec!["a".to_string(), "b".to_string()]);
        let Plan::Project { input, .. } = *plan else {
            panic!("expected a Project over the SELECT source");
        };
        assert!(matches!(*input, Plan::Filter { .. }));

        let statement = parse_statement("insert or ignore into items (a) select a from other")
            .unwrap();
        let Plan::Insert { source: crate::InsertSource::Select(_), conflict, .. } =
            lower_statement(&statement).unwrap()
        else {
            panic!("expected Insert with a SELECT source");
        };
        assert_eq!(conflict, ConflictPolicy::Ignore);

        let statement = parse_statement("insert into items default values").unwrap();
        let Plan::Insert { source: crate::InsertSource::DefaultValues, columns, .. } =
            lower_statement(&statement).unwrap()
        else {
            panic!("expected Insert with DEFAULT VALUES");
        };
        assert!(columns.is_empty());

        // Constant column defaults evaluate for DEFAULT VALUES; an expression
        // that needs the executor is left None rather than guessed.
        assert_eq!(lower_default_literal("0"), Some(Value::Int(0)));
        assert_eq!(
            lower_default_literal("'anon'"),
            Some(Value::Text("anon".to_string()))
        );
        assert_eq!(lower_default_literal("-3"), Some(Value::Int(-3)));
        assert_eq!(lower_default_literal("1 + 2"), None);
    }

    #[test]
    fn lowers_constant_select_expressions_onto_value_rows() {
        // job 00001284: a FROM-less SELECT of constant expressions lowers to
        // Plan::ValueRows; plain literals stay Plan::Values.
        let statement = parse_statement(
            "select date(cast(1754617143453 as integer) / 1000, 'unixepoch') as d",
        )
        .unwrap();
        let plan = lower_statement(&statement).unwrap();
        let Plan::ValueRows { columns, rows } = plan else {
            panic!("expected ValueRows, got {plan:?}");
        };
        assert_eq!(columns, vec!["d".to_string()]);
        assert_eq!(rows.len(), 1);
        assert!(matches!(
            &rows[0][0],
            Expr::Function { name, .. } if name == "date"
        ));

        let statement = parse_statement("select 2 + 3 as five, 'a' as txt").unwrap();
        let Plan::ValueRows { columns, rows } = lower_statement(&statement).unwrap() else {
            panic!("expected ValueRows");
        };
        assert_eq!(columns, vec!["five".to_string(), "txt".to_string()]);
        assert!(matches!(rows[0][0], Expr::Binary { .. }));
        assert_eq!(rows[0][1], Expr::Literal(Value::Text("a".to_string())));

        let statement = parse_statement("select 1 as one, 'a' as txt").unwrap();
        assert!(matches!(
            lower_statement(&statement).unwrap(),
            Plan::Values { .. }
        ));

        // A bound parameter is a constant expression too (SQLite allows select ?).
        let statement = parse_statement("select ? as p").unwrap();
        let Plan::ValueRows { rows, .. } = lower_statement(&statement).unwrap() else {
            panic!("expected ValueRows for a parameter select");
        };
        assert_eq!(rows[0][0], Expr::Param("?".to_string()));
    }

    #[test]
    fn lowers_window_row_number_and_count_over() {
        // job 00001286: OVER (PARTITION BY ... ORDER BY ...) lowers onto
        // Expr::Window for ROW_NUMBER() and COUNT(*); other window functions
        // are refused by name.
        let statement = parse_statement(
            "select app, row_number() over (partition by type order by timestamp desc) as rn from appointments",
        )
        .unwrap();
        let Plan::Project { columns, .. } = lower_statement(&statement).unwrap() else {
            panic!("expected Project");
        };
        let Expr::Window { name, star, partition_by, order_by } = &columns[1] else {
            panic!("expected Window, got {:?}", columns[1]);
        };
        assert_eq!(name, "row_number");
        assert!(!star);
        assert_eq!(partition_by.len(), 1);
        assert_eq!(order_by.len(), 1);
        assert!(order_by[0].desc);

        let statement =
            parse_statement("select app, count(*) over (partition by type) as c from appointments")
                .unwrap();
        let Plan::Project { columns, .. } = lower_statement(&statement).unwrap() else {
            panic!("expected Project");
        };
        assert!(matches!(
            &columns[1],
            Expr::Window { name, star: true, .. } if name == "count"
        ));

        let statement = parse_statement("select rank() over (order by timestamp) from appointments")
            .unwrap();
        match lower_statement(&statement) {
            Err(LowerError::Unsupported(message)) => {
                assert!(message.contains("window function rank OVER"), "{message}")
            }
            other => panic!("expected a refusal, got {other:?}"),
        }
    }

    #[test]
    fn lowers_literal_insert_update_and_delete() {
        let insert = parse_statement("insert into items (a, b) values (1, 'x'), (2, NULL)")
            .unwrap();
        let Plan::Insert { source: crate::InsertSource::Values(rows), .. } =
            lower_statement(&insert).unwrap()
        else {
            panic!("expected Insert with a VALUES source");
        };
        assert_eq!(
            rows,
            vec![
                vec![
                    Expr::Literal(Value::Int(1)),
                    Expr::Literal(Value::Text("x".to_string()))
                ],
                vec![Expr::Literal(Value::Int(2)), Expr::Literal(Value::Null)],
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
        assert_eq!(
            assignments,
            vec![("a".to_string(), Expr::Literal(Value::Int(2)))]
        );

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
    fn renames_and_drops_columns_with_dependent_metadata() {
        let mut catalog = Catalog::new();
        let create = parse_statement(
            "create table items (a integer primary key, b text unique, c integer check (c >= 0), d text generated always as (b || '!') stored)",
        )
        .unwrap();
        apply_ddl(&mut catalog, &create).unwrap();
        let index = parse_statement("create index items_b on items(b)").unwrap();
        apply_ddl(&mut catalog, &index).unwrap();
        let partial =
            parse_statement("create index items_c_partial on items(c) where c is not null")
                .unwrap();
        apply_ddl(&mut catalog, &partial).unwrap();

        let rename = parse_statement("alter table items rename column b to label").unwrap();
        apply_ddl(&mut catalog, &rename).unwrap();
        let columns: Vec<&str> = catalog
            .table("items")
            .unwrap()
            .columns
            .iter()
            .map(|column| column.name.as_str())
            .collect();
        assert_eq!(columns, vec!["a", "label", "c", "d"]);
        assert!(catalog.column_constraints("items", "b").is_none());
        assert!(catalog.column_constraints("items", "label").unwrap().unique);
        assert_eq!(
            catalog.column_constraints("items", "d").unwrap().generated.as_ref().unwrap().expr,
            "label || '!'"
        );
        assert_eq!(catalog.index("items_b").unwrap().columns, vec!["label"]);

        let rename_c = parse_statement("alter table items rename column c to amount").unwrap();
        apply_ddl(&mut catalog, &rename_c).unwrap();
        assert_eq!(
            catalog.column_constraints("items", "amount").unwrap().check.as_deref(),
            Some("amount >= 0")
        );
        let partial = catalog.index("items_c_partial").unwrap();
        assert_eq!(partial.columns, vec!["amount"]);
        assert_eq!(partial.predicate.as_deref(), Some("amount IS NOT NULL"));

        for sql in [
            "alter table items rename column missing to x",
            "alter table items rename column label to a",
        ] {
            let statement = parse_statement(sql).unwrap();
            assert!(
                matches!(apply_ddl(&mut catalog, &statement), Err(LowerError::Unsupported(_))),
                "{sql} should be refused"
            );
        }

        for sql in [
            "alter table items drop column a",
            "alter table items drop column label",
            "alter table items drop column amount",
        ] {
            let statement = parse_statement(sql).unwrap();
            assert!(
                matches!(apply_ddl(&mut catalog, &statement), Err(LowerError::Unsupported(_))),
                "{sql} should be refused"
            );
        }
        let drop_generated = parse_statement("alter table items drop column d").unwrap();
        apply_ddl(&mut catalog, &drop_generated).unwrap();
        assert!(catalog.column_constraints("items", "d").is_none());
        let columns: Vec<&str> = catalog
            .table("items")
            .unwrap()
            .columns
            .iter()
            .map(|column| column.name.as_str())
            .collect();
        assert_eq!(columns, vec!["a", "label", "amount"]);

        let mut single = Catalog::new();
        let create = parse_statement("create table single (only integer)").unwrap();
        apply_ddl(&mut single, &create).unwrap();
        let drop_only = parse_statement("alter table single drop column only").unwrap();
        assert!(matches!(
            apply_ddl(&mut single, &drop_only),
            Err(LowerError::Unsupported(_))
        ));

        let mut deps = Catalog::new();
        let create = parse_statement(
            "create table deps (a integer, b integer check (a > 0), c integer, g text generated always as (c || 'x') stored)",
        )
        .unwrap();
        apply_ddl(&mut deps, &create).unwrap();
        for sql in [
            "alter table deps drop column a",
            "alter table deps drop column c",
        ] {
            let statement = parse_statement(sql).unwrap();
            assert!(
                matches!(apply_ddl(&mut deps, &statement), Err(LowerError::Unsupported(_))),
                "{sql} should be refused"
            );
        }
    }

    #[test]
    fn records_index_collate_and_desc_metadata() {
        let mut catalog = Catalog::new();
        let create = parse_statement("create table items (a integer, b text)").unwrap();
        apply_ddl(&mut catalog, &create).unwrap();
        let index = parse_statement(
            "create unique index items_b_desc on items (b collate nocase desc, a asc)",
        )
        .unwrap();
        apply_ddl(&mut catalog, &index).unwrap();
        let idx = catalog.index("items_b_desc").unwrap();
        assert_eq!(idx.columns, vec!["b", "a"]);
        assert_eq!(idx.descending, vec![true, false]);
        assert_eq!(idx.collations, vec![Some("nocase".to_string()), None]);
        assert_eq!(idx.kind, IndexKind::Unique);
    }

    #[test]
    fn lowers_ddl_options_and_column_and_table_constraints() {
        let mut catalog = Catalog::new();
        let statement = parse_statement(
            "create table items (a integer primary key autoincrement, b text not null unique collate nocase default 'x' check (length(b) > 0) references other(a) on delete cascade, c text generated always as (b || '!') stored)",
        )
        .unwrap();
        apply_ddl(&mut catalog, &statement).unwrap();
        let a = catalog.column_constraints("items", "a").unwrap();
        assert!(a.primary_key && a.autoincrement);
        let b = catalog.column_constraints("items", "b").unwrap();
        assert!(b.unique);
        assert_eq!(b.default.as_deref(), Some("'x'"));
        assert_eq!(b.collate.as_deref(), Some("nocase"));
        assert_eq!(b.check.as_deref(), Some("length(b) > 0"));
        let reference = b.references.as_ref().unwrap();
        assert_eq!(reference.table, "other");
        assert_eq!(reference.columns, vec!["a"]);
        assert_eq!(reference.on_delete.as_deref(), Some("CASCADE"));
        let c = catalog.column_constraints("items", "c").unwrap();
        assert_eq!(c.generated.as_ref().unwrap().expr, "b || '!'");
        assert!(c.generated.as_ref().unwrap().stored);
        assert!(!catalog.table("items").unwrap().columns[1].nullable);

        let mut table_level = Catalog::new();
        let statement = parse_statement(
            "create table pairs (a integer, b text, c integer, primary key (a, b collate nocase desc), unique (b), check (c >= 0), foreign key (a, c) references other (x, y) on update set null, constraint named_chk check (a <> c))",
        )
        .unwrap();
        apply_ddl(&mut table_level, &statement).unwrap();
        assert_eq!(table_level.table_constraints("pairs").len(), 5);
        assert!(matches!(
            &table_level.table_constraints("pairs")[0],
            TableConstraintDef::PrimaryKey(keys)
                if keys.len() == 2 && keys[1].collate.as_deref() == Some("nocase") && keys[1].descending
        ));
        assert!(matches!(
            &table_level.table_constraints("pairs")[3],
            TableConstraintDef::ForeignKey { columns, references }
                if columns == &vec!["a".to_string(), "c".to_string()]
                    && references.on_update.as_deref() == Some("SET NULL")
        ));
        assert!(matches!(
            &table_level.table_constraints("pairs")[4],
            TableConstraintDef::Named { name, .. } if name == "named_chk"
        ));

        let mut options = Catalog::new();
        let statement = parse_statement(
            "create temp table scratch (id integer primary key, body text) without rowid, strict",
        )
        .unwrap();
        apply_ddl(&mut options, &statement).unwrap();
        let stored = options.table_options("scratch");
        assert!(stored.temporary && stored.without_rowid && stored.strict);
        assert!(!options.table("scratch").unwrap().columns[0].nullable);

        let statement = parse_statement("create table kv (k text primary key, v any) strict").unwrap();
        apply_ddl(&mut options, &statement).unwrap();
        assert!(options.table_options("kv").strict);
    }

    #[test]
    fn ddl_refuses_invalid_constraint_shapes_like_sqlite() {
        let mut catalog = Catalog::new();
        for sql in [
            "create table bad (a varchar(20)) strict",
            "create table bad (a varchar(20) primary key) without rowid, strict",
            "create table bad (a integer, b integer, primary key (a), primary key (b))",
            "create table bad (a integer primary key, primary key (a))",
            "create table bad (a text primary key autoincrement)",
            "create table bad (a integer, primary key (missing))",
        ] {
            let statement = parse_statement(sql).unwrap();
            assert!(
                matches!(apply_ddl(&mut catalog, &statement), Err(LowerError::Unsupported(_))),
                "{sql} should be refused"
            );
        }
        let create = parse_statement("create table items (a integer)").unwrap();
        apply_ddl(&mut catalog, &create).unwrap();
        for sql in [
            "alter table items add column b integer primary key",
            "alter table items add column b integer unique",
            "alter table items add column b integer not null",
        ] {
            let statement = parse_statement(sql).unwrap();
            assert!(
                matches!(apply_ddl(&mut catalog, &statement), Err(LowerError::Unsupported(_))),
                "{sql} should be refused"
            );
        }
        let ok = parse_statement("alter table items add column b integer not null default 1").unwrap();
        apply_ddl(&mut catalog, &ok).unwrap();
        assert_eq!(
            catalog.column_constraints("items", "b").unwrap().default.as_deref(),
            Some("1")
        );
    }

    #[test]
    fn lowers_subqueries_compounds_row_values_and_parameters() {
        let exists = parse_statement("select * from items where exists (select 1 from items)").unwrap();
        let plan = lower_statement(&exists).unwrap();
        let Plan::Filter { predicate, .. } = plan else {
            panic!("expected Filter, got {plan:?}");
        };
        assert!(matches!(predicate, Expr::Exists { .. }));

        let scalar = parse_statement("select (select max(a) from items) from items").unwrap();
        let plan = lower_statement(&scalar).unwrap();
        let Plan::Project { columns, .. } = plan else {
            panic!("expected Project, got {plan:?}");
        };
        assert!(matches!(columns[0], Expr::ScalarSubquery(_)));

        let in_subquery =
            parse_statement("select * from items where a in (select a from items)").unwrap();
        let plan = lower_statement(&in_subquery).unwrap();
        let Plan::Filter { predicate, .. } = plan else {
            panic!("expected Filter, got {plan:?}");
        };
        assert!(matches!(predicate, Expr::InSubquery { negated: false, .. }));

        let union = parse_statement("select a from items union all select b from items").unwrap();
        let plan = lower_statement(&union).unwrap();
        assert!(matches!(
            plan,
            Plan::Compound {
                op: CompoundOp::UnionAll,
                ..
            }
        ));

        let row_values =
            parse_statement("select * from items where (a, b) in ((1, 2), (3, 4))").unwrap();
        let plan = lower_statement(&row_values).unwrap();
        let Plan::Filter { predicate, .. } = plan else {
            panic!("expected Filter, got {plan:?}");
        };
        assert!(matches!(
            predicate,
            Expr::Binary {
                op: BinOp::Or,
                ..
            }
        ));
        assert!(matches!(
            predicate,
            Expr::Binary { ref left, .. }
                if matches!(&**left, Expr::Binary { op: BinOp::And, .. })
        ));

        let parameter = parse_statement("select * from items where a = ? and b = :name").unwrap();
        let plan = lower_statement(&parameter).unwrap();
        let Plan::Filter { predicate, .. } = plan else {
            panic!("expected Filter, got {plan:?}");
        };
        let mut params = Vec::new();
        fn collect(expr: &Expr, out: &mut Vec<String>) {
            match expr {
                Expr::Param(name) => out.push(name.clone()),
                Expr::Binary { left, right, .. } => {
                    collect(left, out);
                    collect(right, out);
                }
                Expr::Unary { expr, .. } => collect(expr, out),
                _ => {}
            }
        }
        collect(&predicate, &mut params);
        assert_eq!(params, vec!["?".to_string(), ":name".to_string()]);
    }

    #[test]
    fn lowers_in_table_as_subquery() {
        let scalar = parse_statement("select * from users where id in people").unwrap();
        let plan = lower_statement(&scalar).unwrap();
        let Plan::Filter { predicate, .. } = plan else {
            panic!("expected Filter, got {plan:?}");
        };
        let Expr::InSubquery {
            expr,
            plan,
            negated,
        } = predicate
        else {
            panic!("expected InSubquery, got {predicate:?}");
        };
        assert_eq!(*expr, Expr::Column("id".to_string()));
        assert!(!negated);
        assert_eq!(
            *plan,
            Plan::Scan {
                table: "people".to_string(),
                columns: Vec::new(),
            }
        );

        let row = parse_statement("select * from users where (a, b) not in people").unwrap();
        let plan = lower_statement(&row).unwrap();
        let Plan::Filter { predicate, .. } = plan else {
            panic!("expected Filter, got {plan:?}");
        };
        let Expr::RowInSubquery {
            exprs,
            plan,
            negated,
        } = predicate
        else {
            panic!("expected RowInSubquery, got {predicate:?}");
        };
        assert_eq!(
            exprs,
            vec![
                Expr::Column("a".to_string()),
                Expr::Column("b".to_string()),
            ]
        );
        assert!(negated);
        assert_eq!(
            *plan,
            Plan::Scan {
                table: "people".to_string(),
                columns: Vec::new(),
            }
        );
    }

    #[test]
    fn unsupported_shapes_are_errors() {
        let statement = parse_statement(
            "select a from items right join users on items.id = users.id",
        )
        .unwrap();
        assert!(lower_statement(&statement).is_err());
    }

    #[test]
    fn comma_from_lowers_to_cross_join_and_json_each_lateral_source() {
        let statement = parse_statement("select a.id, b.name from items a, users b").unwrap();
        let plan = lower_statement(&statement).unwrap();
        let Plan::Project { columns, input } = plan else {
            panic!("expected Project, got {plan:?}");
        };
        assert_eq!(
            columns,
            vec![
                Expr::Column("items.id".to_string()),
                Expr::Column("users.name".to_string()),
            ]
        );
        let Plan::Join { kind, .. } = *input else {
            panic!("expected Join, got {input:?}");
        };
        assert_eq!(kind, JoinKind::Cross);

        let statement =
            parse_statement("select a.id, j.value from items a, json_each(a.measures) j").unwrap();
        let plan = lower_statement(&statement).unwrap();
        let Plan::Project { columns, input } = plan else {
            panic!("expected Project, got {plan:?}");
        };
        assert_eq!(
            columns,
            vec![
                Expr::Column("items.id".to_string()),
                Expr::Column("j.value".to_string()),
            ]
        );
        let Plan::JsonEach {
            input,
            value,
            path,
            alias,
        } = *input
        else {
            panic!("expected JsonEach, got {input:?}");
        };
        assert_eq!(alias, "j");
        assert_eq!(value, Expr::Column("items.measures".to_string()));
        assert!(path.is_none());
        assert!(matches!(*input, Plan::Scan { .. }));
    }

    #[test]
    fn pushes_base_row_conjuncts_below_json_each() {
        // Job 00001250: the base-row guard must run once per input row, not
        // once per emitted json_each element.
        let statement = parse_statement(
            "select count(*) as n from items a, json_each(a.measures) j where a.measures is not null and json_valid(a.measures) and json_extract(j.value, '$.steps') is not null",
        )
        .unwrap();
        let plan = lower_statement(&statement).unwrap();
        let debug = format!("{plan:?}");
        let json_at = debug.find("JsonEach {").expect("json_each plan node");
        assert!(
            debug[json_at..].starts_with("JsonEach { input: Filter { input: Scan {"),
            "the JsonEach input should be the base-row Filter over the scan: {debug}"
        );
        let after = &debug[json_at..];
        let pred_at = after.find("predicate:").expect("pushed predicate");
        let pred_end = after.find("value:").unwrap_or(after.len());
        let inner_pred = &after[pred_at..pred_end];
        assert!(
            inner_pred.contains("measures") && inner_pred.contains("json_valid"),
            "the base-row conjuncts belong below the JsonEach expansion: {debug}"
        );
        assert!(
            !inner_pred.contains("j.value"),
            "an element (j) predicate must stay above the expansion: {debug}"
        );
        // The Filter above the JsonEach keeps only the element predicate.
        let outer_pred_at = debug.rfind("predicate:").expect("outer predicate");
        let outer_pred = &debug[outer_pred_at..];
        assert!(
            outer_pred.contains("j.value"),
            "the element predicate stays above the JsonEach: {debug}"
        );
        assert!(
            !outer_pred.contains("json_valid"),
            "the base-row guard moved below the JsonEach: {debug}"
        );
    }

    #[test]
    fn mixed_wildcard_result_columns_lower_in_place() {
        let statement = parse_statement("select rowid as _rowid, * from guide_turn").unwrap();
        let plan = lower_statement(&statement).unwrap();
        let Plan::Project { columns, .. } = plan else {
            panic!("expected Project, got {plan:?}");
        };
        assert_eq!(
            columns,
            vec![Expr::Column("rowid".to_string()), Expr::Wildcard]
        );

        // A lone wildcard keeps the plain scan layout with no projection.
        for sql in ["select * from guide_turn", "select g.* from guide_turn g"] {
            let statement = parse_statement(sql).unwrap();
            let plan = lower_statement(&statement).unwrap();
            assert!(
                matches!(plan, Plan::Scan { .. }),
                "{sql} keeps the scan layout, got {plan:?}"
            );
        }

        // A wildcard beside aggregate/grouped result columns stays refused.
        let aggregate = parse_statement("select sum(id), * from guide_turn").unwrap();
        let error = lower_statement(&aggregate).unwrap_err();
        assert!(
            format!("{error}").contains("wildcard with GROUP BY/aggregate"),
            "unexpected error: {error}"
        );
    }

    #[test]
    fn lowers_inner_and_left_joins_with_qualified_columns() {
        let statement = parse_statement(
            "select u.name, o.total from users u join orders o on u.id = o.user_id and o.total >= 30",
        )
        .unwrap();
        let plan = lower_statement(&statement).unwrap();
        let Plan::Project { columns, input } = plan else {
            panic!("expected Project, got {plan:?}");
        };
        assert_eq!(
            columns,
            vec![
                Expr::Column("users.name".to_string()),
                Expr::Column("orders.total".to_string()),
            ]
        );
        let Plan::Join {
            left,
            right,
            kind,
            on,
        } = *input
        else {
            panic!("expected Join");
        };
        assert_eq!(kind, JoinKind::Inner);
        assert!(matches!(on, Expr::Binary { op: BinOp::And, .. }));
        assert!(matches!(*left, Plan::Scan { .. }));
        assert!(matches!(*right, Plan::Scan { .. }));

        let left_join = parse_statement(
            "select v.uuid, p.name from face_profile v left join people p on p.uuid = v.person_uuid",
        )
        .unwrap();
        let plan = lower_statement(&left_join).unwrap();
        let Plan::Project { columns, input } = plan else {
            panic!("expected Project, got {plan:?}");
        };
        assert_eq!(
            columns,
            vec![
                Expr::Column("face_profile.uuid".to_string()),
                Expr::Column("people.name".to_string()),
            ]
        );
        assert!(matches!(*input, Plan::Join { kind: JoinKind::Left, .. }));
    }

    #[test]
    fn self_join_repetitions_get_distinct_qualifiers() {
        let statement = parse_statement(
            "select a.app, b.app from appointments a join appointments b on a.app = b.app",
        )
        .unwrap();
        let plan = lower_statement(&statement).unwrap();
        let Plan::Project { columns, input } = plan else {
            panic!("expected Project, got {plan:?}");
        };
        assert_eq!(
            columns,
            vec![
                Expr::Column("appointments.app".to_string()),
                Expr::Column("appointments#2.app".to_string()),
            ]
        );
        let Plan::Join { on, .. } = *input else {
            panic!("expected Join");
        };
        assert_eq!(
            on,
            Expr::Binary {
                op: BinOp::Eq,
                left: Box::new(Expr::Column("appointments.app".to_string())),
                right: Box::new(Expr::Column("appointments#2.app".to_string())),
            }
        );
    }

    #[test]
    fn lowers_group_by_having_and_aggregate_functions() {
        let statement = parse_statement(
            "select city, count(*), sum(age) from users group by city having count(*) > 1 order by count(*) desc",
        )
        .unwrap();
        let plan = lower_statement(&statement).unwrap();
        let Plan::Order { keys, input } = plan else {
            panic!("expected Order, got {plan:?}");
        };
        let count_star = Expr::Aggregate {
            kind: AggKind::Count,
            expr: Box::new(Expr::Literal(Value::Int(1))),
        };
        assert_eq!(keys[0].expr, count_star);
        assert!(keys[0].desc);
        let Plan::Project { columns, input } = *input else {
            panic!("expected Project");
        };
        assert_eq!(columns[0], Expr::Column("city".to_string()));
        assert_eq!(columns[1], count_star);
        assert_eq!(
            columns[2],
            Expr::Aggregate {
                kind: AggKind::Sum,
                expr: Box::new(Expr::Column("age".to_string())),
            }
        );
        let Plan::Filter { predicate, input } = *input else {
            panic!("expected HAVING Filter");
        };
        assert_eq!(
            predicate,
            Expr::Binary {
                op: BinOp::Gt,
                left: Box::new(count_star),
                right: Box::new(Expr::Literal(Value::Int(1))),
            }
        );
        let Plan::Aggregate {
            group_by, aggs, ..
        } = *input
        else {
            panic!("expected Aggregate");
        };
        assert_eq!(group_by, vec![Expr::Column("city".to_string())]);
        assert_eq!(aggs.len(), 2);
    }

    #[test]
    fn group_by_and_order_by_aliases_substitute_select_expressions() {
        let statement = parse_statement(
            "select city as c, count(*) as n from users group by c order by n desc",
        )
        .unwrap();
        let plan = lower_statement(&statement).unwrap();
        let Plan::Order { keys, input } = plan else {
            panic!("expected Order, got {plan:?}");
        };
        assert_eq!(
            keys[0].expr,
            Expr::Aggregate {
                kind: AggKind::Count,
                expr: Box::new(Expr::Literal(Value::Int(1))),
            }
        );
        let Plan::Project { input, .. } = *input else {
            panic!("expected Project");
        };
        assert!(matches!(
            *input,
            Plan::Aggregate { ref group_by, .. }
                if group_by == &vec![Expr::Column("city".to_string())]
        ));
    }

    #[test]
    fn refuses_unsupported_join_and_aggregate_forms() {
        for sql in [
            "select u.name from users u right join orders o on u.id = o.user_id",
            "select u.name from users u full join orders o on u.id = o.user_id",
            "select u.name from users u join orders o using (id)",
            "select sum(distinct age) from users",
            "select sum(*) from users",
            "select city from users group by count(*)",
            "select u.name from users u join orders o",
        ] {
            let statement = parse_statement(sql).unwrap();
            assert!(
                matches!(lower_statement(&statement), Err(LowerError::Unsupported(_))),
                "{sql} should be refused"
            );
        }
    }

    #[test]
    fn lowers_with_cte_and_pragma_shapes() {
        let statement =
            parse_statement("with x(n, a) as (select name, age from users) select n from x").unwrap();
        let plan = lower_statement(&statement).unwrap();
        let Plan::With { ctes, body } = plan else {
            panic!("expected With, got {plan:?}");
        };
        assert_eq!(ctes.len(), 1);
        assert_eq!(ctes[0].0, "x");
        assert_eq!(ctes[0].1, Some(vec!["n".to_string(), "a".to_string()]));
        assert!(matches!(*body, Plan::Project { .. }));

        let recursive = parse_statement(
            "with recursive x as (select name from users) select name from x",
        )
        .unwrap();
        assert!(matches!(
            lower_statement(&recursive),
            Err(LowerError::Unsupported(_))
        ));

        let pragma = parse_statement("pragma table_info(users)").unwrap();
        assert_eq!(
            lower_statement(&pragma).unwrap(),
            Plan::Pragma {
                name: "table_info".to_string(),
                args: vec![Expr::Literal(Value::Text("users".to_string()))],
            }
        );
        let unsupported = parse_statement("pragma journal_mode = wal").unwrap();
        assert!(matches!(
            lower_statement(&unsupported),
            Err(LowerError::Unsupported(_))
        ));
    }

    #[test]
    fn refuses_maintenance_pragmas_naming_the_tooling() {
        for (sql, replacement) in [
            ("pragma integrity_check", "jawnql store check"),
            ("pragma quick_check", "jawnql store check --quick"),
            ("pragma optimize", "jawnql store compact"),
            ("pragma foreign_keys", "connection policy"),
            ("pragma journal_mode", "connection policy"),
            ("pragma journal_mode = wal", "connection policy"),
        ] {
            let statement = parse_statement(sql).unwrap();
            let Err(LowerError::Unsupported(message)) = lower_statement(&statement) else {
                panic!("{sql} did not refuse with an unsupported lowering");
            };
            assert!(message.contains(replacement), "{sql}: {message}");
        }
        assert_eq!(
            maintenance_pragma_tooling("integrity_check"),
            Some("`jawnql store check` (or `jawnql doctor`)")
        );
        assert_eq!(maintenance_pragma_tooling("not_a_pragma"), None);
    }

    #[test]
    fn lowers_compound_trailing_order_and_limit_on_the_compound_result() {
        // job 00001331: ORDER BY / LIMIT after the last branch belong to the
        // whole compound result, not to that branch.
        let statement = parse_statement(
            "select app from appointments union all select app from settings order by app limit 6",
        )
        .unwrap();
        let plan = lower_statement(&statement).unwrap();
        let Plan::Limit {
            input,
            limit,
            offset,
        } = plan
        else {
            panic!("expected Limit over the compound, got {plan:?}");
        };
        assert_eq!((limit, offset), (6, 0));
        let Plan::Order { keys, input } = *input else {
            panic!("expected Order over the compound, got {input:?}");
        };
        assert_eq!(keys[0].expr, Expr::Column("app".to_string()));
        let Plan::Compound { op, right, .. } = *input else {
            panic!("expected Compound, got {input:?}");
        };
        assert_eq!(op, CompoundOp::UnionAll);
        assert!(
            !matches!(*right, Plan::Limit { .. }),
            "the trailing LIMIT must not stay on the last branch"
        );

        // A 1-based ordinal names a result column of the first branch.
        let ordinal =
            parse_statement("select 2 as n union all select 1 order by 1 limit 1").unwrap();
        let plan = lower_statement(&ordinal).unwrap();
        let Plan::Limit { input, limit, .. } = plan else {
            panic!("expected Limit, got {plan:?}");
        };
        assert_eq!(limit, 1);
        let Plan::Order { keys, input } = *input else {
            panic!("expected Order, got {input:?}");
        };
        assert_eq!(keys[0].expr, Expr::Column("n".to_string()));
        assert!(matches!(*input, Plan::Compound { .. }));

        // A term that names no result column is refused like SQLite.
        let bad = parse_statement(
            "select app from appointments union all select app from settings order by lower(app)",
        )
        .unwrap();
        let err = lower_statement(&bad).unwrap_err();
        assert!(
            matches!(&err, LowerError::Unsupported(message) if message.contains("does not match any column")),
            "unexpected error: {err:?}"
        );

        // A named computed result column is a recorded limitation for now.
        let computed = parse_statement(
            "select a + b as total from items union all select a from items order by total",
        )
        .unwrap();
        let err = lower_statement(&computed).unwrap_err();
        assert!(
            matches!(&err, LowerError::Unsupported(message) if message.contains("computed result column")),
            "unexpected error: {err:?}"
        );

        // A constant compound resolves a result alias through its column name.
        let aliased = parse_statement("select 1 as x union all select 2 order by x").unwrap();
        let plan = lower_statement(&aliased).unwrap();
        let Plan::Order { keys, input } = plan else {
            panic!("expected Order, got {plan:?}");
        };
        assert_eq!(keys[0].expr, Expr::Column("x".to_string()));
        assert!(matches!(*input, Plan::Compound { .. }));
    }

    #[test]
    fn refuses_create_and_drop_trigger_by_design() {
        // The house schema carries no triggers (job 00000705 removed the six
        // legacy FTS triggers): native FTS index maintenance and the change
        // feed replace them, so trigger DDL is refused with a message that
        // says why (job 00001340).
        let create = parse_statement(
            "create trigger usability_trig after insert on settings begin select 1; end",
        )
        .unwrap_err();
        assert!(
            create.message.contains("CREATE TRIGGER") && create.message.contains("native FTS"),
            "unexpected error: {create:?}"
        );
        let mut catalog = Catalog::new();
        let drop = parse_statement("drop trigger if exists usability_trig").unwrap();
        let err = apply_ddl(&mut catalog, &drop).unwrap_err();
        assert!(
            matches!(&err, LowerError::Unsupported(message) if message.contains("DROP TRIGGER") && message.contains("refused by design")),
            "unexpected error: {err:?}"
        );
    }
}
