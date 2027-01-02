//! Compile the planner's typed logical IR into the executor's row plan.
//!
//! The SQL front-end lowers statements into [`jawnql_planner::Plan`] with
//! columns named by string and `jawnql_types::Value` literals; the executor
//! runs a column-indexed [`Plan`] over [`Value`] rows. This module is the
//! boundary: it resolves column names against the planner catalog, converts
//! literals to SQLite storage classes and turns planner nodes into executor
//! nodes, refusing every unsupported node or expression explicitly rather
//! than dropping a clause or its NULL semantics.
//!
//! Join and aggregate plans compile here too:
//!
//! * `Join` qualifies each side's columns with its source table (`table.col`,
//!   or `table#2.col` for a self-join repetition), compiles the ON predicate
//!   over the concatenated row and picks the equality hash join when the ON is
//!   a simple cross-side equality, otherwise the nested-loop join.
//! * `Aggregate` compiles each GROUP BY expression and aggregate argument as a
//!   typed executor expression (`Plan::AggregateRows`), records them as
//!   computed bindings so GROUP BY/HAVING/SELECT/ORDER expressions above the
//!   node resolve to the aggregate output columns, and leaves HAVING as a
//!   Filter over that output layout. DISTINCT aggregates and `total`/
//!   `group_concat` stay explicitly refused.

use std::cell::Cell;
use std::collections::BTreeMap;
use std::rc::Rc;

use jawnql_functions::Value;
use jawnql_planner::catalog::Catalog;
use jawnql_planner::{
    AggKind, BinOp as PlanBinOp, CompoundOp as PlanCompoundOp, Expr as PlanExpr,
    JoinKind as PlanJoinKind, OrderKey as PlanOrderKey, Plan as PlanNode, SearchKind as PlanSearchKind,
    TableConstraintDef, UnOp as PlanUnOp,
};
use jawnql_types::Value as PlanValue;

use crate::{AggArg, BinOp, CompoundOp, ExecError, Expr, JoinType, Plan};

/// A compiled plan together with its output column names by position
/// (`None` for a projected expression that has no column name).
#[derive(Debug, Clone, PartialEq)]
pub struct CompiledPlan {
    pub plan: Plan,
    pub columns: Vec<Option<String>>,
}

/// Compile one planner plan for execution against tables named by [`PlanNode::Scan`].
pub fn compile_plan(plan: &PlanNode, catalog: &Catalog) -> Result<CompiledPlan, ExecError> {
    let ctx = CompileCtx {
        catalog,
        ctes: BTreeMap::new(),
        views: Vec::new(),
        allow_rowid: plan_uses_rowid(plan),
        fts_aux: plan_uses_fts_aux(plan),
        param_count: Rc::new(Cell::new(0)),
        outer_columns: None,
    };
    let mut compiled = compile_node(plan, &ctx)?;
    if (ctx.allow_rowid || ctx.fts_aux) && !matches!(plan, PlanNode::Project { .. }) {
        compiled = trim_rowid(compiled);
    }
    Ok(compiled.into_public())
}

#[derive(Clone)]
struct CteBinding {
    plan: Plan,
    columns: Vec<Option<String>>,
}

/// Compile-time scope: the catalog plus the CTE/view names in scope and the
/// implicit rowid allowance for this query.
#[derive(Clone)]
struct CompileCtx<'a> {
    catalog: &'a Catalog,
    ctes: BTreeMap<String, CteBinding>,
    views: Vec<String>,
    allow_rowid: bool,
    /// Whether the query uses FTS5 auxiliary functions (`bm25`, `snippet`,
    /// `highlight`), which need the hidden rank/rowid search columns.
    fts_aux: bool,
    param_count: Rc<Cell<usize>>,
    outer_columns: Option<Vec<Option<String>>>,
}

/// Internal compilation result: the executor plan plus the scope its output
/// rows expose (column names, precomputed aggregate/group expressions, and
/// whether column names carry a join qualifier).
struct CompiledNode {
    plan: Plan,
    columns: Vec<Option<String>>,
    computed: Vec<(PlanExpr, usize)>,
    qualified: bool,
}

impl CompiledNode {
    fn scope(&self) -> Scope<'_> {
        Scope {
            columns: &self.columns,
            computed: &self.computed,
        }
    }

    fn into_public(self) -> CompiledPlan {
        CompiledPlan {
            plan: self.plan,
            columns: self.columns,
        }
    }
}

/// What a node's output row layout offers to expressions above it.
struct Scope<'a> {
    columns: &'a [Option<String>],
    /// Group and aggregate expressions computed by an Aggregate node, with
    /// the output column index that holds their value.
    computed: &'a [(PlanExpr, usize)],
}

/// Compile a Project that contains window function columns (job 00001286):
/// the input becomes a `Plan::Window` that appends one hidden column per
/// window function, the Project expressions reference those columns, and the
/// window expressions are recorded as computed bindings so an ORDER BY alias
/// resolves to the window output column.
fn compile_window_project(
    input: &PlanNode,
    columns: &[PlanExpr],
    ctx: &CompileCtx,
) -> Result<CompiledNode, ExecError> {
    let inner = compile_node(input, ctx)?;
    let inner_columns = inner.columns.clone();
    let inner_computed = inner.computed.clone();
    let mut windows: Vec<crate::WindowFunction> = Vec::new();
    let mut rewritten: Vec<PlanExpr> = Vec::with_capacity(columns.len());
    let mut layout = inner_columns.clone();
    for col in columns {
        if let PlanExpr::Window {
            name,
            star,
            partition_by,
            order_by,
        } = col
        {
            let kind = match (name.to_ascii_lowercase().as_str(), *star) {
                ("row_number", false) => crate::WindowKind::RowNumber,
                ("count", true) => crate::WindowKind::CountStar,
                _ => {
                    return Err(ExecError::UnsupportedPlan(format!(
                        "window function {name} OVER"
                    )))
                }
            };
            let scope = Scope {
                columns: &inner_columns,
                computed: &inner_computed,
            };
            let part = partition_by
                .iter()
                .map(|expr| compile_expr_in(expr, &scope, ctx))
                .collect::<Result<Vec<_>, _>>()?;
            let order = order_by
                .iter()
                .map(|key| Ok((compile_expr_in(&key.expr, &scope, ctx)?, key.desc)))
                .collect::<Result<Vec<_>, ExecError>>()?;
            windows.push(crate::WindowFunction {
                kind,
                partition_by: part,
                order_by: order,
            });
            let hidden = format!("\0window{}", windows.len() - 1);
            layout.push(Some(hidden.clone()));
            rewritten.push(PlanExpr::Column(hidden));
        } else {
            rewritten.push(col.clone());
        }
    }
    let window_node = CompiledNode {
        plan: Plan::Window {
            input: Box::new(inner.plan),
            windows,
        },
        columns: layout,
        computed: inner_computed,
        qualified: false,
    };
    let (exprs, names) = compile_project_columns(&rewritten, &window_node, ctx)?;
    let computed: Vec<(PlanExpr, usize)> = columns
        .iter()
        .enumerate()
        .filter(|(_, col)| matches!(col, PlanExpr::Window { .. }))
        .map(|(idx, col)| (col.clone(), idx))
        .collect();
    Ok(CompiledNode {
        plan: Plan::Project {
            input: Box::new(window_node.plan),
            exprs,
        },
        columns: names,
        computed,
        qualified: false,
    })
}

/// Compile a Project's result expressions and output column names, expanding a
/// `*` placeholder in place to the declared columns of the input layout
/// (SQLite expands `*` at its position in the SELECT list). Hidden layout
/// columns (the implicit rowid and FTS auxiliary columns, named with a leading
/// `\0`) are never part of `*`.
fn compile_project_columns(
    columns: &[PlanExpr],
    inner: &CompiledNode,
    ctx: &CompileCtx,
) -> Result<(Vec<Expr>, Vec<Option<String>>), ExecError> {
    let mut exprs = Vec::with_capacity(columns.len());
    let mut names = Vec::with_capacity(columns.len());
    let scope = inner.scope();
    for expr in columns {
        if matches!(expr, PlanExpr::Wildcard) {
            for (idx, column) in inner.columns.iter().enumerate() {
                if column.as_deref().is_some_and(|name| name.contains('\0')) {
                    continue;
                }
                exprs.push(Expr::Column(idx));
                names.push(column.clone());
            }
            continue;
        }
        exprs.push(compile_expr_in(expr, &scope, ctx)?);
        names.push(output_name(expr));
    }
    Ok((exprs, names))
}

fn compile_node(plan: &PlanNode, ctx: &CompileCtx) -> Result<CompiledNode, ExecError> {
    match plan {
        PlanNode::Scan { table, columns } => compile_scan(table, columns, ctx),
        PlanNode::Search { input, kind, query } => compile_search(input, kind, query, ctx),
        PlanNode::Compound { op, left, right } => compile_compound(*op, left, right, ctx),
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
            ctx.catalog,
        ),
        PlanNode::Filter { input, predicate } => {
            let inner = compile_node(input, ctx)?;
            let predicate = compile_expr_in(predicate, &inner.scope(), ctx)?;
            Ok(CompiledNode {
                plan: Plan::Filter {
                    input: Box::new(inner.plan),
                    predicate,
                },
                columns: inner.columns,
                computed: inner.computed,
                qualified: inner.qualified,
            })
        }
        PlanNode::Project { input, columns }
            if columns.iter().any(|expr| matches!(expr, PlanExpr::Window { .. })) =>
        {
            compile_window_project(input, columns, ctx)
        }
        PlanNode::Project { input, columns } => {
            if let PlanNode::Aggregate {
                input: agg_input,
                group_by,
                aggs,
            } = input.as_ref()
            {
                // SQLite's bare-column rule: a non-grouped, non-aggregated
                // column beside aggregates takes its value from an arbitrary
                // row of the group (SQLite uses the first row for sum/count/
                // avg). Compile each such column as `first(column)` over the
                // aggregate's input and expose it under its own name
                // (job 00001255).
                let inner = compile_node(agg_input, ctx)?;
                let group_names: Vec<Option<String>> = group_by.iter().map(column_key).collect();
                let mut names: Vec<String> = Vec::new();
                for expr in columns {
                    collect_bare_column_names(expr, &mut names);
                }
                let mut bare: Vec<String> = Vec::new();
                {
                    let inner_scope = inner.scope();
                    for name in names {
                        let in_group = group_names.iter().any(|col| {
                            col.as_deref().map(|n| n.eq_ignore_ascii_case(&name)).unwrap_or(false)
                        });
                        if in_group || bare.iter().any(|n| n.eq_ignore_ascii_case(&name)) {
                            continue;
                        }
                        if resolve_column_or_rowid(inner_scope.columns, &name).is_err() {
                            continue;
                        }
                        bare.push(name);
                    }
                }
                let agg_node = compile_aggregate_with(inner, group_by, aggs, &bare, ctx)?;
                let exprs = columns
                    .iter()
                    .map(|expr| compile_expr_in(expr, &agg_node.scope(), ctx))
                    .collect::<Result<Vec<_>, _>>()?;
                let names = columns.iter().map(output_name).collect();
                return Ok(CompiledNode {
                    plan: Plan::Project {
                        input: Box::new(agg_node.plan),
                        exprs,
                    },
                    columns: names,
                    computed: Vec::new(),
                    qualified: false,
                });
            }
            let inner = compile_node(input, ctx)?;
            let (exprs, names) = compile_project_columns(columns, &inner, ctx)?;
            Ok(CompiledNode {
                plan: Plan::Project {
                    input: Box::new(inner.plan),
                    exprs,
                },
                columns: names,
                computed: Vec::new(),
                qualified: false,
            })
        }
        PlanNode::Join {
            left,
            right,
            kind,
            on,
        } => compile_join(left, right, *kind, on, ctx),
        PlanNode::JsonEach {
            input,
            value,
            path,
            alias,
        } => compile_json_each(input, value, path.as_ref(), alias, ctx),
        PlanNode::Aggregate {
            input,
            group_by,
            aggs,
        } => compile_aggregate(input, group_by, aggs, ctx),
        PlanNode::Distinct { input } => {
            let inner = compile_node(input, ctx)?;
            let width = inner.columns.len();
            if width == 0 {
                return Ok(inner);
            }
            let group_by: Vec<Expr> = (0..width).map(Expr::Column).collect();
            Ok(CompiledNode {
                plan: Plan::AggregateRows {
                    input: Box::new(inner.plan),
                    group_by,
                    aggregates: Vec::new(),
                },
                columns: inner.columns,
                computed: inner.computed,
                qualified: inner.qualified,
            })
        }
        PlanNode::Order { input, keys } => compile_order(input, keys, ctx),
        PlanNode::With { ctes, body } => compile_with(ctes, body, ctx),
        PlanNode::Values { columns, rows } => compile_values(columns, rows),
        PlanNode::ValueRows { columns, rows } => compile_value_rows(columns, rows, ctx),
        PlanNode::Pragma { name, args } => compile_pragma(name, args, ctx),
        PlanNode::Limit {
            input,
            limit,
            offset,
        } => {
            let inner = compile_node(input, ctx)?;
            // `Plan::Limit.limit == u64::MAX` is SQLite's no-upper-bound
            // spelling (`LIMIT -1`, job 00001282); `usize::MAX` carries it.
            let count = if *limit == u64::MAX {
                usize::MAX
            } else {
                usize::try_from(*limit).map_err(|_| {
                    ExecError::UnsupportedPlan("LIMIT exceeds the executable row count".to_string())
                })?
            };
            let offset = usize::try_from(*offset).map_err(|_| {
                ExecError::UnsupportedPlan("OFFSET exceeds the executable row count".to_string())
            })?;
            Ok(CompiledNode {
                plan: Plan::Limit {
                    input: Box::new(inner.plan),
                    count,
                    offset,
                },
                columns: inner.columns,
                computed: inner.computed,
                qualified: inner.qualified,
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

fn compile_compound(
    op: PlanCompoundOp,
    left: &PlanNode,
    right: &PlanNode,
    ctx: &CompileCtx,
) -> Result<CompiledNode, ExecError> {
    let left_node = compile_node(left, ctx)?;
    let right_node = compile_node(right, ctx)?;
    if left_node.columns.len() != right_node.columns.len() {
        return Err(ExecError::UnsupportedPlan(format!(
            "compound SELECT column count mismatch: {} vs {}",
            left_node.columns.len(),
            right_node.columns.len()
        )));
    }
    let op = match op {
        PlanCompoundOp::Union => CompoundOp::Union,
        PlanCompoundOp::UnionAll => CompoundOp::UnionAll,
        PlanCompoundOp::Intersect => CompoundOp::Intersect,
        PlanCompoundOp::Except => CompoundOp::Except,
    };
    Ok(CompiledNode {
        plan: Plan::Compound {
            op,
            left: Box::new(left_node.plan),
            right: Box::new(right_node.plan),
        },
        columns: left_node.columns,
        computed: Vec::new(),
        qualified: false,
    })
}

fn is_rowid_name(name: &str) -> bool {
    let base = base_name(name);
    matches!(base.to_ascii_lowercase().as_str(), "rowid" | "_rowid_" | "oid")
}

const IMPLICIT_ROWID: &str = "\0jawnql_rowid";

fn resolve_column_or_rowid(layout: &[Option<String>], name: &str) -> Result<usize, ExecError> {
    match resolve_column(layout, name) {
        Ok(idx) => return Ok(idx),
        Err(ExecError::UnknownColumn(_)) => {}
        Err(other) => return Err(other),
    }
    if is_rowid_name(name) {
        if let Some((prefix, _)) = name.rsplit_once('.') {
            let wanted = format!("{prefix}.{IMPLICIT_ROWID}");
            if let Some(idx) = layout
                .iter()
                .position(|column| column.as_deref() == Some(wanted.as_str()))
            {
                return Ok(idx);
            }
        } else {
            if let Some(idx) = layout
                .iter()
                .position(|column| column.as_deref() == Some(IMPLICIT_ROWID))
            {
                return Ok(idx);
            }
            let suffix = format!(".{IMPLICIT_ROWID}");
            let matches: Vec<usize> = layout
                .iter()
                .enumerate()
                .filter_map(|(idx, column)| {
                    column
                        .as_deref()
                        .filter(|candidate| candidate.ends_with(&suffix))
                        .map(|_| idx)
                })
                .collect();
            match matches.len() {
                1 => return Ok(matches[0]),
                count if count > 1 => {
                    return Err(ExecError::AmbiguousColumn(name.to_string()))
                }
                _ => {}
            }
        }
    }
    Err(ExecError::UnknownColumn(name.to_string()))
}

fn trim_rowid(mut node: CompiledNode) -> CompiledNode {
    let keep: Vec<usize> = node
        .columns
        .iter()
        .enumerate()
        .filter_map(|(idx, column)| {
            let hidden = column
                .as_deref()
                .map(|name| name.contains('\0'))
                .unwrap_or(false);
            (!hidden).then_some(idx)
        })
        .collect();
    if keep.len() < node.columns.len() {
        let exprs = keep.iter().map(|&idx| Expr::Column(idx)).collect();
        let columns = keep
            .iter()
            .map(|&idx| node.columns[idx].clone())
            .collect::<Vec<_>>();
        node.plan = Plan::Project {
            input: Box::new(node.plan),
            exprs,
        };
        node.columns = columns;
    }
    node
}

fn project_scan(
    plan: Plan,
    layout: Vec<Option<String>>,
    columns: &[String],
) -> Result<CompiledNode, ExecError> {
    if columns.is_empty() {
        return Ok(CompiledNode {
            plan,
            columns: layout,
            computed: Vec::new(),
            qualified: false,
        });
    }
    let mut exprs = Vec::with_capacity(columns.len());
    let mut names = Vec::with_capacity(columns.len());
    for name in columns {
        let idx = resolve_column_or_rowid(&layout, name)?;
        exprs.push(Expr::Column(idx));
        names.push(Some(name.clone()));
    }
    Ok(CompiledNode {
        plan: Plan::Project {
            input: Box::new(plan),
            exprs,
        },
        columns: names,
        computed: Vec::new(),
        qualified: false,
    })
}

/// Compile a native FTS5 search over a table scan into the executor's
/// [`Plan::Search`]: the table's columns in order, plus the implicit rowid
/// column appended when the query reads a rowid (so `SELECT rowid FROM
/// <fts>` keeps the content rowid).
fn compile_search(
    input: &PlanNode,
    kind: &PlanSearchKind,
    query: &str,
    ctx: &CompileCtx,
) -> Result<CompiledNode, ExecError> {
    if *kind != PlanSearchKind::Fts {
        return Err(ExecError::UnsupportedPlan("vector search".to_string()));
    }
    let PlanNode::Scan { table, .. } = input else {
        return Err(ExecError::UnsupportedPlan(
            "search input is not a table scan".to_string(),
        ));
    };
    let definition = ctx
        .catalog
        .table(table)
        .ok_or_else(|| ExecError::UnknownTable(table.clone()))?;
    let mut layout: Vec<Option<String>> = definition
        .columns
        .iter()
        .map(|column| Some(column.name.clone()))
        .collect();
    let with_rank = ctx.fts_aux;
    let with_rowid = ctx.allow_rowid || ctx.fts_aux;
    if with_rowid {
        layout.push(Some(IMPLICIT_ROWID.to_string()));
    }
    if with_rank {
        layout.push(Some(format!(
            "\0{IMPLICIT_FTS_RANK}{table}\0{query}"
        )));
    }
    Ok(CompiledNode {
        plan: Plan::Search {
            table: table.clone(),
            query: query.to_string(),
            with_rowid,
            with_rank,
        },
        columns: layout,
        computed: Vec::new(),
        qualified: false,
    })
}

fn compile_scan(
    table: &str,
    columns: &[String],
    ctx: &CompileCtx,
) -> Result<CompiledNode, ExecError> {
    if let Some(cte) = ctx.ctes.get(table) {
        return project_scan(cte.plan.clone(), cte.columns.clone(), columns);
    }
    if table == "sqlite_master" && ctx.catalog.table(table).is_none() {
        let names = ["type", "name", "tbl_name", "rootpage", "sql"];
        let rows = ctx
            .catalog
            .sqlite_master_rows()
            .into_iter()
            .map(|row| row.iter().map(convert_value).collect::<Result<Vec<_>, _>>())
            .collect::<Result<Vec<_>, _>>()?;
        let layout: Vec<Option<String>> = names.iter().map(|name| Some(name.to_string())).collect();
        return project_scan(
            Plan::Values {
                rows,
                width: names.len(),
            },
            layout,
            columns,
        );
    }
    if let Some(view) = ctx.catalog.view(table) {
        if ctx.views.iter().any(|name| name == table) {
            return Err(ExecError::UnsupportedPlan(format!(
                "recursive view {table}"
            )));
        }
        let mut nested = ctx.clone();
        nested.views.push(table.to_string());
        let compiled = compile_node(&view.plan, &nested)?;
        let layout = if view.columns.is_empty() {
            let mut layout = compiled.columns;
            // A view column keeps the name its SELECT list gave it: an
            // explicit alias (or plain column name) wins over the compiled
            // layout, which only names bare column expressions (job 00001334).
            if view.output_names.len() == layout.len() {
                for (name, alias) in layout.iter_mut().zip(view.output_names.iter()) {
                    if alias.is_some() {
                        *name = alias.clone();
                    }
                }
            }
            layout
        } else {
            if view.columns.len() != compiled.columns.len() {
                return Err(ExecError::UnsupportedPlan(format!(
                    "view {table} column list has {} names but its query returns {}",
                    view.columns.len(),
                    compiled.columns.len()
                )));
            }
            view.columns.iter().map(|name| Some(name.clone())).collect()
        };
        return project_scan(compiled.plan, layout, columns);
    }
    let definition = ctx
        .catalog
        .table(table)
        .ok_or_else(|| ExecError::UnknownTable(table.to_string()))?;
    let mut layout: Vec<Option<String>> = definition
        .columns
        .iter()
        .map(|column| Some(column.name.clone()))
        .collect();
    let mut plan = Plan::Scan(table.to_string());
    if ctx.allow_rowid && !ctx.catalog.table_options(table).without_rowid {
        layout.push(Some(IMPLICIT_ROWID.to_string()));
        plan = Plan::Rowid {
            input: Box::new(plan),
        };
    }
    project_scan(plan, layout, columns)
}

fn compile_with(
    ctes: &[(String, Option<Vec<String>>, PlanNode)],
    body: &PlanNode,
    ctx: &CompileCtx,
) -> Result<CompiledNode, ExecError> {
    let mut extended = ctx.clone();
    for (name, aliases, cte_plan) in ctes {
        let compiled = compile_node(cte_plan, &extended)?;
        let columns = match aliases {
            Some(list) => {
                if list.len() != compiled.columns.len() {
                    return Err(ExecError::UnsupportedPlan(format!(
                        "CTE {name} column list has {} names but its query returns {}",
                        list.len(),
                        compiled.columns.len()
                    )));
                }
                list.iter().map(|column| Some(column.clone())).collect()
            }
            None => compiled.columns,
        };
        extended.ctes.insert(
            name.clone(),
            CteBinding {
                plan: compiled.plan,
                columns,
            },
        );
    }
    let mut compiled = compile_node(body, &extended)?;
    if (ctx.allow_rowid || ctx.fts_aux) && !matches!(body, PlanNode::Project { .. }) {
        compiled = trim_rowid(compiled);
    }
    Ok(compiled)
}

fn compile_values(columns: &[String], rows: &[Vec<PlanValue>]) -> Result<CompiledNode, ExecError> {
    let mut converted = Vec::with_capacity(rows.len());
    for row in rows {
        converted.push(
            row.iter()
                .map(convert_value)
                .collect::<Result<Vec<_>, _>>()?,
        );
    }
    let width = if columns.is_empty() {
        converted.first().map(|row| row.len()).unwrap_or(0)
    } else {
        columns.len()
    };
    Ok(CompiledNode {
        plan: Plan::Values {
            rows: converted,
            width,
        },
        columns: columns.iter().map(|name| Some(name.clone())).collect(),
        computed: Vec::new(),
        qualified: false,
    })
}

/// Compile a standalone `VALUES` row source: each cell is an expression with
/// no input columns (literals, bound parameters, scalar expressions), so each
/// row is a Project over a one-row empty constant and the rows are chained
/// with `UNION ALL` in written order. Column names come from the planner
/// (`column1`, `column2`, ...).
fn compile_value_rows(
    columns: &[String],
    rows: &[Vec<PlanExpr>],
    ctx: &CompileCtx,
) -> Result<CompiledNode, ExecError> {
    let names: Vec<Option<String>> = columns.iter().map(|name| Some(name.clone())).collect();
    let width = columns.len();
    if rows.is_empty() {
        return Ok(CompiledNode {
            plan: Plan::Values {
                rows: Vec::new(),
                width,
            },
            columns: names,
            computed: Vec::new(),
            qualified: false,
        });
    }
    let empty = Scope {
        columns: &[],
        computed: &[],
    };
    let mut combined: Option<Plan> = None;
    for row in rows {
        if row.len() != width {
            return Err(ExecError::UnsupportedPlan(
                "all VALUES must have the same number of terms".to_string(),
            ));
        }
        let exprs = row
            .iter()
            .map(|expr| compile_expr_in(expr, &empty, ctx))
            .collect::<Result<Vec<_>, _>>()?;
        let single = Plan::Project {
            input: Box::new(Plan::Values {
                rows: vec![Vec::new()],
                width: 0,
            }),
            exprs,
        };
        combined = Some(match combined {
            None => single,
            Some(left) => Plan::Compound {
                op: CompoundOp::UnionAll,
                left: Box::new(left),
                right: Box::new(single),
            },
        });
    }
    Ok(CompiledNode {
        plan: combined.unwrap(),
        columns: names,
        computed: Vec::new(),
        qualified: false,
    })
}

fn table_pk_columns(catalog: &Catalog, table: &str) -> Vec<String> {
    let mut keys = Vec::new();
    for constraint in catalog.table_constraints(table) {
        if let TableConstraintDef::PrimaryKey(columns) = constraint {
            keys.extend(columns.iter().map(|key| key.column.clone()));
        }
    }
    if keys.is_empty() {
        if let Some(definition) = catalog.table(table) {
            for column in &definition.columns {
                if catalog
                    .column_constraints(table, &column.name)
                    .map(|meta| meta.primary_key)
                    .unwrap_or(false)
                {
                    keys.push(column.name.clone());
                }
            }
        }
    }
    keys
}

fn unwrap_constraint(constraint: &TableConstraintDef) -> &TableConstraintDef {
    match constraint {
        TableConstraintDef::Named { inner, .. } => unwrap_constraint(inner),
        other => other,
    }
}

/// SQLite's implicit indexes for one table, in `index_list` order (newest
/// first): an autoindex per `UNIQUE` constraint and per `PRIMARY KEY` that is
/// not the rowid alias, named `sqlite_autoindex_<table>_<n>` in the order the
/// constraints appear (column constraints in column order, then table
/// constraints), with origin `'u'` or `'pk'`. A single `INTEGER PRIMARY KEY`
/// (not `DESC`) on a rowid table is the rowid alias and has no index; a
/// column that is both `UNIQUE` and `PRIMARY KEY` makes one `'pk'` index.
fn implicit_indexes(
    catalog: &Catalog,
    definition: &jawnql_planner::TableDef,
) -> Vec<(String, &'static str)> {
    let options = catalog.table_options(&definition.name);
    let integer_column = |name: &str| {
        definition
            .columns
            .iter()
            .find(|column| column.name == name)
            .map(|column| column.ty.eq_ignore_ascii_case("INTEGER"))
            .unwrap_or(false)
    };
    let table_pk_is_rowid_alias = catalog
        .table_constraints(&definition.name)
        .iter()
        .any(|constraint| match unwrap_constraint(constraint) {
            TableConstraintDef::PrimaryKey(keys) => {
                !options.without_rowid
                    && keys.len() == 1
                    && !keys[0].descending
                    && integer_column(&keys[0].column)
            }
            _ => false,
        });
    let mut created: Vec<&'static str> = Vec::new();
    for column in &definition.columns {
        let Some(meta) = catalog.column_constraints(&definition.name, &column.name) else {
            continue;
        };
        if meta.primary_key {
            let rowid_alias =
                !options.without_rowid && !meta.primary_key_desc && column.ty.eq_ignore_ascii_case("INTEGER");
            if !rowid_alias {
                created.push("pk");
                continue;
            }
        }
        if meta.unique {
            created.push("u");
        }
    }
    for constraint in catalog.table_constraints(&definition.name) {
        match unwrap_constraint(constraint) {
            TableConstraintDef::PrimaryKey(_) if !table_pk_is_rowid_alias => created.push("pk"),
            TableConstraintDef::Unique(_) => created.push("u"),
            _ => {}
        }
    }
    created
        .into_iter()
        .enumerate()
        .rev()
        .map(|(position, origin)| {
            (
                format!("sqlite_autoindex_{}_{}", definition.name, position + 1),
                origin,
            )
        })
        .collect()
}

fn pragma_columns(name: &str) -> Option<&'static [&'static str]> {
    match name {
        "table_info" | "table_xinfo" => Some(&["cid", "name", "type", "notnull", "dflt_value", "pk"]),
        "table_list" => Some(&["schema", "name", "type", "ncol", "wr", "strict"]),
        "index_list" => Some(&["seq", "name", "unique", "origin", "partial"]),
        "index_info" => Some(&["seqno", "cid", "name"]),
        "foreign_key_list" => Some(&["id", "seq", "table", "from", "to", "on_update", "on_delete", "match"]),
        _ => None,
    }
}

fn collect_constraint_fk(
    constraint: &TableConstraintDef,
    keys: &mut Vec<(String, String, Option<String>, String, String)>,
) {
    match constraint {
        TableConstraintDef::ForeignKey { columns, references } => {
            for (seq, from) in columns.iter().enumerate() {
                keys.push((
                    references.table.clone(),
                    from.clone(),
                    references.columns.get(seq).cloned(),
                    references.on_update.clone().unwrap_or_else(|| "NO ACTION".to_string()),
                    references.on_delete.clone().unwrap_or_else(|| "NO ACTION".to_string()),
                ));
            }
        }
        TableConstraintDef::Named { inner, .. } => collect_constraint_fk(inner, keys),
        _ => {}
    }
}

fn pragma_result(
    rows: Vec<Vec<Value>>,
    columns: &[&str],
) -> CompiledNode {
    CompiledNode {
        plan: Plan::Values {
            rows,
            width: columns.len(),
        },
        columns: columns.iter().map(|name| Some(name.to_string())).collect(),
        computed: Vec::new(),
        qualified: false,
    }
}

fn compile_pragma(name: &str, args: &[PlanExpr], ctx: &CompileCtx) -> Result<CompiledNode, ExecError> {
    let catalog = ctx.catalog;
    let columns = pragma_columns(name)
        .ok_or_else(|| ExecError::UnsupportedPlan(format!("PRAGMA {name}")))?;
    if name == "table_list" {
        let mut rows = Vec::new();
        for definition in catalog.tables() {
            let options = catalog.table_options(&definition.name);
            rows.push(vec![
                Value::Text("main".to_string()),
                Value::Text(definition.name.clone()),
                Value::Text("table".to_string()),
                Value::Int(definition.columns.len() as i64),
                Value::Int(u8::from(options.without_rowid) as i64),
                Value::Int(u8::from(options.strict) as i64),
            ]);
        }
        for view in catalog.views() {
            rows.push(vec![
                Value::Text("main".to_string()),
                Value::Text(view.name.clone()),
                Value::Text("view".to_string()),
                Value::Int(view.columns.len() as i64),
                Value::Int(0),
                Value::Int(0),
            ]);
        }
        return Ok(pragma_result(rows, columns));
    }
    let mut keyed: Vec<Vec<Value>> = Vec::new();
    match name {
        "table_info" | "table_xinfo" => {
            for definition in catalog.tables() {
                let primary = table_pk_columns(catalog, &definition.name);
                for (idx, column) in definition.columns.iter().enumerate() {
                    let meta = catalog.column_constraints(&definition.name, &column.name);
                    let pk = match primary.iter().position(|key| key == &column.name) {
                        Some(position) => (position + 1) as i64,
                        None if meta.map(|meta| meta.primary_key).unwrap_or(false) => 1,
                        None => 0,
                    };
                    keyed.push(vec![
                        Value::Text(definition.name.clone()),
                        Value::Int(idx as i64),
                        Value::Text(column.name.clone()),
                        Value::Text(column.ty.clone()),
                        Value::Int(u8::from(!column.nullable) as i64),
                        match meta.and_then(|meta| meta.default.clone()) {
                            Some(text) => Value::Text(text),
                            None => Value::Null,
                        },
                        Value::Int(pk),
                    ]);
                }
            }
        }
        "index_list" => {
            for definition in catalog.tables() {
                let mut seq = 0i64;
                for index in catalog.indexes_for(&definition.name) {
                    keyed.push(vec![
                        Value::Text(definition.name.clone()),
                        Value::Int(seq),
                        Value::Text(index.name.clone()),
                        Value::Int(u8::from(index.kind == jawnql_planner::IndexKind::Unique) as i64),
                        Value::Text("c".to_string()),
                        Value::Int(u8::from(index.kind == jawnql_planner::IndexKind::Partial) as i64),
                    ]);
                    seq += 1;
                }
                for (name, origin) in implicit_indexes(catalog, definition) {
                    keyed.push(vec![
                        Value::Text(definition.name.clone()),
                        Value::Int(seq),
                        Value::Text(name),
                        Value::Int(1),
                        Value::Text(origin.to_string()),
                        Value::Int(0),
                    ]);
                    seq += 1;
                }
            }
        }
        "index_info" => {
            for index in catalog.indexes() {
                let definition = catalog.table(&index.table);
                for (seqno, key) in index.columns.iter().enumerate() {
                    let cid = definition
                        .and_then(|definition| definition.columns.iter().position(|column| &column.name == key))
                        .map(|position| position as i64)
                        .unwrap_or(-1);
                    keyed.push(vec![
                        Value::Text(index.name.clone()),
                        Value::Int(seqno as i64),
                        Value::Int(cid),
                        Value::Text(key.clone()),
                    ]);
                }
            }
        }
        "foreign_key_list" => {
            for definition in catalog.tables() {
                let mut fks: Vec<(String, String, Option<String>, String, String)> = Vec::new();
                for column in &definition.columns {
                    if let Some(meta) = catalog.column_constraints(&definition.name, &column.name) {
                        if let Some(reference) = &meta.references {
                            fks.push((
                                reference.table.clone(),
                                column.name.clone(),
                                reference.columns.first().cloned(),
                                reference.on_update.clone().unwrap_or_else(|| "NO ACTION".to_string()),
                                reference.on_delete.clone().unwrap_or_else(|| "NO ACTION".to_string()),
                            ));
                        }
                    }
                }
                for constraint in catalog.table_constraints(&definition.name) {
                    collect_constraint_fk(constraint, &mut fks);
                }
                let mut id = 0i64;
                for (ref_table, from, to, on_update, on_delete) in fks {
                    keyed.push(vec![
                        Value::Text(definition.name.clone()),
                        Value::Int(id),
                        Value::Int(0),
                        Value::Text(ref_table),
                        Value::Text(from),
                        match to {
                            Some(column) => Value::Text(column),
                            None => Value::Null,
                        },
                        Value::Text(on_update),
                        Value::Text(on_delete),
                        Value::Text("NONE".to_string()),
                    ]);
                    id += 1;
                }
            }
        }
        _ => unreachable!(),
    }
    let arg = args
        .first()
        .ok_or_else(|| ExecError::UnsupportedPlan(format!("PRAGMA {name} needs one argument")))?;
    let arg_scope = Scope {
        columns: &[],
        computed: &[],
    };
    let arg_expr = compile_expr_in(arg, &arg_scope, ctx)?;
    let width = columns.len() + 1;
    let exprs = (0..columns.len()).map(|idx| Expr::Column(idx + 1)).collect();
    Ok(CompiledNode {
        plan: Plan::Project {
            input: Box::new(Plan::Filter {
                input: Box::new(Plan::Values {
                    rows: keyed,
                    width,
                }),
                predicate: Expr::Binary(
                    Box::new(Expr::Column(0)),
                    BinOp::Eq,
                    Box::new(arg_expr),
                ),
            }),
            exprs,
        },
        columns: columns.iter().map(|name| Some(name.to_string())).collect(),
        computed: Vec::new(),
        qualified: false,
    })
}

fn plan_uses_fts_aux(plan: &PlanNode) -> bool {
    match plan {
        PlanNode::Scan { .. } | PlanNode::Values { .. } | PlanNode::ValueRows { .. } | PlanNode::Pragma { .. } => false,
        PlanNode::Search { input, .. }
        | PlanNode::Limit { input, .. }
        | PlanNode::PathExtract { input, .. }
        | PlanNode::Distinct { input } => plan_uses_fts_aux(input),
        PlanNode::Filter { input, predicate } => {
            plan_uses_fts_aux(input) || expr_uses_fts_aux(predicate)
        }
        PlanNode::Project { input, columns } => {
            plan_uses_fts_aux(input) || columns.iter().any(expr_uses_fts_aux)
        }
        PlanNode::Join { left, right, on, .. } => {
            plan_uses_fts_aux(left) || plan_uses_fts_aux(right) || expr_uses_fts_aux(on)
        }
        PlanNode::JsonEach {
            input, value, path, ..
        } => {
            plan_uses_fts_aux(input)
                || expr_uses_fts_aux(value)
                || path.as_ref().map(expr_uses_fts_aux).unwrap_or(false)
        }
        PlanNode::Aggregate { input, group_by, aggs } => {
            plan_uses_fts_aux(input)
                || group_by.iter().any(expr_uses_fts_aux)
                || aggs.iter().any(expr_uses_fts_aux)
        }
        PlanNode::Order { input, keys } => {
            plan_uses_fts_aux(input) || keys.iter().any(|key| expr_uses_fts_aux(&key.expr))
        }
        PlanNode::Compound { left, right, .. } => {
            plan_uses_fts_aux(left) || plan_uses_fts_aux(right)
        }
        PlanNode::With { ctes, body } => {
            ctes.iter().any(|(_, _, plan)| plan_uses_fts_aux(plan)) || plan_uses_fts_aux(body)
        }
        PlanNode::Insert { source, .. } => match source {
            jawnql_planner::InsertSource::Values(rows) => {
                rows.iter().flatten().any(expr_uses_fts_aux)
            }
            jawnql_planner::InsertSource::Select(plan) => plan_uses_fts_aux(plan),
            jawnql_planner::InsertSource::DefaultValues => false,
        },
        PlanNode::Update { assignments, predicate, .. } => {
            assignments.iter().any(|(_, expr)| expr_uses_fts_aux(expr))
                || predicate.as_ref().map(expr_uses_fts_aux).unwrap_or(false)
        }
        PlanNode::Delete { predicate, .. } => {
            predicate.as_ref().map(expr_uses_fts_aux).unwrap_or(false)
        }
        PlanNode::IndexLookup { .. } | PlanNode::PathIndexLookup { .. } => false,
    }
}

fn expr_uses_fts_aux(expr: &PlanExpr) -> bool {
    match expr {
        PlanExpr::Function { name, args, .. } => {
            matches!(
                name.to_ascii_lowercase().as_str(),
                "bm25" | "snippet" | "highlight"
            ) || args.iter().any(expr_uses_fts_aux)
        }
        PlanExpr::Binary { left, right, .. } => {
            expr_uses_fts_aux(left) || expr_uses_fts_aux(right)
        }
        PlanExpr::Window { .. } => false,
        PlanExpr::Unary { expr, .. }
        | PlanExpr::Aggregate { expr, .. }
        | PlanExpr::Cast { expr, .. }
        | PlanExpr::PathExtract { doc: expr, .. } => expr_uses_fts_aux(expr),
        PlanExpr::Case {
            when,
            then,
            otherwise,
        } => expr_uses_fts_aux(when) || expr_uses_fts_aux(then) || expr_uses_fts_aux(otherwise),
        PlanExpr::InSubquery { expr, .. } => expr_uses_fts_aux(expr),
        PlanExpr::RowInSubquery { exprs, .. } => exprs.iter().any(expr_uses_fts_aux),
        _ => false,
    }
}

fn plan_uses_rowid(plan: &PlanNode) -> bool {
    match plan {
        PlanNode::Scan { columns, .. } => columns.iter().any(|column| is_rowid_name(column)),
        PlanNode::Filter { input, predicate } => plan_uses_rowid(input) || expr_uses_rowid(predicate),
        PlanNode::Project { input, columns } => {
            plan_uses_rowid(input) || columns.iter().any(expr_uses_rowid)
        }
        PlanNode::Join { left, right, on, .. } => {
            plan_uses_rowid(left) || plan_uses_rowid(right) || expr_uses_rowid(on)
        }
        PlanNode::Aggregate { input, group_by, aggs } => {
            plan_uses_rowid(input)
                || group_by.iter().any(expr_uses_rowid)
                || aggs.iter().any(expr_uses_rowid)
        }
        PlanNode::Order { input, keys } => {
            plan_uses_rowid(input) || keys.iter().any(|key| expr_uses_rowid(&key.expr))
        }
        PlanNode::Limit { input, .. }
        | PlanNode::PathExtract { input, .. }
        | PlanNode::Distinct { input }
        | PlanNode::Search { input, .. } => plan_uses_rowid(input),
        PlanNode::With { ctes, body } => {
            ctes.iter().any(|(_, _, plan)| plan_uses_rowid(plan)) || plan_uses_rowid(body)
        }
        PlanNode::Compound { left, right, .. } => plan_uses_rowid(left) || plan_uses_rowid(right),
        _ => false,
    }
}

fn expr_uses_rowid(expr: &PlanExpr) -> bool {
    match expr {
        PlanExpr::Column(name) => is_rowid_name(name),
        PlanExpr::Binary { left, right, .. } => expr_uses_rowid(left) || expr_uses_rowid(right),
        PlanExpr::Unary { expr, .. } | PlanExpr::Aggregate { expr, .. } => expr_uses_rowid(expr),
        PlanExpr::Case {
            when,
            then,
            otherwise,
        } => expr_uses_rowid(when) || expr_uses_rowid(then) || expr_uses_rowid(otherwise),
        PlanExpr::Cast { expr, .. } => expr_uses_rowid(expr),
        PlanExpr::Window { partition_by, order_by, .. } => {
            partition_by.iter().any(expr_uses_rowid)
                || order_by.iter().any(|key| expr_uses_rowid(&key.expr))
        }
        PlanExpr::Function { args, .. } => args.iter().any(expr_uses_rowid),
        PlanExpr::PathExtract { doc, .. } => expr_uses_rowid(doc),
        PlanExpr::InSubquery { expr, plan, .. } => {
            expr_uses_rowid(expr) || plan_uses_rowid(plan)
        }
        PlanExpr::RowInSubquery { exprs, plan, .. } => {
            exprs.iter().any(expr_uses_rowid) || plan_uses_rowid(plan)
        }
        PlanExpr::Exists { plan } => plan_uses_rowid(plan),
        PlanExpr::ScalarSubquery(plan) => plan_uses_rowid(plan),
        PlanExpr::Literal(_) | PlanExpr::Wildcard | PlanExpr::Search { .. } | PlanExpr::Param(_) | PlanExpr::OuterColumn(_) => false,
        PlanExpr::Collate { expr, .. } => expr_uses_rowid(expr),
    }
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
) -> Result<CompiledNode, ExecError> {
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
    Ok(CompiledNode {
        plan,
        columns: layout,
        computed: Vec::new(),
        qualified: false,
    })
}

fn compile_json_each(
    input: &PlanNode,
    value: &PlanExpr,
    path: Option<&PlanExpr>,
    alias: &str,
    ctx: &CompileCtx,
) -> Result<CompiledNode, ExecError> {
    let mut inner = compile_node(input, ctx)?;
    if !inner.columns.is_empty() {
        let mut taken = used_prefixes(&inner.columns);
        qualify_source(input, &mut inner, &mut taken)?;
    }
    let value_expr = compile_expr_in(value, &inner.scope(), ctx)?;
    let path_expr = path
        .map(|expr| compile_expr_in(expr, &inner.scope(), ctx))
        .transpose()?;
    let mut columns = inner.columns.clone();
    for name in [
        "key", "value", "type", "atom", "id", "parent", "fullkey", "path",
    ] {
        columns.push(Some(format!("{alias}.{name}")));
    }
    Ok(CompiledNode {
        plan: Plan::JsonEach {
            input: Box::new(inner.plan),
            value: value_expr,
            path: path_expr,
        },
        columns,
        computed: Vec::new(),
        qualified: true,
    })
}

fn compile_join(
    left: &PlanNode,
    right: &PlanNode,
    kind: PlanJoinKind,
    on: &PlanExpr,
    ctx: &CompileCtx,
) -> Result<CompiledNode, ExecError> {
    let mut child_ctx = ctx.clone();
    child_ctx.allow_rowid = ctx.allow_rowid;
    let mut left_node = compile_node(left, &child_ctx)?;
    let mut right_node = compile_node(right, &child_ctx)?;
    if !left_node.computed.is_empty() || !right_node.computed.is_empty() {
        return Err(ExecError::UnsupportedPlan(
            "join over an aggregate node".to_string(),
        ));
    }
    let mut taken = used_prefixes(&left_node.columns);
    qualify_source(left, &mut left_node, &mut taken)?;
    qualify_source(right, &mut right_node, &mut taken)?;
    let left_width = left_node.columns.len();
    let right_width = right_node.columns.len();
    let mut columns = left_node.columns.clone();
    columns.extend(right_node.columns.iter().cloned());
    let predicate = {
        let scope = Scope {
            columns: &columns,
            computed: &[],
        };
        compile_expr_in(on, &scope, ctx)?
    };
    let join_type = match kind {
        PlanJoinKind::Inner => JoinType::Inner,
        PlanJoinKind::Left => JoinType::Left,
        PlanJoinKind::Cross => JoinType::Inner,
    };
    let plan = match hash_join_keys(&predicate, left_width, right_width) {
        Some((left_key, right_key)) => Plan::Join {
            left: Box::new(left_node.plan),
            right: Box::new(right_node.plan),
            left_key,
            right_key,
            join_type,
        },
        None if join_type == JoinType::Inner => {
            // An ANDed ON clause with a cross-side equality plus other
            // conjuncts (e.g. `on a.uuid = w.app_uuid and a.app = '…'`) used to
            // fall to the nested-loop join (job 00001280). For an inner join,
            // one equality drives the hash join and the remaining conjuncts
            // filter the joined rows: L ⋈(k AND r) R = σ_r(L ⋈k R).
            match split_hash_join(&predicate, left_width, right_width) {
                Some((left_key, right_key, residual)) => {
                    let join = Plan::Join {
                        left: Box::new(left_node.plan),
                        right: Box::new(right_node.plan),
                        left_key,
                        right_key,
                        join_type,
                    };
                    match residual {
                        Some(predicate) => Plan::Filter {
                            input: Box::new(join),
                            predicate,
                        },
                        None => join,
                    }
                }
                None => Plan::JoinLoop {
                    left: Box::new(left_node.plan),
                    right: Box::new(right_node.plan),
                    join_type,
                    predicate,
                },
            }
        }
        None => Plan::JoinLoop {
            left: Box::new(left_node.plan),
            right: Box::new(right_node.plan),
            join_type,
            predicate,
        },
    };
    Ok(CompiledNode {
        plan,
        columns,
        computed: Vec::new(),
        qualified: true,
    })
}

fn compile_aggregate(
    input: &PlanNode,
    group_by: &[PlanExpr],
    aggs: &[PlanExpr],
    ctx: &CompileCtx,
) -> Result<CompiledNode, ExecError> {
    let inner = compile_node(input, ctx)?;
    compile_aggregate_with(inner, group_by, aggs, &[], ctx)
}

/// Build the Aggregate node over an already-compiled input, exposing the
/// GROUP BY columns, the aggregate values and any SQLite bare columns
/// (`first(column)` aggregates, job 00001255) in its output layout.
fn compile_aggregate_with(
    inner: CompiledNode,
    group_by: &[PlanExpr],
    aggs: &[PlanExpr],
    bare: &[String],
    ctx: &CompileCtx,
) -> Result<CompiledNode, ExecError> {
    if !inner.computed.is_empty() {
        return Err(ExecError::UnsupportedPlan(
            "nested aggregate plan".to_string(),
        ));
    }
    let mut group_exprs = Vec::with_capacity(group_by.len());
    let mut columns = Vec::with_capacity(group_by.len() + aggs.len() + bare.len());
    let mut computed = Vec::with_capacity(group_by.len() + aggs.len() + bare.len());
    let mut aggregate_args = Vec::with_capacity(aggs.len() + bare.len());
    {
        let scope = inner.scope();
        for (idx, expr) in group_by.iter().enumerate() {
            if contains_plan_aggregate(expr) {
                return Err(ExecError::UnsupportedPlan(
                    "aggregate in GROUP BY".to_string(),
                ));
            }
            group_exprs.push(compile_expr_in(expr, &scope, ctx)?);
            columns.push(column_key(expr));
            computed.push((expr.clone(), idx));
        }
        for (offset, expr) in aggs.iter().enumerate() {
            let PlanExpr::Aggregate {
                kind,
                expr: argument,
            } = expr
            else {
                return Err(ExecError::UnsupportedPlan(
                    "Aggregate node output is not an aggregate expression".to_string(),
                ));
            };
            let func = agg_kind_name(*kind);
            let compiled_arg = compile_expr_in(argument, &scope, ctx)?;
            aggregate_args.push(AggArg {
                func: func.to_string(),
                arg: Some(compiled_arg),
            });
            columns.push(None);
            computed.push((expr.clone(), group_by.len() + offset));
        }
        for name in bare {
            let idx = resolve_column_or_rowid(scope.columns, name)?;
            aggregate_args.push(AggArg {
                func: "first".to_string(),
                arg: Some(Expr::Column(idx)),
            });
            columns.push(Some(name.clone()));
            computed.push((PlanExpr::Column(name.clone()), columns.len() - 1));
        }
    }
    let plan = Plan::AggregateRows {
        input: Box::new(inner.plan),
        group_by: group_exprs,
        aggregates: aggregate_args,
    };
    Ok(CompiledNode {
        plan,
        columns,
        computed,
        qualified: false,
    })
}

/// Collect `Column(name)` references in an expression, skipping anything
/// inside an aggregate call (the aggregate evaluates those itself).
fn collect_bare_column_names(expr: &PlanExpr, out: &mut Vec<String>) {
    match expr {
        PlanExpr::Column(name) => out.push(name.clone()),
        PlanExpr::Aggregate { .. } => {}
        PlanExpr::Binary { left, right, .. } => {
            collect_bare_column_names(left, out);
            collect_bare_column_names(right, out);
        }
        PlanExpr::Unary { expr, .. } => collect_bare_column_names(expr, out),
        PlanExpr::Cast { expr, .. } => collect_bare_column_names(expr, out),
        PlanExpr::PathExtract { doc, .. } => collect_bare_column_names(doc, out),
        _ => {}
    }
}

fn compile_order(
    input: &PlanNode,
    keys: &[PlanOrderKey],
    ctx: &CompileCtx,
) -> Result<CompiledNode, ExecError> {
    // The planner lowers ORDER BY above Project and keeps the key's source
    // expression. Sorting the source rows before projecting yields the same
    // order and lets a key name a column the projection drops, as SQLite
    // allows; fall back to sorting the projected rows when a key cannot be
    // resolved from the source layout.
    if let PlanNode::Project {
        input: source,
        columns,
    } = input
    {
        if let Ok(src) = compile_node(source, ctx) {
            let compiled_columns = compile_project_columns(columns, &src, ctx);
            if let Ok((exprs, names)) = compiled_columns {
                if let Ok((sorted, _extra)) = sort_with_keys(src, keys, ctx) {
                    return Ok(CompiledNode {
                        plan: Plan::Project {
                            input: Box::new(sorted),
                            exprs,
                        },
                        columns: names,
                        computed: Vec::new(),
                        qualified: false,
                    });
                }
            }
        }
    }
    let inner = compile_node(input, ctx)?;
    let width = inner.columns.len();
    let columns = inner.columns.clone();
    let computed = inner.computed.clone();
    let qualified = inner.qualified;
    let (sorted, extra) = sort_with_keys(inner, keys, ctx)?;
    let plan = if extra == 0 {
        sorted
    } else {
        let exprs = (0..width).map(|idx| Expr::Column(idx)).collect();
        Plan::Project {
            input: Box::new(sorted),
            exprs,
        }
    };
    Ok(CompiledNode {
        plan,
        columns,
        computed,
        qualified,
    })
}

/// Sort `base` rows by `keys`. Keys that resolve to an output column (or a
/// computed group/aggregate binding) sort directly; any other key expression
/// is evaluated into appended columns before sorting, and the caller drops
/// those extras.
fn sort_with_keys(
    base: CompiledNode,
    keys: &[PlanOrderKey],
    ctx: &CompileCtx,
) -> Result<(Plan, usize), ExecError> {
    let width = base.columns.len();
    let mut sort_keys = Vec::with_capacity(keys.len());
    let mut extra_exprs: Vec<Expr> = Vec::new();
    {
        let scope = base.scope();
        for key in keys {
            if let Some(idx) = lookup_computed(&key.expr, scope.computed) {
                sort_keys.push((idx, key.desc));
                continue;
            }
            if let PlanExpr::Column(name) = &key.expr {
                let idx = resolve_column_or_rowid(scope.columns, name)?;
                sort_keys.push((idx, key.desc));
                continue;
            }
            let expr = compile_expr_in(&key.expr, &scope, ctx)?;
            sort_keys.push((width + extra_exprs.len(), key.desc));
            extra_exprs.push(expr);
        }
    }
    let extra = extra_exprs.len();
    let sorted = if extra == 0 {
        Plan::Sort {
            input: Box::new(base.plan),
            keys: sort_keys,
        }
    } else {
        let mut exprs: Vec<Expr> = (0..width).map(|idx| Expr::Column(idx)).collect();
        exprs.extend(extra_exprs);
        Plan::Sort {
            input: Box::new(Plan::Project {
                input: Box::new(base.plan),
                exprs,
            }),
            keys: sort_keys,
        }
    };
    Ok((sorted, extra))
}

pub(crate) fn compile_expr(expr: &PlanExpr, layout: &[Option<String>]) -> Result<Expr, ExecError> {
    let scope = Scope {
        columns: layout,
        computed: &[],
    };
    let catalog = Catalog::new();
    let ctx = CompileCtx {
        catalog: &catalog,
        ctes: BTreeMap::new(),
        views: Vec::new(),
        allow_rowid: false,
        fts_aux: false,
        param_count: Rc::new(Cell::new(0)),
        outer_columns: None,
    };
    compile_expr_in(expr, &scope, &ctx)
}

fn nested_compile_ctx<'a>(ctx: &CompileCtx<'a>, scope: &Scope<'_>) -> CompileCtx<'a> {
    let mut nested = ctx.clone();
    nested.outer_columns = Some(scope.columns.to_vec());
    nested
}

fn resolve_outer_column(ctx: &CompileCtx, name: &str) -> Option<usize> {
    let columns = ctx.outer_columns.as_ref()?;
    if let Some(idx) = columns
        .iter()
        .position(|column| column.as_deref() == Some(name))
    {
        return Some(idx);
    }
    let suffix = name.rsplit('.').next().unwrap_or(name);
    let matches: Vec<usize> = columns
        .iter()
        .enumerate()
        .filter(|(_, column)| {
            column
                .as_deref()
                .map(|column| column == suffix || column.ends_with(&format!(".{suffix}")))
                .unwrap_or(false)
        })
        .map(|(idx, _)| idx)
        .collect();
    if matches.len() == 1 {
        Some(matches[0])
    } else {
        None
    }
}

fn compile_expr_in(expr: &PlanExpr, scope: &Scope<'_>, ctx: &CompileCtx) -> Result<Expr, ExecError> {
    if let Some(idx) = lookup_computed(expr, scope.computed) {
        return Ok(Expr::Column(idx));
    }
    match expr {
        PlanExpr::Literal(value) => Ok(Expr::Literal(convert_value(value)?)),
        PlanExpr::Param(name) => {
            if name == "?" {
                let index = ctx.param_count.get() + 1;
                ctx.param_count.set(index);
                Ok(Expr::Param(format!("?{index}")))
            } else {
                if let Some(rest) = name.strip_prefix('?') {
                    if let Ok(index) = rest.parse::<usize>() {
                        if index > ctx.param_count.get() {
                            ctx.param_count.set(index);
                        }
                    }
                }
                Ok(Expr::Param(name.clone()))
            }
        }
        PlanExpr::Exists { plan } => {
            let nested = nested_compile_ctx(ctx, scope);
            let compiled = compile_node(plan, &nested)?;
            Ok(Expr::Exists(Box::new(compiled.plan)))
        }
        PlanExpr::InSubquery {
            expr,
            plan,
            negated,
        } => {
            let nested = nested_compile_ctx(ctx, scope);
            let compiled = compile_node(plan, &nested)?;
            if compiled.columns.len() != 1 {
                return Err(ExecError::SubselectColumns {
                    expected: 1,
                    found: compiled.columns.len(),
                });
            }
            Ok(Expr::InSubquery {
                expr: Box::new(compile_expr_in(expr, scope, ctx)?),
                plan: Box::new(compiled.plan),
                negated: *negated,
            })
        }
        PlanExpr::ScalarSubquery(plan) => {
            let nested = nested_compile_ctx(ctx, scope);
            let compiled = compile_node(plan, &nested)?;
            Ok(Expr::ScalarSubquery(Box::new(compiled.plan)))
        }
        PlanExpr::OuterColumn(name) => {
            let idx = resolve_outer_column(ctx, name)
                .ok_or_else(|| ExecError::UnknownColumn(name.clone()))?;
            Ok(Expr::Outer(idx))
        }
        PlanExpr::RowInSubquery {
            exprs,
            plan,
            negated,
        } => {
            let nested = nested_compile_ctx(ctx, scope);
            let compiled = compile_node(plan, &nested)?;
            if compiled.columns.len() != exprs.len() {
                return Err(ExecError::SubselectColumns {
                    expected: exprs.len(),
                    found: compiled.columns.len(),
                });
            }
            let exprs = exprs
                .iter()
                .map(|expr| compile_expr_in(expr, scope, ctx))
                .collect::<Result<Vec<_>, _>>()?;
            Ok(Expr::RowInSubquery {
                exprs,
                plan: Box::new(compiled.plan),
                negated: *negated,
            })
        }
        PlanExpr::Column(name) => {
            match resolve_column_or_rowid(scope.columns, name) {
                Ok(idx) => Ok(Expr::Column(idx)),
                Err(ExecError::UnknownColumn(what)) => {
                    // A qualified reference (`t.col`) lowered from this
                    // query's own FROM source resolves only in this scope:
                    // outer references lower to `OuterColumn`, so a missing
                    // inner column is an error, never a same-named column
                    // from an enclosing query (job 00001199).
                    if let Some((_, suffix)) = name.split_once('.') {
                        if is_rowid_name(name) {
                            if let Some(idx) = scope
                                .columns
                                .iter()
                                .position(|column| column.as_deref() == Some(IMPLICIT_ROWID))
                            {
                                return Ok(Expr::Column(idx));
                            }
                        }
                        let mut matches = scope.columns.iter().enumerate().filter_map(|(idx, column)| {
                            let column = column.as_deref()?;
                            (base_name(column) == suffix).then_some(idx)
                        });
                        match (matches.next(), matches.next()) {
                            (Some(idx), None) => return Ok(Expr::Column(idx)),
                            (Some(_), Some(_)) => {
                                return Err(ExecError::AmbiguousColumn(name.clone()))
                            }
                            _ => return Err(ExecError::UnknownColumn(name.clone())),
                        }
                    }
                    match resolve_outer_column(ctx, name) {
                        Some(idx) => Ok(Expr::Outer(idx)),
                        None => Err(ExecError::UnknownColumn(what)),
                    }
                }
                Err(other) => Err(other),
            }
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
                Box::new(compile_expr_in(left, scope, ctx)?),
                op,
                Box::new(compile_expr_in(right, scope, ctx)?),
            ))
        }
        PlanExpr::Unary { op, expr } => {
            let inner = compile_expr_in(expr, scope, ctx)?;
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
            when: Box::new(compile_expr_in(when, scope, ctx)?),
            then: Box::new(compile_expr_in(then, scope, ctx)?),
            otherwise: Box::new(compile_expr_in(otherwise, scope, ctx)?),
        }),
        PlanExpr::Cast { expr, type_name } => Ok(Expr::Cast(
            Box::new(compile_expr_in(expr, scope, ctx)?),
            type_name.clone(),
        )),
        PlanExpr::Collate { expr, collation } => {
            let inner = compile_expr_in(expr, scope, ctx)?;
            if collation.eq_ignore_ascii_case("NOCASE") {
                Ok(Expr::Nocase(Box::new(inner)))
            } else {
                Err(ExecError::UnsupportedPlan(format!(
                    "COLLATE {collation} (only BINARY and NOCASE are executable)"
                )))
            }
        }
        PlanExpr::Function {
            name,
            args,
            distinct,
        } => {
            let lower_name = name.to_ascii_lowercase();
            if matches!(lower_name.as_str(), "bm25" | "snippet" | "highlight") {
                return compile_fts_function(&lower_name, args, scope);
            }
            if *distinct {
                return Err(ExecError::UnsupportedPlan(format!(
                    "DISTINCT function {name}"
                )));
            }
            if is_aggregate_name(name) {
                // SQLite's min()/max() are scalar functions with two or more
                // arguments (job 00001293); only the one-argument form is the
                // aggregate that needs an Aggregate plan node.
                let variadic_scalar =
                    matches!(lower_name.as_str(), "min" | "max") && args.len() >= 2;
                if !variadic_scalar {
                    return Err(ExecError::UnsupportedPlan(format!(
                        "aggregate function {name} needs an Aggregate plan node"
                    )));
                }
            }
            let args = args
                .iter()
                .map(|arg| compile_expr_in(arg, scope, ctx))
                .collect::<Result<Vec<_>, _>>()?;
            Ok(Expr::Func(name.clone(), args))
        }
        PlanExpr::Window { name, .. } => Err(ExecError::UnsupportedPlan(format!(
            "window function {name} OVER outside a window projection"
        ))),
        PlanExpr::Aggregate { kind, .. } => Err(ExecError::UnsupportedPlan(format!(
            "aggregate {} outside an Aggregate plan node",
            agg_kind_name(*kind)
        ))),
        PlanExpr::PathExtract { .. } => Err(ExecError::UnsupportedPlan(
            "document path extraction".to_string(),
        )),
        PlanExpr::Search { .. } => Err(ExecError::UnsupportedPlan(
            "search expression".to_string(),
        )),
        PlanExpr::Wildcard => Err(ExecError::UnsupportedPlan(
            "wildcard outside a result column".to_string(),
        )),
    }
}

/// Hidden search-column prefix carrying `table\0query` for FTS5 auxiliary
/// functions; `compile_search` appends it when the query uses `bm25()`,
/// `snippet()` or `highlight()`.
const IMPLICIT_FTS_RANK: &str = "jawnql_fts_rank";

fn fts_rank_scope(scope: &Scope<'_>) -> Option<(usize, String, String)> {
    let needle = format!("\0{IMPLICIT_FTS_RANK}");
    for (idx, column) in scope.columns.iter().enumerate() {
        if let Some(name) = column.as_deref() {
            if let Some(at) = name.find(&needle) {
                let rest = &name[at + needle.len()..];
                let (table, query) = rest.split_once('\0').unwrap_or((rest, ""));
                return Some((idx, table.to_string(), query.to_string()));
            }
        }
    }
    None
}

/// The hidden rowid column of the searched FTS table inside a scope (a join
/// qualifies the hidden column with the source table name).
fn fts_rowid_scope(scope: &Scope<'_>, table: &str) -> Option<usize> {
    let qualified = format!("{table}.{IMPLICIT_ROWID}");
    if let Some(idx) = scope
        .columns
        .iter()
        .position(|column| column.as_deref() == Some(qualified.as_str()))
    {
        return Some(idx);
    }
    let exact: Vec<usize> = scope
        .columns
        .iter()
        .enumerate()
        .filter_map(|(idx, column)| (column.as_deref() == Some(IMPLICIT_ROWID)).then_some(idx))
        .collect();
    if exact.len() == 1 {
        return Some(exact[0]);
    }
    let suffix = format!(".{IMPLICIT_ROWID}");
    let matches: Vec<usize> = scope
        .columns
        .iter()
        .enumerate()
        .filter_map(|(idx, column)| {
            column
                .as_deref()
                .filter(|candidate| candidate.ends_with(&suffix))
                .map(|_| idx)
        })
        .collect();
    if matches.len() == 1 {
        Some(matches[0])
    } else {
        None
    }
}

fn fts_literal_string(expr: &PlanExpr) -> Result<String, ExecError> {
    match expr {
        PlanExpr::Literal(PlanValue::Text(text)) => Ok(text.clone()),
        PlanExpr::Literal(PlanValue::Int(value)) => Ok(value.to_string()),
        _ => Err(ExecError::UnsupportedPlan(
            "FTS5 function text argument must be a constant".to_string(),
        )),
    }
}

fn fts_literal_i64(expr: &PlanExpr) -> Result<i64, ExecError> {
    match expr {
        PlanExpr::Literal(PlanValue::Int(value)) => Ok(*value),
        PlanExpr::Literal(PlanValue::Float(value)) => Ok(*value as i64),
        PlanExpr::Literal(PlanValue::Text(text)) => text.parse::<i64>().map_err(|_| {
            ExecError::UnsupportedPlan("FTS5 function integer argument must be a constant".to_string())
        }),
        _ => Err(ExecError::UnsupportedPlan(
            "FTS5 function integer argument must be a constant".to_string(),
        )),
    }
}

fn compile_fts_function(
    name: &str,
    args: &[PlanExpr],
    scope: &Scope<'_>,
) -> Result<Expr, ExecError> {
    let Some((rank_idx, table, query)) = fts_rank_scope(scope) else {
        return Err(ExecError::UnsupportedPlan(format!(
            "{name}() needs an FTS5 MATCH over its table"
        )));
    };
    let Some(PlanExpr::Column(first)) = args.first() else {
        return Err(ExecError::UnsupportedPlan(format!(
            "{name}() takes the FTS5 table name first"
        )));
    };
    if !first.eq_ignore_ascii_case(&table) {
        return Err(ExecError::UnsupportedPlan(format!(
            "{name}({first}) does not name the searched FTS5 table {table}"
        )));
    }
    if name == "bm25" {
        if args.len() != 1 {
            return Err(ExecError::UnsupportedPlan(
                "bm25() takes one FTS5 table argument".to_string(),
            ));
        }
        return Ok(Expr::Column(rank_idx));
    }
    let Some(rowid_idx) = fts_rowid_scope(scope, &table) else {
        return Err(ExecError::UnsupportedPlan(format!(
            "{name}() needs the matched content rowid"
        )));
    };
    let rest = &args[1..];
    let highlight = name == "highlight";
    let max_args = if highlight { 3 } else { 5 };
    if rest.len() > max_args {
        return Err(ExecError::UnsupportedPlan(format!(
            "{name}() takes too many arguments"
        )));
    }
    let column = rest.first().map(fts_literal_i64).transpose()?.unwrap_or(0);
    let before = rest
        .get(1)
        .map(fts_literal_string)
        .transpose()?
        .unwrap_or_else(|| "<b>".to_string());
    let after = rest
        .get(2)
        .map(fts_literal_string)
        .transpose()?
        .unwrap_or_else(|| "</b>".to_string());
    let ellipsis = rest
        .get(3)
        .map(fts_literal_string)
        .transpose()?
        .unwrap_or_else(|| "...".to_string());
    let tokens = rest.get(4).map(fts_literal_i64).transpose()?.unwrap_or(15);
    Ok(Expr::FtsSnippet {
        table,
        query,
        rowid: Box::new(Expr::Column(rowid_idx)),
        column,
        before,
        after,
        ellipsis,
        tokens,
        highlight,
    })
}

fn lookup_computed(expr: &PlanExpr, computed: &[(PlanExpr, usize)]) -> Option<usize> {
    computed
        .iter()
        .find(|(candidate, _)| candidate == expr)
        .map(|(_, idx)| *idx)
}

fn contains_plan_aggregate(expr: &PlanExpr) -> bool {
    match expr {
        PlanExpr::Aggregate { .. } => true,
        PlanExpr::PathExtract { doc, .. } => contains_plan_aggregate(doc),
        PlanExpr::Binary { left, right, .. } => {
            contains_plan_aggregate(left) || contains_plan_aggregate(right)
        }
        PlanExpr::Unary { expr, .. } => contains_plan_aggregate(expr),
        PlanExpr::Case {
            when,
            then,
            otherwise,
        } => {
            contains_plan_aggregate(when)
                || contains_plan_aggregate(then)
                || contains_plan_aggregate(otherwise)
        }
        PlanExpr::Cast { expr, .. } => contains_plan_aggregate(expr),
        PlanExpr::Collate { expr, .. } => contains_plan_aggregate(expr),
        PlanExpr::Window { .. } => false,
        PlanExpr::Function { args, .. } => args.iter().any(contains_plan_aggregate),
        PlanExpr::Literal(_) | PlanExpr::Column(_) | PlanExpr::Wildcard | PlanExpr::Search { .. } | PlanExpr::Param(_) | PlanExpr::OuterColumn(_) => false,
        PlanExpr::Exists { plan } | PlanExpr::ScalarSubquery(plan) => plan_contains_aggregate(plan),
        PlanExpr::InSubquery { expr, plan, .. } => {
            contains_plan_aggregate(expr) || plan_contains_aggregate(plan)
        }
        PlanExpr::RowInSubquery { exprs, plan, .. } => {
            exprs.iter().any(contains_plan_aggregate) || plan_contains_aggregate(plan)
        }
    }
}

fn plan_contains_aggregate(plan: &PlanNode) -> bool {
    match plan {
        PlanNode::Aggregate { .. } => true,
        PlanNode::ValueRows { rows, .. } => rows.iter().flatten().any(contains_plan_aggregate),
        PlanNode::Scan { .. } | PlanNode::Values { .. } | PlanNode::Pragma { .. } => false,
        PlanNode::Filter { input, predicate } => {
            plan_contains_aggregate(input) || contains_plan_aggregate(predicate)
        }
        PlanNode::Project { input, columns } => {
            plan_contains_aggregate(input) || columns.iter().any(contains_plan_aggregate)
        }
        PlanNode::Join { left, right, on, .. } => {
            plan_contains_aggregate(left)
                || plan_contains_aggregate(right)
                || contains_plan_aggregate(on)
        }
        PlanNode::Order { input, keys } => {
            plan_contains_aggregate(input) || keys.iter().any(|key| contains_plan_aggregate(&key.expr))
        }
        PlanNode::Distinct { input } => plan_contains_aggregate(input),
        PlanNode::Limit { input, .. }
        | PlanNode::PathExtract { input, .. }
        | PlanNode::Search { input, .. } => plan_contains_aggregate(input),
        PlanNode::With { ctes, body } => {
            ctes.iter().any(|(_, _, plan)| plan_contains_aggregate(plan))
                || plan_contains_aggregate(body)
        }
        PlanNode::Compound { left, right, .. } => {
            plan_contains_aggregate(left) || plan_contains_aggregate(right)
        }
        _ => false,
    }
}

fn agg_kind_name(kind: AggKind) -> &'static str {
    match kind {
        AggKind::Count => "count",
        AggKind::Sum => "sum",
        AggKind::Avg => "avg",
        AggKind::Min => "min",
        AggKind::Max => "max",
        AggKind::GroupConcat => "group_concat",
        AggKind::CountDistinct => "count_distinct",
    }
}

fn qualify_source(
    node: &PlanNode,
    compiled: &mut CompiledNode,
    taken: &mut Vec<String>,
) -> Result<(), ExecError> {
    if compiled.qualified {
        return Ok(());
    }
    let table = source_table_name(node).ok_or_else(|| {
        ExecError::UnsupportedPlan("join input is not a table scan".to_string())
    })?;
    let prefix = next_qualifier(table, taken);
    for column in &mut compiled.columns {
        if let Some(name) = column {
            *name = format!("{prefix}.{name}");
        }
    }
    taken.push(prefix);
    compiled.qualified = true;
    Ok(())
}

fn source_table_name(node: &PlanNode) -> Option<&str> {
    match node {
        PlanNode::Scan { table, .. } => Some(table.as_str()),
        PlanNode::IndexLookup { table, .. } => Some(table.as_str()),
        PlanNode::JsonEach { alias, .. } => Some(alias.as_str()),
        PlanNode::Search { input, .. } => source_table_name(input),
        PlanNode::Filter { input, .. } => source_table_name(input),
        _ => None,
    }
}

fn used_prefixes(columns: &[Option<String>]) -> Vec<String> {
    let mut prefixes: Vec<String> = Vec::new();
    for column in columns.iter().flatten() {
        if column.starts_with('\0') {
            continue;
        }
        if let Some((prefix, _)) = column.split_once('.') {
            if !prefixes.iter().any(|existing| existing == prefix) {
                prefixes.push(prefix.to_string());
            }
        }
    }
    prefixes
}

fn next_qualifier(table: &str, taken: &[String]) -> String {
    let repeats = format!("{table}#");
    let occurrences = taken
        .iter()
        .filter(|prefix| *prefix == table || prefix.starts_with(&repeats))
        .count();
    if occurrences == 0 {
        table.to_string()
    } else {
        format!("{table}#{}", occurrences + 1)
    }
}

/// When the ON predicate is a plain cross-side column equality, use the
/// executor's equality hash join; otherwise the nested-loop join evaluates
/// the full predicate.
fn hash_join_keys(predicate: &Expr, left_width: usize, right_width: usize) -> Option<(usize, usize)> {
    let Expr::Binary(left, BinOp::Eq, right) = predicate else {
        return None;
    };
    let (Expr::Column(a), Expr::Column(b)) = (&**left, &**right) else {
        return None;
    };
    let right_range = left_width..left_width + right_width;
    if *a < left_width && right_range.contains(b) {
        Some((*a, b - left_width))
    } else if *b < left_width && right_range.contains(a) {
        Some((*b, a - left_width))
    } else {
        None
    }
}

/// Split an ANDed join predicate into the first cross-side column equality
/// (the hash join key) and the remaining conjuncts (applied as a Filter over
/// the joined rows). `None` when the predicate is a single conjunct or has no
/// cross-side column equality.
fn split_hash_join(
    predicate: &Expr,
    left_width: usize,
    right_width: usize,
) -> Option<(usize, usize, Option<Expr>)> {
    fn collect<'a>(expr: &'a Expr, out: &mut Vec<&'a Expr>) {
        match expr {
            Expr::Binary(left, BinOp::And, right) => {
                collect(left, out);
                collect(right, out);
            }
            other => out.push(other),
        }
    }
    let mut conjuncts = Vec::new();
    collect(predicate, &mut conjuncts);
    if conjuncts.len() < 2 {
        return None;
    }
    let key_index = conjuncts
        .iter()
        .position(|conjunct| hash_join_keys(conjunct, left_width, right_width).is_some())?;
    let (left_key, right_key) = hash_join_keys(conjuncts[key_index], left_width, right_width)?;
    let mut residual: Option<Expr> = None;
    for (idx, conjunct) in conjuncts.iter().enumerate() {
        if idx == key_index {
            continue;
        }
        residual = Some(match residual {
            Some(existing) => Expr::Binary(
                Box::new(existing),
                BinOp::And,
                Box::new((*conjunct).clone()),
            ),
            None => (*conjunct).clone(),
        });
    }
    Some((left_key, right_key, residual))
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
    resolve_column(layout, column)
}

fn combine_and(left: Option<Expr>, right: Expr) -> Expr {
    match left {
        Some(left) => Expr::Binary(Box::new(left), BinOp::And, Box::new(right)),
        None => right,
    }
}

fn output_name(expr: &PlanExpr) -> Option<String> {
    match expr {
        PlanExpr::Column(name) => Some(base_name(name).to_string()),
        _ => None,
    }
}

fn column_key(expr: &PlanExpr) -> Option<String> {
    match expr {
        PlanExpr::Column(name) => Some(name.clone()),
        _ => None,
    }
}

fn base_name(name: &str) -> &str {
    name.rsplit('.').next().unwrap_or(name)
}

fn resolve_column(layout: &[Option<String>], name: &str) -> Result<usize, ExecError> {
    if let Some(idx) = layout.iter().position(|column| column.as_deref() == Some(name)) {
        return Ok(idx);
    }
    if !name.contains('.') {
        let mut matches = layout.iter().enumerate().filter_map(|(idx, column)| {
            let column = column.as_deref()?;
            let base = base_name(column);
            (base == name).then_some(idx)
        });
        match (matches.next(), matches.next()) {
            (Some(idx), None) => return Ok(idx),
            (Some(_), Some(_)) => return Err(ExecError::AmbiguousColumn(name.to_string())),
            _ => {}
        }
    }
    Err(ExecError::UnknownColumn(name.to_string()))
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
        PlanNode::Compound { .. } => "compound",
        PlanNode::With { .. } => "with",
        PlanNode::Values { .. } => "values",
        PlanNode::ValueRows { .. } => "values",
        PlanNode::Pragma { .. } => "pragma",
        PlanNode::IndexLookup { .. } => "index lookup",
        PlanNode::Filter { .. } => "filter",
        PlanNode::Project { .. } => "project",
        PlanNode::PathExtract { .. } => "path extract",
        PlanNode::Join { .. } => "join",
        PlanNode::JsonEach { .. } => "json_each",
        PlanNode::Aggregate { .. } => "aggregate",
        PlanNode::Distinct { .. } => "distinct",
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
        catalog
            .create_index(PlanIndexDef {
                name: "items_ab".to_string(),
                table: "items".to_string(),
                columns: vec!["a".to_string(), "b".to_string()],
                descending: vec![false, false],
                collations: vec![None, None],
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

    fn orders() -> Table {
        Table::new(
            "orders",
            &["oid", "user_id", "total"],
            vec![
                vec![Value::Int(10), Value::Int(1), Value::Int(50)],
                vec![Value::Int(11), Value::Int(1), Value::Real(25.0)],
                vec![Value::Int(12), Value::Int(3), Value::Int(9)],
            ],
        )
        .unwrap()
    }

    fn run(sql: &str, tables: &[Table]) -> Vec<Vec<Value>> {
        let statement = jawnql_sql_parser::parse_statement(sql).unwrap();
        let plan = jawnql_planner::lowering::lower_statement(&statement).unwrap();
        let compiled = compile_plan(&plan, &catalog()).unwrap();
        execute(&compiled.plan, tables).unwrap()
    }

    #[test]
    fn schema_qualified_from_tables_run_like_unqualified() {
        // job 00001297: `main.` and `temp.` FROM qualifiers resolve to the
        // catalog table and return the same rows.
        let tables = [users(), orders()];
        let plain = run("select name from users where city = 'lyon' order by name", &tables);
        assert_eq!(
            run("select name from main.users where city = 'lyon' order by name", &tables),
            plain
        );
        assert_eq!(
            run("select name from temp.users where city = 'lyon' order by name", &tables),
            plain
        );
        assert_eq!(
            run(
                "select u.name from main.users u join temp.orders o on o.user_id = u.id order by u.name, o.oid",
                &tables,
            ),
            run(
                "select u.name from users u join orders o on o.user_id = u.id order by u.name, o.oid",
                &tables,
            )
        );
        assert_eq!(run("select count(*) from main.users", &tables), vec![vec![Value::Int(4)]]);
    }

    #[test]
    fn indexed_by_hint_is_accepted_and_ignored() {
        // job 00001296: `INDEXED BY name` / `NOT INDEXED` is a planner hint;
        // jawnql accepts it and returns the same rows as without it
        // (Appointment.pm, Log.pm and Usual.pm use the hint on appointments).
        let tables = [users(), orders()];
        let plain = run("select name from users where city = 'lyon' order by name", &tables);
        assert_eq!(
            run("select name from users indexed by users_city where city = 'lyon' order by name", &tables),
            plain
        );
        assert_eq!(
            run("select name from users not indexed where city = 'lyon' order by name", &tables),
            plain
        );
        assert_eq!(
            run(
                "select u.name, o.total from users u indexed by users_id join orders o indexed by orders_user on o.user_id = u.id order by u.name, o.total",
                &tables,
            ),
            run(
                "select u.name, o.total from users u join orders o on o.user_id = u.id order by u.name, o.total",
                &tables,
            )
        );
        // The Appointment.pm shape: cast projection + hint + where + order.
        let rows = run(
            "select cast(age as integer) as ts from users indexed by idx_users_age where age > 20 order by ts",
            &tables,
        );
        assert_eq!(rows.len(), 2);
    }

    #[test]
    fn limit_over_sort_streams_top_n_with_stable_ties() {
        // Streaming top-N (job 00000962): only the winning rows are
        // projected, and equal sort keys keep scan order, exactly like
        // the stable full sort it replaces.
        let rows = run(
            "select name from users where age > 20 order by age desc limit 1 offset 1",
            &[users()],
        );
        assert_eq!(rows, vec![vec![t("amy")]]);
        let rows = run("select name from users order by city limit 3", &[users()]);
        assert_eq!(rows, vec![vec![t("amy")], vec![t("bo")], vec![t("cy")]]);
        let rows = run(
            "select name, age from users where city = 'lyon' order by age limit 2",
            &[users()],
        );
        assert_eq!(
            rows,
            vec![vec![t("bo"), Value::Int(17)], vec![t("amy"), Value::Int(34)]]
        );
    }

    #[test]
    fn limit_minus_one_keeps_every_row_after_the_offset() {
        // Job 00001282: SQLite reads `LIMIT -1` as no upper bound while still
        // applying OFFSET (EvaluationHistory.pm's `limit -1 offset ?`), and a
        // negative OFFSET is treated as zero.
        let all = run("select name from users order by age limit -1", &[users()]);
        assert_eq!(all.len(), 4);
        let offset = run(
            "select name from users order by age limit -1 offset 1",
            &[users()],
        );
        assert_eq!(offset.len(), 3);
        assert_eq!(offset[0], vec![t("bo")]);
        let neg_offset = run(
            "select name from users order by age limit -1 offset -3",
            &[users()],
        );
        assert_eq!(neg_offset, all);
        // The unbounded scan path (no ORDER BY) also honours OFFSET.
        let scan = run("select name from users limit -1 offset 2", &[users()]);
        assert_eq!(scan.len(), 2);
        let capped = run("select name from users limit +2", &[users()]);
        assert_eq!(capped.len(), 2);
    }

    #[test]
    fn variadic_max_and_min_execute_like_sqlite() {
        // Job 00001293: two-argument max()/min() are scalar functions, not
        // the one-argument aggregate.
        let rows = run(
            "select max(a, 5), min(b, 4), max(c, 'zz') from items where c = 'v'",
            &[items()],
        );
        assert_eq!(
            rows,
            vec![vec![Value::Int(8), Value::Int(4), t("zz")]]
        );
        let rows = run(
            "select c, max(b, 4), min(b, 4) from items order by b, c",
            &[items()],
        );
        assert_eq!(
            rows,
            vec![
                vec![t("y"), Value::Int(4), Value::Int(2)],
                vec![t("x"), Value::Int(4), Value::Int(3)],
                vec![t("tool"), Value::Int(4), Value::Int(4)],
                vec![t("v"), Value::Int(4), Value::Int(4)],
                vec![t("z"), Value::Int(9), Value::Int(4)],
                vec![t("w"), Value::Int(10), Value::Int(4)],
            ]
        );
        // NULL in any argument makes the scalar result NULL.
        let rows = run(
            "select max(age, 10), min(age, 10) from users where name = 'di'",
            &[users()],
        );
        assert_eq!(rows, vec![vec![Value::Null, Value::Null]]);
        // The one-argument forms stay aggregates.
        let rows = run("select max(b), min(b) from items", &[items()]);
        assert_eq!(rows, vec![vec![Value::Int(10), Value::Int(2)]]);
    }

    #[test]
    fn streaming_count_and_like_prefix() {
        // count(*) streams over the borrowed scan (no row clones), and
        // the LIKE literal-prefix fast reject keeps full-match semantics.
        let rows = run("select count(*) from users where city = 'oslo'", &[users()]);
        assert_eq!(rows, vec![vec![Value::Int(2)]]);
        let rows = run("select count(*) from users", &[users()]);
        assert_eq!(rows, vec![vec![Value::Int(4)]]);
        let rows = run("select name from users where name like 'a%'", &[users()]);
        assert_eq!(rows, vec![vec![t("amy")]]);
        let rows = run("select name from users where name like 'A%'", &[users()]);
        assert_eq!(rows, vec![vec![t("amy")]]);
    }

    #[test]
    fn seek_dispatch_preserves_order_and_reuses_cache() {
        // Index seek (job 00000962 index remainder): an equality seek
        // returns matches in scan order, the cached sorted index is
        // reused across executes on the same table, numeric equality
        // unifies Int/Real, and a range seek feeds the top-N heap.
        let shared = [users()];
        let rows = run("select name from users where city = 'oslo'", &shared);
        assert_eq!(rows, vec![vec![t("cy")], vec![t("di")]]);
        let rows = run("select name from users where city = 'lyon'", &shared);
        assert_eq!(rows, vec![vec![t("amy")], vec![t("bo")]]);
        let rows = run("select name from users where age = 34.0", &shared);
        assert_eq!(rows, vec![vec![t("amy")]]);
        let rows = run(
            "select name from users where age >= 34 order by age desc limit 1",
            &shared,
        );
        assert_eq!(rows, vec![vec![t("cy")]]);
        let rows = run("select name from users where age > 100", &shared);
        assert!(rows.is_empty());
        let rows = run("select count(*) from users where city = 'oslo'", &shared);
        assert_eq!(rows, vec![vec![Value::Int(2)]]);
    }

    #[test]
    fn seek_equality_then_sort_limit_over_items() {
        let shared = [items()];
        let rows = run("select c from items where a = 7 order by b limit 3", &shared);
        assert_eq!(rows, vec![vec![t("y")], vec![t("x")], vec![t("tool")]]);
        let rows = run("select c from items where a = 8", &shared);
        assert_eq!(rows, vec![vec![t("v")]]);
        // Sort without LIMIT goes through materialize_borrowed, which now
        // dispatches the same ordered equality seek.
        let rows = run("select name from users where city = 'oslo' order by age desc", &[users()]);
        assert_eq!(rows, vec![vec![t("cy")], vec![t("di")]]);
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
    fn compiles_inner_and_left_joins_through_the_planner() {
        // Equality ON with an extra conjunct: the nested-loop join evaluates
        // the whole predicate.
        let inner = run(
            "select u.name, o.total from users u join orders o on o.user_id = u.id and o.total >= 30 order by u.name",
            &[users(), orders()],
        );
        assert_eq!(inner, vec![vec![t("amy"), Value::Int(50)]]);

        // A simple cross-side equality takes the equality hash join; LEFT pads
        // unmatched left rows with NULLs.
        let left = run(
            "select u.name, o.total from users u left join orders o on u.id = o.user_id order by u.id",
            &[users(), orders()],
        );
        assert_eq!(
            left,
            vec![
                vec![t("amy"), Value::Int(50)],
                vec![t("amy"), Value::Real(25.0)],
                vec![t("bo"), Value::Null],
                vec![t("cy"), Value::Int(9)],
                vec![t("di"), Value::Null],
            ]
        );
    }

    #[test]
    fn self_join_qualifies_repeated_sources_and_refuses_ambiguity() {
        let rows = run(
            "select u.name, v.name from users u join users v on u.id = v.id where u.id = 1",
            &[users()],
        );
        assert_eq!(rows, vec![vec![t("amy"), t("amy")]]);

        let statement = jawnql_sql_parser::parse_statement(
            "select name from users u join users v on u.id = v.id",
        )
        .unwrap();
        let plan = jawnql_planner::lowering::lower_statement(&statement).unwrap();
        let error = compile_plan(&plan, &catalog()).unwrap_err();
        assert_eq!(error.code(), "EXEC_AMBIGUOUS_COLUMN");
    }

    #[test]
    fn group_by_aggregates_count_sum_avg_min_max_execute() {
        let rows = run(
            "select city, count(*), sum(age), avg(age), min(age), max(age) from users group by city order by city",
            &[users()],
        );
        assert_eq!(
            rows,
            vec![
                vec![
                    t("lyon"),
                    Value::Int(2),
                    Value::Int(51),
                    Value::Real(25.5),
                    Value::Int(17),
                    Value::Int(34),
                ],
                vec![
                    t("oslo"),
                    Value::Int(2),
                    Value::Int(52),
                    Value::Real(52.0),
                    Value::Int(52),
                    Value::Int(52),
                ],
            ]
        );
    }

    #[test]
    fn having_filters_groups_by_aggregate_expressions() {
        let rows = run(
            "select city, sum(age) from users group by city having sum(age) > 51",
            &[users()],
        );
        assert_eq!(rows, vec![vec![t("oslo"), Value::Int(52)]]);

        let rows = run(
            "select city, count(*) from users group by city having count(*) > 1 order by city",
            &[users()],
        );
        assert_eq!(
            rows,
            vec![
                vec![t("lyon"), Value::Int(2)],
                vec![t("oslo"), Value::Int(2)],
            ]
        );

        let rows = run(
            "select city, count(*) from users group by city having count(*) > 2",
            &[users()],
        );
        assert!(rows.is_empty());
    }

    #[test]
    fn having_resolves_nested_select_aliases() {
        let rows = run(
            "select city, count(*) as c from users group by city having c > 1 order by city",
            &[users()],
        );
        assert_eq!(
            rows,
            vec![
                vec![t("lyon"), Value::Int(2)],
                vec![t("oslo"), Value::Int(2)],
            ]
        );
        let rows = run(
            "select city, count(*) as c from users group by city having c > 1 and c < 2 order by city",
            &[users()],
        );
        assert!(rows.is_empty());
    }

    #[test]
    fn distinct_select_count_distinct_and_group_concat() {
        let rows = run("select distinct city from users order by city", &[users()]);
        assert_eq!(rows, vec![vec![t("lyon")], vec![t("oslo")]]);
        let rows = run("select count(distinct city) from users", &[users()]);
        assert_eq!(rows, vec![vec![Value::Int(2)]]);
        let rows = run("select count(distinct age) from users", &[users()]);
        assert_eq!(rows, vec![vec![Value::Int(3)]]);
        let rows = run(
            "select city, group_concat(name) from users group by city order by city",
            &[users()],
        );
        assert_eq!(
            rows,
            vec![
                vec![t("lyon"), t("amy,bo")],
                vec![t("oslo"), t("cy,di")],
            ]
        );
    }

    #[test]
    fn having_aggregate_comparison_does_not_borrow_base_column_affinity() {
        let events = Table::new(
            "events",
            &["app", "timestamp"],
            vec![
                vec![t("a"), t("10")],
                vec![t("a"), t("20")],
                vec![t("b"), t("30")],
            ],
        )
        .unwrap()
        .with_column_types(&["TEXT", "VARCHAR(25)"]);
        let mut cat = catalog();
        cat.create_table(PlanTableDef {
            name: "events".to_string(),
            columns: vec![
                PlanColumnDef {
                    name: "app".to_string(),
                    ty: "TEXT".to_string(),
                    nullable: true,
                },
                PlanColumnDef {
                    name: "timestamp".to_string(),
                    ty: "VARCHAR(25)".to_string(),
                    nullable: true,
                },
            ],
        })
        .unwrap();
        let statement = jawnql_sql_parser::parse_statement(
            "select app, count(*) as c from events where cast(timestamp as integer) >= 0 group by app having c >= 2 order by app",
        )
        .unwrap();
        let plan = jawnql_planner::lowering::lower_statement(&statement).unwrap();
        let compiled = compile_plan(&plan, &cat).unwrap();
        let rows = execute(&compiled.plan, &[events]).unwrap();
        assert_eq!(rows, vec![vec![t("a"), Value::Int(2)]]);
    }

    #[test]
    fn constant_select_cte_and_union_all() {
        let rows = run("select 1 as a union all select 2", &[]);
        assert_eq!(rows, vec![vec![Value::Int(1)], vec![Value::Int(2)]]);
        let rows = run("with x as (select 1 as a) select count(*) from x", &[]);
        assert_eq!(rows, vec![vec![Value::Int(1)]]);
    }

    #[test]
    fn group_by_and_order_by_aliases_substitute_select_expressions() {
        let rows = run(
            "select age / 10 as bucket, count(*) as c from users group by bucket order by bucket",
            &[users()],
        );
        assert_eq!(
            rows,
            vec![
                vec![Value::Null, Value::Int(1)],
                vec![Value::Int(1), Value::Int(1)],
                vec![Value::Int(3), Value::Int(1)],
                vec![Value::Int(5), Value::Int(1)],
            ]
        );
    }

    #[test]
    fn aggregates_run_over_joined_rows_and_the_whole_table_group() {
        let rows = run(
            "select u.city, count(*) from users u join orders o on u.id = o.user_id group by u.city order by u.city",
            &[users(), orders()],
        );
        assert_eq!(
            rows,
            vec![
                vec![t("lyon"), Value::Int(2)],
                vec![t("oslo"), Value::Int(1)],
            ]
        );

        // No GROUP BY on an empty aggregate yields one row (count 0, sum NULL).
        let rows = run(
            "select count(*), sum(age) from users where id > 99",
            &[users()],
        );
        assert_eq!(rows, vec![vec![Value::Int(0), Value::Null]]);
    }

    #[test]
    fn refuses_unsupported_plans_and_unknown_names() {
        let catalog = catalog();
        let path_extract = PlanNode::PathExtract {
            input: Box::new(PlanNode::scan("users")),
            path: "a.b".to_string(),
            alias: "ab".to_string(),
        };
        assert_eq!(
            compile_plan(&path_extract, &catalog).unwrap_err().code(),
            "EXEC_UNSUPPORTED_PLAN"
        );
        let delete = PlanNode::Delete {
            table: "users".to_string(),
            predicate: None,
            returning: Vec::new(),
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

    #[test]
    fn refuses_unsupported_join_and_aggregate_shapes() {
        let catalog = catalog();
        // RIGHT JOIN is refused at lowering.
        let right_join = jawnql_sql_parser::parse_statement(
            "select u.name from users u right join orders o on u.id = o.user_id",
        )
        .unwrap();
        assert!(jawnql_planner::lowering::lower_statement(&right_join).is_err());

        // DISTINCT aggregates other than count(distinct ...) and sum(*) are
        // still refused at lowering.
        let distinct_sum = jawnql_sql_parser::parse_statement(
            "select sum(distinct age) from users",
        )
        .unwrap();
        assert!(jawnql_planner::lowering::lower_statement(&distinct_sum).is_err());
        let star_sum = jawnql_sql_parser::parse_statement("select sum(*) from users").unwrap();
        assert!(jawnql_planner::lowering::lower_statement(&star_sum).is_err());

        // An aggregate expression outside an Aggregate node is refused.
        let direct = PlanNode::scan("users").project(vec![PlanExpr::Aggregate {
            kind: AggKind::Count,
            expr: Box::new(PlanExpr::lit(PlanValue::Int(1))),
        }]);
        assert_eq!(
            compile_plan(&direct, &catalog).unwrap_err().code(),
            "EXEC_UNSUPPORTED_PLAN"
        );

        // A bare non-grouped column above a GROUP BY follows SQLite's
        // bare-column rule: it takes its value from a row of the group
        // (first row; job 00001255); a name that is not in the input is
        // still an unknown column.
        let ungrouped = PlanNode::Aggregate {
            input: Box::new(PlanNode::scan("users")),
            group_by: vec![PlanExpr::col("city")],
            aggs: Vec::new(),
        }
        .project(vec![PlanExpr::col("age")]);
        let compiled = compile_plan(&ungrouped, &catalog).unwrap();
        assert_eq!(
            execute(&compiled.plan, &[users()]).unwrap(),
            vec![vec![Value::Int(34)], vec![Value::Int(52)]],
            "lyon's first row age 34 and oslo's first row age 52"
        );
        let unknown = PlanNode::Aggregate {
            input: Box::new(PlanNode::scan("users")),
            group_by: vec![PlanExpr::col("city")],
            aggs: Vec::new(),
        }
        .project(vec![PlanExpr::col("nope")]);
        assert_eq!(
            compile_plan(&unknown, &catalog).unwrap_err().code(),
            "EXEC_UNKNOWN_COLUMN"
        );
    }

    #[test]
    fn mixed_wildcard_result_columns_expand_in_place() {
        let catalog = catalog();
        // `rowid as _rowid, *` expands the wildcard after the expression and
        // never repeats the hidden implicit rowid column.
        let rows = run_sql(
            "select rowid as _rowid, * from users order by id limit 2",
            &catalog,
            &[users()],
        );
        assert_eq!(
            rows,
            vec![
                vec![Value::Int(1), Value::Int(1), t("amy"), Value::Int(34), t("lyon")],
                vec![Value::Int(2), Value::Int(2), t("bo"), Value::Int(17), t("lyon")],
            ]
        );
        // A wildcard in the middle of the list keeps its position.
        let rows = run_sql("select name, * from users where id = 2", &catalog, &[users()]);
        assert_eq!(
            rows,
            vec![vec![t("bo"), Value::Int(2), t("bo"), Value::Int(17), t("lyon")]]
        );
        // ORDER BY over a projected wildcard still sorts on the source row.
        let rows = run_sql(
            "select id, * from users order by age desc limit 1",
            &catalog,
            &[users()],
        );
        assert_eq!(
            rows,
            vec![vec![Value::Int(3), Value::Int(3), t("cy"), Value::Int(52), t("oslo")]]
        );
    }

    #[test]
    fn bare_non_grouped_column_beside_aggregate_uses_first_row_like_sqlite() {
        // job 00001255: `select app, sum(tokens_in + tokens_out) as tokens
        // from ai_spend` (no GROUP BY) failed with EXEC_UNKNOWN_COLUMN for
        // the bare column; SQLite's bare-column rule takes `app` from the
        // first row of the group.
        let mut catalog = Catalog::new();
        ddl(&mut catalog, "CREATE TABLE ai_spend (app TEXT, tokens_in INTEGER, tokens_out INTEGER)");
        let spend = Table::new(
            "ai_spend",
            &["app", "tokens_in", "tokens_out"],
            vec![
                vec![t("guide"), Value::Int(10), Value::Int(5)],
                vec![t("coding"), Value::Int(4), Value::Int(6)],
                vec![t("chat"), Value::Int(1), Value::Int(1)],
            ],
        )
        .unwrap();
        let rows = run_sql(
            "select app, sum(tokens_in + tokens_out) as tokens from ai_spend",
            &catalog,
            &[spend.clone()],
        );
        assert_eq!(
            rows,
            vec![vec![t("guide"), Value::Int(27)]],
            "one row: the bare column comes from the first row, sum over all rows"
        );

        // SQLite's same rule with GROUP BY: the first row of each group.
        let rows = run_sql(
            "select app, sum(tokens_in) as tokens from ai_spend group by app order by app",
            &catalog,
            &[spend],
        );
        assert_eq!(
            rows,
            vec![
                vec![t("chat"), Value::Int(1)],
                vec![t("coding"), Value::Int(4)],
                vec![t("guide"), Value::Int(10)],
            ]
        );
    }

    fn plan_sql(sql: &str) -> Result<PlanNode, String> {
        let statement = jawnql_sql_parser::parse_statement(sql).map_err(|error| format!("{error:?}"))?;
        jawnql_planner::lowering::lower_statement(&statement).map_err(|error| format!("{error:?}"))
    }

    #[test]
    fn window_row_number_and_count_over_execute_like_sqlite() {
        // job 00001286: ROW_NUMBER() and COUNT(*) OVER (PARTITION BY ...,
        // ORDER BY ...) execute with SQLite semantics.
        let mut catalog = catalog();
        catalog
            .create_table(PlanTableDef {
                name: "events".to_string(),
                columns: vec![
                    PlanColumnDef {
                        name: "app".to_string(),
                        ty: "TEXT".to_string(),
                        nullable: true,
                    },
                    PlanColumnDef {
                        name: "type".to_string(),
                        ty: "TEXT".to_string(),
                        nullable: true,
                    },
                    PlanColumnDef {
                        name: "ts".to_string(),
                        ty: "INTEGER".to_string(),
                        nullable: true,
                    },
                ],
            })
            .unwrap();
        let events = || {
            Table::new(
                "events",
                &["app", "type", "ts"],
                vec![
                    vec![t("a"), t("x"), Value::Int(3)],
                    vec![t("b"), t("x"), Value::Int(1)],
                    vec![t("c"), t("y"), Value::Int(2)],
                    vec![t("d"), t("x"), Value::Int(2)],
                ],
            )
            .unwrap()
        };
        // Input row order is kept; partitions order by ts desc.
        let rows = run_sql(
            "select app, row_number() over (partition by type order by ts desc) as rn from events",
            &catalog,
            &[events()],
        );
        assert_eq!(
            rows,
            vec![
                vec![t("a"), Value::Int(1)],
                vec![t("b"), Value::Int(3)],
                vec![t("c"), Value::Int(1)],
                vec![t("d"), Value::Int(2)],
            ]
        );
        // COUNT(*) OVER (PARTITION BY type) counts the partition.
        let rows = run_sql(
            "select app, count(*) over (partition by type) as c from events",
            &catalog,
            &[events()],
        );
        assert_eq!(
            rows,
            vec![
                vec![t("a"), Value::Int(3)],
                vec![t("b"), Value::Int(3)],
                vec![t("c"), Value::Int(1)],
                vec![t("d"), Value::Int(3)],
            ]
        );
        // ORDER BY the window alias (computed binding) and LIMIT.
        let rows = run_sql(
            "select app, row_number() over (partition by type order by ts desc) as rn from events order by rn, app limit 2",
            &catalog,
            &[events()],
        );
        assert_eq!(
            rows,
            vec![vec![t("a"), Value::Int(1)], vec![t("c"), Value::Int(1)]]
        );
        // COUNT(*) OVER with ORDER BY is SQLite's default RANGE frame: peers
        // share the running count.
        let rows = run_sql(
            "select app, count(*) over (partition by type order by ts) as c from events",
            &catalog,
            &[events()],
        );
        assert_eq!(
            rows,
            vec![
                vec![t("a"), Value::Int(3)],
                vec![t("b"), Value::Int(1)],
                vec![t("c"), Value::Int(1)],
                vec![t("d"), Value::Int(2)],
            ]
        );
        // Other window functions are refused by name at lowering.
        let err = plan_sql("select rank() over (order by ts) from events").unwrap_err();
        assert!(err.contains("window function rank OVER"), "{err}");
    }

    fn run_sql(sql: &str, catalog: &Catalog, tables: &[Table]) -> Vec<Vec<Value>> {
        let plan = plan_sql(sql).unwrap();
        let compiled = compile_plan(&plan, catalog).unwrap();
        execute(&compiled.plan, tables).unwrap()
    }

    fn ddl(catalog: &mut Catalog, sql: &str) {
        let statement = jawnql_sql_parser::parse_statement(sql).unwrap();
        jawnql_planner::lowering::apply_ddl(catalog, &statement).unwrap();
    }

    #[test]
    fn steps_daily_view_runs_json_each_cross_join_and_group_by() {
        let mut catalog = Catalog::new();
        ddl(
            &mut catalog,
            "CREATE TABLE appointments (uuid TEXT, app TEXT, pos TEXT, timestamp INTEGER, stop_timestamp INTEGER, measures TEXT)",
        );
        ddl(
            &mut catalog,
            "CREATE VIEW steps_daily AS SELECT date(cast(coalesce(json_extract(j.value, '$.timestamp'), json_extract(j.value, '$.ts'), a.timestamp) as integer) / 1000, 'unixepoch', 'localtime') AS day, sum(cast(json_extract(j.value, '$.steps') as integer)) AS steps, count(*) AS readings, max(cast(coalesce(json_extract(j.value, '$.timestamp'), json_extract(j.value, '$.ts'), a.timestamp) as integer)) AS last_ts FROM appointments a, json_each(a.measures) j WHERE a.measures is not null and length(a.measures) > 2 and json_valid(a.measures) and cast(coalesce(json_extract(j.value, '$.timestamp'), json_extract(j.value, '$.ts'), a.timestamp) as integer) between 946684800000 and 4102444800000 and json_extract(j.value, '$.steps') is not null GROUP BY day",
        );
        let appointments = Table::new(
            "appointments",
            &["uuid", "app", "pos", "timestamp", "stop_timestamp", "measures"],
            vec![
                vec![
                    t("a1"),
                    t("health"),
                    t("idea"),
                    Value::Int(1_700_000_000_000),
                    Value::Null,
                    t("[{\"steps\":10,\"timestamp\":1700000000000},{\"steps\":5,\"timestamp\":1700086400000}]"),
                ],
                vec![
                    t("a2"),
                    t("health"),
                    t("idea"),
                    Value::Int(1_700_000_000_000),
                    Value::Null,
                    t("{bad"),
                ],
                vec![
                    t("a3"),
                    t("health"),
                    t("idea"),
                    Value::Int(1_700_000_000_000),
                    Value::Null,
                    t("[]"),
                ],
            ],
        )
        .unwrap();
        let rows = run_sql("select count(*) from steps_daily", &catalog, &[appointments]);
        assert_eq!(rows, vec![vec![Value::Int(2)]]);
    }

    #[test]
    fn like_escape_and_collate_nocase_execute_like_sqlite() {
        // job 00001283: the Misc.pm LIKE ... ESCAPE statement and the
        // `collate nocase` people lookup the round-4 sweep found refused.
        let mut catalog = Catalog::new();
        ddl(
            &mut catalog,
            "CREATE TABLE settings (app TEXT, device TEXT, setting TEXT, value TEXT)",
        );
        ddl(
            &mut catalog,
            "CREATE TABLE people (id INTEGER, name TEXT)",
        );
        let settings = Table::new(
            "settings",
            &["app", "device", "setting", "value"],
            vec![
                vec![t("misc"), t("all"), t("workspace_desk_gap"), t("75")],
                vec![t("misc"), t("all"), t("workspace_desk_height"), t("900")],
                vec![t("misc"), t("all"), t("workspace_desk_width"), t("1440")],
                vec![t("misc"), t("all"), t("workspace_desk"), t("bare")],
                vec![
                    t("misc"),
                    t("all"),
                    t("workspace_desk_width"),
                    Value::Null,
                ],
                vec![t("misc"), t("all"), t("other"), t("z")],
            ],
        )
        .unwrap();
        // ESCAPE '\\' makes `\\_` a literal underscore: three rows carry the
        // workspace_desk_ prefix with a non-null value; the bare
        // workspace_desk and the NULL-valued row do not match.
        let rows = run_sql(
            r"select setting, value from settings where app = 'misc' and device = 'all' and setting like 'workspace\_desk\_%' escape '\' and value is not null order by setting",
            &catalog,
            &[settings.clone()],
        );
        assert_eq!(
            rows,
            vec![
                vec![t("workspace_desk_gap"), t("75")],
                vec![t("workspace_desk_height"), t("900")],
                vec![t("workspace_desk_width"), t("1440")],
            ]
        );
        // Without ESCAPE the underscores are wildcards and more rows match.
        let rows = run_sql(
            "select count(*) from settings where setting like 'workspace_desk_%' and value is not null",
            &catalog,
            &[settings.clone()],
        );
        assert_eq!(rows, vec![vec![Value::Int(3)]]);

        // SQLite: a NULL escape yields NULL (no row matches) and a
        // multi-character escape is an error.
        let rows = run_sql(
            r"select count(*) from settings where setting like 'workspace\_desk\_%' escape null",
            &catalog,
            &[settings.clone()],
        );
        assert_eq!(rows, vec![vec![Value::Int(0)]]);
        let statement = jawnql_sql_parser::parse_statement(
            "select setting from settings where setting like 'a' escape 'ab'",
        )
        .unwrap();
        let plan = jawnql_planner::lowering::lower_statement(&statement).unwrap();
        let compiled = compile_plan(&plan, &catalog).unwrap();
        let error = execute(&compiled.plan, &[settings]).unwrap_err();
        assert!(
            format!("{error:?}").contains("ESCAPE expression must be a single character"),
            "{error:?}"
        );

        let people = Table::new(
            "people",
            &["id", "name"],
            vec![
                vec![Value::Int(1), t("Testing")],
                vec![Value::Int(2), t("testing")],
                vec![Value::Int(3), t("TestingX")],
                vec![Value::Int(4), t("\u{c9}")],
            ],
        )
        .unwrap();
        // NOCASE folds ASCII letters only: Testing and testing match, the
        // non-ASCII letter does not.
        let rows = run_sql(
            "select count(*) from people where name = 'testing' collate nocase",
            &catalog,
            &[people.clone()],
        );
        assert_eq!(rows, vec![vec![Value::Int(2)]]);
        let rows = run_sql(
            "select count(*) from people where name = 'testing'",
            &catalog,
            &[people.clone()],
        );
        assert_eq!(rows, vec![vec![Value::Int(1)]]);
        let rows = run_sql(
            "select name from people order by name collate nocase, name",
            &catalog,
            &[people],
        );
        assert_eq!(
            rows,
            vec![
                vec![t("Testing")],
                vec![t("testing")],
                vec![t("TestingX")],
                vec![t("\u{c9}")],
            ]
        );

        // `col COLLATE NOCASE` keeps the column's TEXT affinity: SQLite
        // applies affinity before the collation, so the numeric literal 5 is
        // compared as the text '5'.
        ddl(
            &mut catalog,
            "CREATE TABLE nums (id INTEGER, s TEXT)",
        );
        let mut nums = Table::new(
            "nums",
            &["id", "s"],
            vec![
                vec![Value::Int(1), t("5")],
                vec![Value::Int(2), t("5X")],
                vec![Value::Int(3), t("abc")],
            ],
        )
        .unwrap();
        nums.set_column_affinities(vec![
            jawnql_functions::Affinity::Integer,
            jawnql_functions::Affinity::Text,
        ]);
        let rows = run_sql(
            "select count(*) from nums where s collate nocase = 5",
            &catalog,
            &[nums.clone()],
        );
        assert_eq!(rows, vec![vec![Value::Int(1)]]);
        let rows = run_sql("select count(*) from nums where s = 5", &catalog, &[nums.clone()]);
        assert_eq!(rows, vec![vec![Value::Int(1)]]);
        let rows = run_sql(
            "select count(*) from nums where s collate nocase = '5x'",
            &catalog,
            &[nums],
        );
        assert_eq!(rows, vec![vec![Value::Int(1)]]);
    }

    #[test]
    fn cte_lowers_and_executes_with_column_aliases() {
        let catalog = catalog();
        let rows = run_sql(
            "with adults as (select name, age from users where age >= 18), initial as (select name from adults where name like 'a%') select name from initial order by name",
            &catalog,
            &[users()],
        );
        assert_eq!(rows, vec![vec![t("amy")]]);

        let rows = run_sql(
            "with x(n, a) as (select name, age from users) select n from x where a > 30 order by n",
            &catalog,
            &[users()],
        );
        assert_eq!(rows, vec![vec![t("amy")], vec![t("cy")]]);

        let recursive = jawnql_sql_parser::parse_statement(
            "with recursive x as (select name from users) select name from x",
        )
        .unwrap();
        assert!(jawnql_planner::lowering::lower_statement(&recursive).is_err());

        let wrong_width = plan_sql("with x(n) as (select name, age from users) select n from x").unwrap();
        assert_eq!(
            compile_plan(&wrong_width, &catalog).unwrap_err().code(),
            "EXEC_UNSUPPORTED_PLAN"
        );
    }

    #[test]
    fn views_lower_execute_and_refuse_recursion() {
        let mut catalog = catalog();
        ddl(&mut catalog, "create view adults as select name, age from users where age >= 18");
        ddl(&mut catalog, "create view initial(x) as select name from adults where name like 'a%'");
        assert_eq!(
            run_sql("select x from initial order by x", &catalog, &[users()]),
            vec![vec![t("amy")]]
        );
        assert_eq!(
            run_sql("select name from adults order by name", &catalog, &[users()]),
            vec![vec![t("amy")], vec![t("cy")]]
        );

        ddl(&mut catalog, "drop view initial");
        let missing = plan_sql("select x from initial").unwrap();
        assert_eq!(
            compile_plan(&missing, &catalog).unwrap_err().code(),
            "EXEC_UNKNOWN_TABLE"
        );

        ddl(&mut catalog, "create view loop as select name from loop");
        let recursive = plan_sql("select name from loop").unwrap();
        assert_eq!(
            compile_plan(&recursive, &catalog).unwrap_err().code(),
            "EXEC_UNSUPPORTED_PLAN"
        );
    }

    #[test]
    fn view_output_aliases_name_the_view_columns() {
        let mut catalog = catalog();
        ddl(
            &mut catalog,
            "create view age_counts as select city, count(*) as n from users group by city",
        );
        assert_eq!(
            run_sql("select city, n from age_counts order by city", &catalog, &[users()]),
            vec![
                vec![t("lyon"), Value::Int(2)],
                vec![t("oslo"), Value::Int(2)]
            ]
        );
        // An explicit view column list still overrides the SELECT aliases.
        ddl(
            &mut catalog,
            "create view age_totals(c, total) as select city, count(*) as n from users group by city",
        );
        assert_eq!(
            run_sql("select c, total from age_totals order by c", &catalog, &[users()]),
            vec![
                vec![t("lyon"), Value::Int(2)],
                vec![t("oslo"), Value::Int(2)]
            ]
        );
    }

    #[test]
    fn sqlite_master_shim_lists_tables_indexes_and_views() {
        let mut catalog = catalog();
        ddl(&mut catalog, "create view v as select name from users");
        let rows = run_sql(
            "select type, name from sqlite_master where name in ('users', 'items_ab', 'v') order by name",
            &catalog,
            &[users()],
        );
        assert_eq!(
            rows,
            vec![
                vec![t("index"), t("items_ab")],
                vec![t("table"), t("users")],
                vec![t("view"), t("v")],
            ]
        );
        let sql = run_sql("select sql from sqlite_master where name = 'users'", &catalog, &[users()]);
        assert!(match &sql[0][0] {
            Value::Text(text) => text.starts_with("CREATE TABLE users"),
            _ => false,
        });
    }

    #[test]
    fn pragma_table_info_and_table_list_shims() {
        let mut catalog = Catalog::new();
        ddl(&mut catalog, "create table t (id integer primary key, name text not null default 'x', score real)");
        ddl(&mut catalog, "create table s (k text primary key, v text) strict, without rowid");
        ddl(&mut catalog, "create view v as select id from t");

        let compiled = compile_plan(&plan_sql("pragma table_info(t)").unwrap(), &catalog).unwrap();
        assert_eq!(
            compiled.columns,
            vec![
                Some("cid".to_string()),
                Some("name".to_string()),
                Some("type".to_string()),
                Some("notnull".to_string()),
                Some("dflt_value".to_string()),
                Some("pk".to_string()),
            ]
        );
        let rows = run_sql("pragma table_info(t)", &catalog, &[]);
        assert_eq!(rows.len(), 3);
        assert_eq!(rows[0][1], t("id"));
        assert_eq!(rows[0][5], Value::Int(1));
        assert_eq!(rows[1][1], t("name"));
        assert_eq!(rows[1][3], Value::Int(1));
        assert_eq!(rows[1][4], t("'x'"));

        let rows = run_sql("pragma table_list", &catalog, &[]);
        let find = |name: &str| {
            rows.iter()
                .find(|row| row[1] == t(name))
                .cloned()
                .unwrap()
        };
        let table_row = find("t");
        assert_eq!(table_row[2], t("table"));
        assert_eq!(table_row[3], Value::Int(3));
        assert_eq!(table_row[4], Value::Int(0));
        assert_eq!(table_row[5], Value::Int(0));
        let strict_row = find("s");
        assert_eq!(strict_row[4], Value::Int(1));
        assert_eq!(strict_row[5], Value::Int(1));
        assert_eq!(find("v")[2], t("view"));

        let unsupported = jawnql_sql_parser::parse_statement("pragma journal_mode = wal").unwrap();
        assert!(jawnql_planner::lowering::lower_statement(&unsupported).is_err());
    }

    #[test]
    fn rowid_pseudo_column_executes_and_without_rowid_refuses() {
        let catalog = catalog();
        let rows = run_sql("select rowid, name from users order by rowid", &catalog, &[users()]);
        assert_eq!(rows.len(), 4);
        assert_eq!(rows[0][0], Value::Int(1));
        assert_eq!(rows[3][0], Value::Int(4));
        assert_eq!(
            run_sql("select name from users where rowid = 2", &catalog, &[users()]),
            vec![vec![t("bo")]]
        );
        assert_eq!(
            run_sql("select rowid from users where rowid > 2 order by rowid", &catalog, &[users()]),
            vec![vec![Value::Int(3)], vec![Value::Int(4)]]
        );
        assert_eq!(
            run_sql("select * from users where rowid = 1", &catalog, &[users()]),
            vec![vec![Value::Int(1), t("amy"), Value::Int(34), t("lyon")]]
        );

        let mut without = Catalog::new();
        ddl(&mut without, "create table kv (k text primary key, v text) without rowid");
        let plan = plan_sql("select rowid from kv").unwrap();
        assert_eq!(
            compile_plan(&plan, &without).unwrap_err().code(),
            "EXEC_UNKNOWN_COLUMN"
        );
    }

    #[test]
    fn compound_selects_execute_union_all_union_intersect_except() {
        let catalog = catalog();
        assert_eq!(
            run_sql(
                "select city from users where id = 1 union all select 'lyon' from users where id = 2",
                &catalog,
                &[users()]
            ),
            vec![vec![t("lyon")], vec![t("lyon")]]
        );
        assert_eq!(
            run_sql(
                "select city from users union select 'lyon' from users where id = 1",
                &catalog,
                &[users()]
            ),
            vec![vec![t("lyon")], vec![t("oslo")]]
        );
        assert_eq!(
            run_sql(
                "select city from users intersect select 'lyon' from users where id = 1",
                &catalog,
                &[users()]
            ),
            vec![vec![t("lyon")]]
        );
        assert_eq!(
            run_sql(
                "select city from users except select 'lyon' from users where id = 1",
                &catalog,
                &[users()]
            ),
            vec![vec![t("oslo")]]
        );
        let mismatch = plan_sql("select name, age from users union all select name from users").unwrap();
        assert_eq!(
            compile_plan(&mismatch, &catalog).unwrap_err().code(),
            "EXEC_UNSUPPORTED_PLAN"
        );
    }

    #[test]
    fn compound_select_trailing_order_and_limit_apply_to_the_compound_result() {
        let catalog = catalog();
        // job 00001331: ORDER BY / LIMIT after the last branch sort and cap the
        // whole compound result (eight rows before the cap, four per branch).
        assert_eq!(
            run_sql(
                "select city from users union all select city from users order by city limit 3",
                &catalog,
                &[users()]
            ),
            vec![vec![t("lyon")], vec![t("lyon")], vec![t("lyon")]]
        );
        assert_eq!(
            run_sql(
                "select city from users union all select city from users order by city limit 2 offset 2",
                &catalog,
                &[users()]
            ),
            vec![vec![t("lyon")], vec![t("lyon")]]
        );
        assert_eq!(
            run_sql(
                "select city from users union all select city from users order by 1 desc limit 2",
                &catalog,
                &[users()]
            ),
            vec![vec![t("oslo")], vec![t("oslo")]]
        );
        assert_eq!(
            run_sql(
                "select 2 union all select 1 order by 1 limit 1",
                &catalog,
                &[users()]
            ),
            vec![vec![Value::Int(1)]]
        );
        assert_eq!(
            run_sql(
                "select city from users union all select city from users order by city",
                &catalog,
                &[users()]
            )
            .len(),
            8
        );
        assert_eq!(
            run_sql(
                "select 2 as x union select 1 order by x limit 1",
                &catalog,
                &[users()]
            ),
            vec![vec![Value::Int(1)]]
        );
    }

    #[test]
    fn row_value_comparisons_and_in_lists_execute() {
        let catalog = catalog();
        assert_eq!(
            run_sql(
                "select name from users where (city, age) = ('lyon', 34)",
                &catalog,
                &[users()]
            ),
            vec![vec![t("amy")]]
        );
        assert_eq!(
            run_sql(
                "select name from users where (name, age) in (('amy', 34), ('cy', 52))",
                &catalog,
                &[users()]
            ),
            vec![vec![t("amy")], vec![t("cy")]]
        );
        assert_eq!(
            run_sql(
                "select name from users where (city, age) != ('lyon', 34)",
                &catalog,
                &[users()]
            ),
            vec![vec![t("bo")], vec![t("cy")], vec![t("di")]]
        );
    }

    #[test]
    fn bound_parameters_execute_positionally_and_by_name() {
        let catalog = catalog();
        let plan = plan_sql("select name from users where age >= ? and city = ?").unwrap();
        let compiled = compile_plan(&plan, &catalog).unwrap();
        let rows = crate::execute_with_params(
            &compiled.plan,
            &[users()],
            &[Value::Int(30), t("oslo")],
        )
        .unwrap();
        assert_eq!(rows, vec![vec![t("cy")]]);

        let named = plan_sql("select name from users where age >= :min and city = :city").unwrap();
        let compiled = compile_plan(&named, &catalog).unwrap();
        let rows = crate::execute_with_named(
            &compiled.plan,
            &[users()],
            &[("min", Value::Int(30)), ("city", t("oslo"))],
        )
        .unwrap();
        assert_eq!(rows, vec![vec![t("cy")]]);

        let numbered = plan_sql("select name from users where age >= ?1 and id = ?2").unwrap();
        let compiled = compile_plan(&numbered, &catalog).unwrap();
        let rows = crate::execute_with_params(
            &compiled.plan,
            &[users()],
            &[Value::Int(30), Value::Int(1)],
        )
        .unwrap();
        assert_eq!(rows, vec![vec![t("amy")]]);

        let compiled = compile_plan(&plan, &catalog).unwrap();
        assert_eq!(
            crate::execute_with_params(&compiled.plan, &[users()], &[])
                .unwrap_err()
                .code(),
            "EXEC_UNBOUND_PARAMETER"
        );
    }

    #[test]
    fn inner_join_with_extra_on_equality_uses_hash_join_and_residual_filter() {
        // Job 00001280: `on a.k = b.k and <other predicate>` must drive the
        // hash join from the cross-side equality and filter joined rows, not
        // run a nested loop over both tables.
        let catalog = catalog();
        let tables = [users(), orders()];
        let sql = "select u.name, o.oid from users u join orders o on o.user_id = u.id and o.total > 20 order by o.oid";
        assert_eq!(
            run_sql(sql, &catalog, &tables),
            vec![
                vec![t("amy"), Value::Int(10)],
                vec![t("amy"), Value::Int(11)]
            ]
        );
        let compiled = compile_plan(&plan_sql(sql).unwrap(), &catalog).unwrap();
        let debug = format!("{:?}", compiled.plan);
        assert!(debug.contains("Join {"), "expected a hash join, got {debug}");
        assert!(!debug.contains("JoinLoop"), "expected no nested loop, got {debug}");

        // Two cross-side equalities: one hash key, the other filters pairs.
        let two = "select u.name, o.oid from users u join orders o on o.user_id = u.id and o.total = 25 order by o.oid";
        assert_eq!(
            run_sql(two, &catalog, &tables),
            vec![vec![t("amy"), Value::Int(11)]]
        );
        let compiled = compile_plan(&plan_sql(two).unwrap(), &catalog).unwrap();
        assert!(format!("{:?}", compiled.plan).contains("Join {"));

        // LEFT JOIN keeps the ON condition semantics (a non-matching right row
        // must not drop the left row but pad it), so it stays a nested loop.
        let left = "select u.name, o.oid from users u left join orders o on o.user_id = u.id and o.total > 20 order by u.name, o.oid";
        assert_eq!(
            run_sql(left, &catalog, &tables),
            vec![
                vec![t("amy"), Value::Int(10)],
                vec![t("amy"), Value::Int(11)],
                vec![t("bo"), Value::Null],
                vec![t("cy"), Value::Null],
                vec![t("di"), Value::Null],
            ]
        );
        let compiled = compile_plan(&plan_sql(left).unwrap(), &catalog).unwrap();
        assert!(format!("{:?}", compiled.plan).contains("JoinLoop"));

        // An OR over a cross-side equality is not split into a hash key.
        assert_eq!(
            run_sql(
                "select count(*) from users u join orders o on o.user_id = u.id or o.total = 9",
                &catalog,
                &tables
            ),
            vec![vec![Value::Int(6)]]
        );
        let compiled = compile_plan(
            &plan_sql("select count(*) from users u join orders o on o.user_id = u.id or o.total = 9").unwrap(),
            &catalog,
        )
        .unwrap();
        assert!(format!("{:?}", compiled.plan).contains("JoinLoop"));
    }

    #[test]
    fn uncorrelated_subqueries_execute_in_filters_and_projections() {
        let catalog = catalog();
        let tables = [users(), orders()];
        assert_eq!(
            run_sql(
                "select name from users where exists (select oid from orders where total > 20)",
                &catalog,
                &tables
            )
            .len(),
            4
        );
        assert!(run_sql(
            "select name from users where exists (select oid from orders where total > 100)",
            &catalog,
            &tables
        )
        .is_empty());
        assert_eq!(
            run_sql(
                "select name from users where city in (select city from users where age > 40)",
                &catalog,
                &tables
            ),
            vec![vec![t("cy")], vec![t("di")]]
        );
        assert_eq!(
            run_sql(
                "select name from users where city not in (select city from users where age > 40)",
                &catalog,
                &tables
            ),
            vec![vec![t("amy")], vec![t("bo")]]
        );
        assert_eq!(
            run_sql(
                "select name from users where age = (select max(age) from users)",
                &catalog,
                &tables
            ),
            vec![vec![t("cy")]]
        );
        assert_eq!(
            run_sql(
                "select name, (select max(age) from users) from users where id = 1",
                &catalog,
                &tables
            ),
            vec![vec![t("amy"), Value::Int(52)]]
        );
    }

    #[test]
    fn table_valued_pragma_functions_and_index_shims_execute() {
        let mut catalog = Catalog::new();
        ddl(&mut catalog, "create table parent (id integer primary key, code text unique)");
        ddl(
            &mut catalog,
            "create table child (id integer primary key, parent_id integer references parent(id) on delete cascade, name text, unique(name))",
        );
        ddl(&mut catalog, "create index child_parent on child(parent_id)");
        ddl(&mut catalog, "create index child_name_partial on child(name) where name is not null");

        let rows = run_sql(
            "select cid, name, type, notnull, pk from pragma_table_info('child') order by cid",
            &catalog,
            &[],
        );
        assert_eq!(rows.len(), 3);
        assert_eq!(rows[0][1], t("id"));
        assert_eq!(rows[0][4], Value::Int(1));
        assert_eq!(rows[1][1], t("parent_id"));
        assert_eq!(rows[2][1], t("name"));

        let bound = plan_sql("select name from pragma_table_info(?) order by cid").unwrap();
        let compiled = compile_plan(&bound, &catalog).unwrap();
        let rows = crate::execute_with_params(&compiled.plan, &[], &[t("child")]).unwrap();
        assert_eq!(rows, vec![vec![t("id")], vec![t("parent_id")], vec![t("name")]]);

        let empty = run_sql(
            "select name from pragma_table_info('missing')",
            &catalog,
            &[],
        );
        assert!(empty.is_empty());

        let rows = run_sql(
            "select name, unique, partial from pragma_index_list('child') order by seq",
            &catalog,
            &[],
        );
        assert_eq!(
            rows,
            vec![
                vec![t("child_name_partial"), Value::Int(0), Value::Int(1)],
                vec![t("child_parent"), Value::Int(0), Value::Int(0)],
                vec![t("sqlite_autoindex_child_1"), Value::Int(1), Value::Int(0)],
            ]
        );
        assert_eq!(
            run_sql(
                "select seqno, cid, name from pragma_index_info('child_parent') order by seqno",
                &catalog,
                &[],
            ),
            vec![vec![Value::Int(0), Value::Int(1), t("parent_id")]]
        );
        let rows = run_sql(
            "select * from pragma_foreign_key_list('child')",
            &catalog,
            &[],
        );
        assert_eq!(rows.len(), 1);
        assert_eq!(
            rows[0],
            vec![
                Value::Int(0),
                Value::Int(0),
                t("parent"),
                t("parent_id"),
                t("id"),
                t("NO ACTION"),
                t("CASCADE"),
                t("NONE"),
            ]
        );

        let rows = run_sql("pragma index_list(child)", &catalog, &[]);
        assert_eq!(rows.len(), 3);
        let rows = run_sql("pragma index_info(child_parent)", &catalog, &[]);
        assert_eq!(rows, vec![vec![Value::Int(0), Value::Int(1), t("parent_id")]]);
        let rows = run_sql("pragma foreign_key_list(child)", &catalog, &[]);
        assert_eq!(rows.len(), 1);
        assert_eq!(rows[0][6], t("CASCADE"));

        let bad = jawnql_sql_parser::parse_statement("select * from pragma_unknown('x')").unwrap();
        assert!(jawnql_planner::lowering::lower_statement(&bad).is_err());
    }

    #[test]
    fn pragma_index_list_reports_sqlite_autoindexes_with_origin_and_order() {
        // SQLite's PRAGMA index_list: explicit indexes first in reverse
        // creation order, then one autoindex per UNIQUE constraint and per
        // PRIMARY KEY that is not the rowid alias, named
        // sqlite_autoindex_<table>_<n> in constraint order and origin 'u' or
        // 'pk'. The expected rows below were taken from SQLite 3.46 itself.
        let mut catalog = Catalog::new();
        ddl(&mut catalog, "create table settings (uuid text unique, app text)");
        ddl(&mut catalog, "create index settings_setting on settings(app)");
        ddl(&mut catalog, "create table w (k text primary key, v text, n text unique) without rowid");
        ddl(&mut catalog, "create table c (x int, y int, z text, primary key (x, y), unique (z))");
        ddl(&mut catalog, "create table x (a integer, primary key (a))");
        ddl(&mut catalog, "create table y (a int, primary key (a))");
        ddl(&mut catalog, "create table z (id integer primary key desc, v text)");
        ddl(&mut catalog, "create table q (a text unique primary key)");
        ddl(&mut catalog, "create table m (a int unique, b int, primary key (b))");

        let list = |name: &str| {
            run_sql(
                &format!("select seq, name, unique, origin, partial from pragma_index_list('{name}') order by seq"),
                &catalog,
                &[],
            )
        };
        let row = |seq: i64, name: &str, unique: i64, origin: &str| {
            vec![Value::Int(seq), t(name), Value::Int(unique), t(origin), Value::Int(0)]
        };

        assert_eq!(
            list("settings"),
            vec![
                row(0, "settings_setting", 0, "c"),
                row(1, "sqlite_autoindex_settings_1", 1, "u"),
            ],
            "a UNIQUE constraint's autoindex follows the explicit index"
        );
        assert_eq!(
            list("w"),
            vec![
                row(0, "sqlite_autoindex_w_2", 1, "u"),
                row(1, "sqlite_autoindex_w_1", 1, "pk"),
            ],
            "a WITHOUT ROWID primary key keeps its 'pk' autoindex, newest first"
        );
        assert_eq!(
            list("c"),
            vec![
                row(0, "sqlite_autoindex_c_2", 1, "u"),
                row(1, "sqlite_autoindex_c_1", 1, "pk"),
            ],
            "a composite rowid primary key and a UNIQUE constraint each get an autoindex"
        );
        assert!(list("x").is_empty(), "a table-level INTEGER PRIMARY KEY is the rowid alias");
        assert_eq!(
            list("y"),
            vec![row(0, "sqlite_autoindex_y_1", 1, "pk")],
            "a non-INTEGER primary key gets a 'pk' autoindex"
        );
        assert_eq!(
            list("z"),
            vec![row(0, "sqlite_autoindex_z_1", 1, "pk")],
            "INTEGER PRIMARY KEY DESC is not the rowid alias"
        );
        assert_eq!(
            list("q"),
            vec![row(0, "sqlite_autoindex_q_1", 1, "pk")],
            "a column that is both UNIQUE and PRIMARY KEY makes one 'pk' autoindex"
        );
        assert_eq!(
            list("m"),
            vec![
                row(0, "sqlite_autoindex_m_2", 1, "pk"),
                row(1, "sqlite_autoindex_m_1", 1, "u"),
            ],
            "autoindex numbers follow constraint order (column constraints before table constraints)"
        );
    }

    #[test]
    fn correlated_subqueries_execute_in_filters_and_projections() {
        let catalog = catalog();
        let tables = [users(), orders()];
        assert_eq!(
            run_sql(
                "select name from users u where exists (select oid from orders o where o.user_id = u.id) order by name",
                &catalog,
                &tables
            ),
            vec![vec![t("amy")], vec![t("cy")]]
        );
        assert_eq!(
            run_sql(
                "select name from users u where not exists (select oid from orders o where o.user_id = u.id) order by name",
                &catalog,
                &tables
            ),
            vec![vec![t("bo")], vec![t("di")]]
        );
        assert_eq!(
            run_sql(
                "select name from users where exists (select oid from orders where user_id = id) order by name",
                &catalog,
                &tables
            ),
            vec![vec![t("amy")], vec![t("cy")]]
        );
        assert_eq!(
            run_sql(
                "select name from users u where u.id in (select o.user_id from orders o where o.total >= u.age) order by name",
                &catalog,
                &tables
            ),
            vec![vec![t("amy")]]
        );
        assert_eq!(
            run_sql(
                "select name, (select max(total) from orders o where o.user_id = u.id) from users u where exists (select oid from orders o where o.user_id = u.id) order by name",
                &catalog,
                &tables
            ),
            vec![vec![t("amy"), Value::Int(50)], vec![t("cy"), Value::Int(9)]]
        );
    }

    #[test]
    fn correlated_not_exists_sees_outer_column_when_inner_table_has_same_name() {
        // Job 00001199: the inner warehouse table carries its own `source_uuid`
        // column, so `j.source_uuid` must resolve to the OUTER journal row,
        // never suffix-match the inner column.
        let mut catalog = Catalog::new();
        ddl(
            &mut catalog,
            "create table journal (uuid VARCHAR(90), source_kind VARCHAR(25), source_uuid VARCHAR(60))",
        );
        ddl(
            &mut catalog,
            "create table warehouse (timestamp VARCHAR(255), item VARCHAR(500), uuid VARCHAR(500), source_uuid VARCHAR(255))",
        );
        let journal = Table::new(
            "journal",
            &["uuid", "source_kind", "source_uuid"],
            vec![
                vec![t("ju1"), t("money"), t("w1")],
                vec![t("ju2"), t("money"), t("w2")],
                vec![t("ju3"), t("transfer"), t("w3")],
                vec![t("ju4"), t("money"), t("nope")],
                vec![t("ju5"), t("other"), t("w1")],
            ],
        )
        .unwrap();
        let warehouse = Table::new(
            "warehouse",
            &["timestamp", "item", "uuid", "source_uuid"],
            vec![
                vec![t("1"), t("glass"), t("w1"), t("zzz")],
                vec![t("2"), t("wood"), t("w2"), t("yyy")],
                vec![t("3"), t("tin"), t("w3"), t("xxx")],
            ],
        )
        .unwrap();
        let tables = [journal, warehouse];
        assert_eq!(
            run_sql(
                "select count(*) as n from journal j where (j.source_kind = 'money' and not exists (select 1 from warehouse w where w.uuid = j.source_uuid)) or (j.source_kind = 'transfer' and not exists (select 1 from warehouse w where w.uuid = j.source_uuid))",
                &catalog,
                &tables
            ),
            vec![vec![Value::Int(1)]]
        );
        assert_eq!(
            run_sql(
                "select count(*) as n from journal j where j.source_kind in ('money','transfer') and exists (select 1 from warehouse w where w.uuid = j.source_uuid)",
                &catalog,
                &tables
            ),
            vec![vec![Value::Int(3)]]
        );
        assert_eq!(
            run_sql(
                "select count(*) as n from journal j where j.source_kind in ('money','transfer') and j.source_uuid in (select w.uuid from warehouse w)",
                &catalog,
                &tables
            ),
            vec![vec![Value::Int(3)]]
        );
        // Extra inner-only filters still apply when the EXISTS probe answers
        // the correlated equality from the indexed inner column.
        assert_eq!(
            run_sql(
                "select count(*) as n from journal j where j.source_kind in ('money','transfer') and exists (select 1 from warehouse w where w.uuid = j.source_uuid and w.item <> 'tin')",
                &catalog,
                &tables
            ),
            vec![vec![Value::Int(2)]]
        );
        // A qualified inner reference to a column the inner table lacks must
        // fail, never fall through to the outer table's same-named column.
        let plan = plan_sql(
            "select count(*) as n from journal j where exists (select 1 from warehouse w where w.source_kind = j.source_uuid)",
        )
        .unwrap();
        assert_eq!(
            compile_plan(&plan, &catalog).unwrap_err().code(),
            "EXEC_UNKNOWN_COLUMN"
        );
    }

    #[test]
    fn rowid_reports_loaded_rowids_when_the_table_has_gaps() {
        // Job 00001196: the implicit rowid column must report the table's
        // loaded SQLite rowids, not the 1-based row position.
        let mut catalog = Catalog::new();
        ddl(&mut catalog, "create table notes (text VARCHAR(50))");
        let notes = Table::with_rowids(
            "notes",
            &["text"],
            vec![vec![t("a")], vec![t("b")], vec![t("c")]],
            vec![5, 9, 20],
        )
        .unwrap();
        let tables = [notes];
        assert_eq!(
            run_sql(
                "select rowid, text from notes order by rowid",
                &catalog,
                &tables
            ),
            vec![
                vec![Value::Int(5), t("a")],
                vec![Value::Int(9), t("b")],
                vec![Value::Int(20), t("c")],
            ]
        );
        assert_eq!(
            run_sql("select text from notes where rowid = 9", &catalog, &tables),
            vec![vec![t("b")]]
        );
    }

    #[test]
    fn fts_join_uses_rowids_across_gapped_content_rowids() {
        // Job 00001196: an FTS content scan reports the content rowids, so a
        // join on `t.rowid = fts.rowid` must match the same gapped rowids.
        let mut catalog = Catalog::new();
        ddl(&mut catalog, "create table posts (body VARCHAR(50))");
        ddl(&mut catalog, "create table posts_fts (body VARCHAR(50))");
        let posts = Table::with_rowids(
            "posts",
            &["body"],
            vec![vec![t("music night")], vec![t("music day")]],
            vec![4, 11],
        )
        .unwrap();
        let fts = Table::with_rowids(
            "posts_fts",
            &["body"],
            vec![vec![t("music night")], vec![t("music day")]],
            vec![4, 11],
        )
        .unwrap();
        let tables = [posts, fts];
        assert_eq!(
            run_sql(
                "select p.rowid, p.body from posts_fts f join posts p on p.rowid = f.rowid where posts_fts match 'music' order by p.rowid",
                &catalog,
                &tables
            ),
            vec![
                vec![Value::Int(4), t("music night")],
                vec![Value::Int(11), t("music day")]
            ]
        );
    }

    #[test]
    fn rowid_reference_inside_in_subquery_resolves() {
        let catalog = catalog();
        let tables = [users(), orders()];
        assert_eq!(
            run_sql(
                "select name from users where id in (select user_id from orders order by rowid limit 1) order by name",
                &catalog,
                &tables
            ),
            vec![vec![t("amy")]]
        );
    }

    #[test]
    fn fts_match_executes_over_the_native_scan_in_rowid_order() {
        let mut catalog = Catalog::new();
        catalog
            .create_table(PlanTableDef {
                name: "notes_fts".to_string(),
                columns: vec![
                    PlanColumnDef {
                        name: "text".to_string(),
                        ty: "TEXT".to_string(),
                        nullable: true,
                    },
                    PlanColumnDef {
                        name: "app".to_string(),
                        ty: "TEXT".to_string(),
                        nullable: true,
                    },
                ],
            })
            .unwrap();
        let table = Table::with_rowids(
            "notes_fts",
            &["text", "app"],
            vec![
                vec![t("alpha beta"), t("notes")],
                vec![t("gamma"), t("notes")],
                vec![t("alpha delta"), t("notes")],
            ],
            vec![10, 20, 30],
        )
        .unwrap();
        let rows = run_sql(
            "select rowid from notes_fts where notes_fts match 'alpha'",
            &catalog,
            &[table.clone()],
        );
        assert_eq!(rows, vec![vec![Value::Int(10)], vec![Value::Int(30)]]);
        let rows = run_sql(
            "select text from notes_fts where notes_fts match 'alpha' limit 1",
            &catalog,
            &[table.clone()],
        );
        assert_eq!(rows, vec![vec![t("alpha beta")]]);
        let rows = run_sql(
            "select text from notes_fts where notes_fts match 'alpha' limit 1 offset 1",
            &catalog,
            &[table.clone()],
        );
        assert_eq!(rows, vec![vec![t("alpha delta")]]);
        let rows = run_sql(
            "select text, round(bm25(notes_fts), 6) as rank from notes_fts where notes_fts match 'alpha' order by rank, rowid",
            &catalog,
            &[table.clone()],
        );
        assert_eq!(rows.len(), 2);
        assert_eq!(rows[0][0], t("alpha beta"));
        assert_eq!(rows[1][0], t("alpha delta"));
        for row in &rows {
            let Value::Real(rank) = row[1] else {
                panic!("bm25 rank must be a real, got {:?}", row[1]);
            };
            assert!(rank < 0.0, "bm25 is negated so lower is better: {rank}");
        }
        let rows = run_sql(
            "select text from notes_fts where notes_fts match 'alpha' order by bm25(notes_fts), rowid",
            &catalog,
            &[table.clone()],
        );
        assert_eq!(rows[0], vec![t("alpha beta")]);
        assert_eq!(rows[1], vec![t("alpha delta")]);
        let rows = run_sql(
            "select snippet(notes_fts, 0, '[', ']', '...', 5) from notes_fts where notes_fts match 'alpha' order by rowid",
            &catalog,
            &[table.clone()],
        );
        assert_eq!(rows[0], vec![t("[alpha] beta")]);
        assert_eq!(rows[1], vec![t("[alpha] delta")]);
        let rows = run_sql(
            "select highlight(notes_fts, 0, '<', '>') from notes_fts where notes_fts match 'alpha' order by rowid",
            &catalog,
            &[table.clone()],
        );
        assert_eq!(rows[0], vec![t("<alpha> beta")]);
    }

    #[test]
    fn fts_join_orders_by_bm25_over_the_join_rowid() {
        let mut catalog = Catalog::new();
        catalog
            .create_table(PlanTableDef {
                name: "notes_fts".to_string(),
                columns: vec![PlanColumnDef {
                    name: "text".to_string(),
                    ty: "TEXT".to_string(),
                    nullable: true,
                }],
            })
            .unwrap();
        catalog
            .create_table(PlanTableDef {
                name: "notes".to_string(),
                columns: vec![PlanColumnDef {
                    name: "uuid".to_string(),
                    ty: "TEXT".to_string(),
                    nullable: true,
                }],
            })
            .unwrap();
        let fts = Table::with_rowids(
            "notes_fts",
            &["text"],
            vec![vec![t("alpha beta")], vec![t("gamma")], vec![t("alpha delta")]],
            vec![1, 2, 3],
        )
        .unwrap();
        let notes = Table::with_rowids(
            "notes",
            &["uuid"],
            vec![vec![t("n1")], vec![t("n2")], vec![t("n3")]],
            vec![1, 2, 3],
        )
        .unwrap();
        let rows = run_sql(
            "select n.uuid from notes_fts f join notes n on n.rowid = f.rowid where notes_fts match 'alpha' order by bm25(notes_fts) limit 5",
            &catalog,
            &[fts, notes],
        );
        assert_eq!(rows, vec![vec![t("n1")], vec![t("n3")]]);
    }

    #[test]
    fn row_value_in_subquery_executes() {
        let catalog = catalog();
        assert_eq!(
            run_sql(
                "select name from users where (city, age) in (select city, age from users where id > 1) order by name",
                &catalog,
                &[users()]
            ),
            vec![vec![t("bo")], vec![t("cy")]]
        );
        assert_eq!(
            run_sql(
                "select name from users where (city, age) not in (select city, age from users where id > 1) order by name",
                &catalog,
                &[users()]
            ),
            vec![vec![t("amy")]]
        );
    }

    #[test]
    fn parameters_in_join_on_aggregate_arguments_and_dml_execute() {
        let catalog = catalog();
        let plan = plan_sql(
            "select u.name, o.total from users u join orders o on u.id = o.user_id and o.total >= ? order by o.total desc",
        )
        .unwrap();
        let compiled = compile_plan(&plan, &catalog).unwrap();
        let rows = crate::execute_with_params(
            &compiled.plan,
            &[users(), orders()],
            &[Value::Int(20)],
        )
        .unwrap();
        assert_eq!(
            rows,
            vec![
                vec![t("amy"), Value::Int(50)],
                vec![t("amy"), Value::Real(25.0)],
            ]
        );

        let plan = plan_sql("select sum(age + ?) from users where city = 'lyon'").unwrap();
        let compiled = compile_plan(&plan, &catalog).unwrap();
        let rows = crate::execute_with_params(&compiled.plan, &[users()], &[Value::Int(10)])
            .unwrap();
        assert_eq!(rows, vec![vec![Value::Int(71)]]);

        let statement = jawnql_sql_parser::parse_statement(
            "insert into users (id, name, age, city) values (?, ?, ?, ?)",
        )
        .unwrap();
        let plan = jawnql_planner::lowering::lower_statement(&statement).unwrap();
        let bindings = crate::Bindings {
            positional: vec![Value::Int(9), t("eve"), Value::Int(20), t("oslo")],
            named: BTreeMap::new(),
        };
        let compiled =
            crate::store_write::compile_insert_with_bindings(&plan, &catalog, &bindings).unwrap();
        assert_eq!(
            compiled.rows,
            vec![vec![
                Some(PlanValue::Int(9)),
                Some(PlanValue::Text("eve".to_string())),
                Some(PlanValue::Int(20)),
                Some(PlanValue::Text("oslo".to_string())),
            ]]
        );

        let statement = jawnql_sql_parser::parse_statement(
            "update users set name = ?, age = ? where id = 1",
        )
        .unwrap();
        let plan = jawnql_planner::lowering::lower_statement(&statement).unwrap();
        let bindings = crate::Bindings {
            positional: vec![t("eve"), Value::Int(21)],
            named: BTreeMap::new(),
        };
        let compiled =
            crate::store_write::compile_update_with_bindings(&plan, &catalog, &bindings).unwrap();
        assert_eq!(
            compiled.assignments,
            vec![
                ("name".to_string(), PlanValue::Text("eve".to_string())),
                ("age".to_string(), PlanValue::Int(21)),
            ]
        );
    }

    #[test]
    fn in_table_lowers_as_subquery_and_checks_column_count() {
        let mut catalog = catalog();
        catalog
            .create_table(PlanTableDef {
                name: "tags".to_string(),
                columns: vec![PlanColumnDef {
                    name: "id".to_string(),
                    ty: "INTEGER".to_string(),
                    nullable: false,
                }],
            })
            .unwrap();
        let tags = Table::new(
            "tags",
            &["id"],
            vec![vec![Value::Int(1)], vec![Value::Int(3)]],
        )
        .unwrap();
        let plan = plan_sql("select name from users where id in tags").unwrap();
        let compiled = compile_plan(&plan, &catalog).unwrap();
        let rows = execute(&compiled.plan, &[users(), tags]).unwrap();
        assert_eq!(rows, vec![vec![t("amy")], vec![t("cy")]]);

        let plan = plan_sql("select name from users where id in items").unwrap();
        let err = compile_plan(&plan, &catalog).unwrap_err();
        assert_eq!(err.code(), "EXEC_SUBSELECT_COLUMNS");
        assert_eq!(err.to_string(), "sub-select returns 3 columns - expected 1");

        let plan = plan_sql("select name from users where (id, name, age, city) in users")
            .unwrap();
        let PlanNode::Project { input, .. } = &plan else {
            panic!("expected Project, got {plan:?}");
        };
        assert!(matches!(
            **input,
            PlanNode::Filter {
                predicate: PlanExpr::RowInSubquery { .. },
                ..
            }
        ));
        let compiled = compile_plan(&plan, &catalog).unwrap();
        assert_eq!(compiled.columns.len(), 1);

        let plan = plan_sql("select name from users where (id, name) in users").unwrap();
        let err = compile_plan(&plan, &catalog).unwrap_err();
        assert_eq!(err.code(), "EXEC_SUBSELECT_COLUMNS");
        assert_eq!(err.to_string(), "sub-select returns 4 columns - expected 2");
    }

    #[test]
    fn standalone_values_rows_lower_and_execute_like_sqlite() {
        // Rows in written order with SQLite's column1..columnN names.
        let plan = plan_sql("values (1, 'a'), (2, 'b')").unwrap();
        assert!(matches!(plan, PlanNode::ValueRows { .. }));
        let compiled = compile_plan(&plan, &catalog()).unwrap();
        assert_eq!(
            compiled.columns,
            vec![Some("column1".to_string()), Some("column2".to_string())]
        );
        assert_eq!(
            execute(&compiled.plan, &[]).unwrap(),
            vec![vec![Value::Int(1), t("a")], vec![Value::Int(2), t("b")]]
        );
        // A single row of general scalar expressions and typed literals.
        let rows = run("values (1 + 1, upper('x'), null, 2.5)", &[]);
        assert_eq!(
            rows,
            vec![vec![Value::Int(2), t("X"), Value::Null, Value::Real(2.5)]]
        );
        // Bound parameters in positional order, including a repeated one.
        let statement = jawnql_sql_parser::parse_statement("values (?, ?, ?), (?, ?, ?)").unwrap();
        let plan = jawnql_planner::lowering::lower_statement(&statement).unwrap();
        let compiled = compile_plan(&plan, &catalog()).unwrap();
        let rows = crate::execute_with_params(
            &compiled.plan,
            &[],
            &[Value::Int(7), t("x"), Value::Int(3), Value::Int(8), t("y"), Value::Int(4)],
        )
        .unwrap();
        assert_eq!(
            rows,
            vec![
                vec![Value::Int(7), t("x"), Value::Int(3)],
                vec![Value::Int(8), t("y"), Value::Int(4)],
            ]
        );
        // ORDER BY position, output column name and direction, then LIMIT/OFFSET.
        let rows = run("values (2), (1), (3) order by 1", &[]);
        assert_eq!(rows, vec![vec![Value::Int(1)], vec![Value::Int(2)], vec![Value::Int(3)]]);
        let rows = run("values (1, 'a'), (3, 'c'), (2, 'b') order by column2 desc", &[]);
        assert_eq!(
            rows,
            vec![
                vec![Value::Int(3), t("c")],
                vec![Value::Int(2), t("b")],
                vec![Value::Int(1), t("a")],
            ]
        );
        let rows = run("values (3), (1), (2) order by 1 limit 2 offset 1", &[]);
        assert_eq!(rows, vec![vec![Value::Int(2)], vec![Value::Int(3)]]);
        let rows = run("values (10), (20) limit 1", &[]);
        assert_eq!(rows, vec![vec![Value::Int(10)]]);
        // Refusals: unequal row widths, an ORDER BY position out of range and a
        // column an expression cannot resolve with no source table.
        let err = plan_sql("values (1, 2), (3)").unwrap_err();
        assert!(err.contains("same number of terms"), "{err}");
        let err = plan_sql("values (1), (2) order by 3").unwrap_err();
        assert!(err.contains("ORDER BY position 3"), "{err}");
        let column_ref = plan_sql("values (nope)").unwrap();
        assert!(compile_plan(&column_ref, &catalog()).is_err());
        assert!(plan_sql("values ()").is_err());
    }

    #[test]
    fn constant_select_expressions_execute_like_sqlite() {
        // job 00001284: a FROM-less SELECT with scalar expressions lowers to
        // Plan::ValueRows and runs through the scalar evaluator once, as SQLite.
        let plan = plan_sql(
            "select date(0, 'unixepoch') as d, strftime('%Y-%m', 0, 'unixepoch') as m",
        )
        .unwrap();
        assert!(matches!(plan, PlanNode::ValueRows { .. }));
        let compiled = compile_plan(&plan, &catalog()).unwrap();
        assert_eq!(
            compiled.columns,
            vec![Some("d".to_string()), Some("m".to_string())]
        );
        assert_eq!(
            execute(&compiled.plan, &[]).unwrap(),
            vec![vec![t("1970-01-01"), t("1970-01")]]
        );
        // JSON1 constant expressions: json_set then json_extract.
        let rows = run(
            "select json_extract(json_set('{\"a\":1,\"b\":2}', '$.b', 3), '$.b')",
            &[],
        );
        assert_eq!(rows, vec![vec![Value::Int(3)]]);
        let rows = run("select json_valid(json_set('{\"a\":1}', '$.c', null)) as ok", &[]);
        assert_eq!(rows, vec![vec![Value::Int(1)]]);
        // Arithmetic and a text function over literals.
        let rows = run("select 2 + 3 as five, upper('ab') as u, null as n", &[]);
        assert_eq!(
            rows,
            vec![vec![Value::Int(5), t("AB"), Value::Null]]
        );
        // A bound parameter in a FROM-less SELECT.
        let statement =
            jawnql_sql_parser::parse_statement("select strftime('%Y', ?, 'unixepoch')").unwrap();
        let plan = jawnql_planner::lowering::lower_statement(&statement).unwrap();
        let compiled = compile_plan(&plan, &catalog()).unwrap();
        let rows = crate::execute_with_params(&compiled.plan, &[], &[Value::Int(0)]).unwrap();
        assert_eq!(rows, vec![vec![t("1970")]]);
        // A plain literal FROM-less SELECT stays Plan::Values.
        let plan = plan_sql("select 1 as one, 'a' as txt").unwrap();
        assert!(matches!(plan, PlanNode::Values { .. }));
    }
}
