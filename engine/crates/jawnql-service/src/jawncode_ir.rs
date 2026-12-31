//! Lowering and service-side execution of native jawncode reads and compiled
//! programs (slice 13, jobs 00000786 / 00001029; docs/jawnql.md decision 24).
//!
//! A read-capability lookup (the Guide/voice one-call over the native
//! capability index) is an FTS search over `jawncode_index` with optional
//! app/surface filters, projected to the capability name and compiled `ir`;
//! `lower_capability_read` builds that shape from the query-core plan types
//! (`jawnql_planner::Plan`) without editing the query crates. `execute_plan`
//! runs the lowered plan against the native index rows, and
//! `read_capability_rows` lowers plus executes in one call.
//!
//! A compiled `(program …)` is lowered to `LoweredProgram` (target
//! capability, sorted literal/`$result` args from earlier top-level `let`,
//! effect/group/fingerprint, fallback/optional/retry wrappers, structured
//! `when`/`every` preserved). Each call step lowers to a read plan that fetches
//! the target capability's row by name; `run_program` executes the program
//! against the service index, resolving `$result` bindings and honouring
//! fallback/optional/retry semantics mirroring jawnql_jawncode::Vm::run_program
//! and CapabilityLang.pm. Write gates/confirm/surface policy stay in the Perl
//! layer: the records carry `effect`/`group`/`fingerprint` only.

use std::collections::{BTreeMap, BTreeSet};

use jawnql_jawncode::{
    vm_condition_ok, CapValue, CapabilityDef, CapabilityIndexRow, Condition, ProgramArg,
    ProgramDef, ProgramStep, Schedule, VmContext, INDEX_COLLECTION,
};
use jawnql_fts::jawncode_fts::{folded_or_query, JawncodeFtsIndex};
use jawnql_fts::RetrievalQuery;
use jawnql_planner::{BinOp, Expr, Plan, SearchKind};
use jawnql_types::Value;

use crate::jawncode::JawncodeIndex;
use crate::ServiceError;

/// Lower a read-capability lookup into the query IR: an FTS search over the
/// native `jawncode_index` collection, optionally filtered by the owning `app`
/// and/or an offered `surface`, projected to the capability `name` and
/// compiled `ir`, and limited to `limit` rows (at least 1).
pub fn lower_capability_read(
    query: &str,
    surface: Option<&str>,
    app: Option<&str>,
    limit: u64,
) -> Plan {
    let mut plan = Plan::Search {
        input: Box::new(Plan::scan(INDEX_COLLECTION)),
        kind: SearchKind::Fts,
        query: query.to_string(),
    };
    if let Some(app) = app {
        plan = plan.filter(Expr::eq(
            Expr::col("app"),
            Expr::lit(Value::Text(app.to_string())),
        ));
    }
    if let Some(surface) = surface {
        plan = plan.filter(Expr::eq(
            Expr::col("surfaces"),
            Expr::lit(Value::Text(surface.to_string())),
        ));
    }
    plan.project(vec![Expr::col("name"), Expr::col("ir")])
        .limit(limit.max(1))
}

/// Lower a program call to the read plan that fetches the target capability's
/// row by name (the service-side execution of one compiled step): an FTS
/// search over the native index filtered to the exact capability name.
pub fn lower_capability_name_read(capability: &str) -> Plan {
    Plan::Search {
        input: Box::new(Plan::scan(INDEX_COLLECTION)),
        kind: SearchKind::Fts,
        query: capability.to_string(),
    }
    .filter(Expr::eq(
        Expr::col("name"),
        Expr::lit(Value::Text(capability.to_string())),
    ))
    .project(vec![Expr::col("name"), Expr::col("ir")])
    .limit(1)
}

/// One materialised row of a lowered jawncode plan: column name → typed value.
pub type PlanRow = BTreeMap<String, Value>;

/// A row source the lowered plan evaluator reads from.
pub trait ReadRowSource {
    /// Every row of `table` (for `Plan::Scan`).
    fn scan(&self, table: &str) -> Result<Vec<PlanRow>, ServiceError>;
    /// Rows of `table` ranked by `query` (for `Plan::Search`).
    fn search(&self, table: &str, kind: SearchKind, query: &str) -> Result<Vec<PlanRow>, ServiceError>;
}

/// Row source over the service's native [`JawncodeIndex`].
pub struct JawncodeRowSource<'a> {
    index: &'a JawncodeIndex,
}

impl<'a> JawncodeRowSource<'a> {
    /// A row source backed by `index`'s compiled registry rows.
    pub fn new(index: &'a JawncodeIndex) -> Self {
        JawncodeRowSource { index }
    }
}

fn plan_row_from_capability_row(row: &CapabilityIndexRow) -> PlanRow {
    let texts = |items: &[String]| {
        Value::Array(items.iter().map(|i| Value::Text(i.clone())).collect())
    };
    let mut out = PlanRow::new();
    out.insert("name".to_string(), Value::Text(row.name.clone()));
    out.insert("words".to_string(), Value::Text(row.words.clone()));
    out.insert("desc".to_string(), Value::Text(row.desc.clone()));
    out.insert("app".to_string(), Value::Text(row.app.clone()));
    out.insert("grp".to_string(), Value::Text(row.grp.clone()));
    out.insert("surfaces".to_string(), texts(&row.surfaces));
    out.insert("source_hash".to_string(), Value::Text(row.source_hash.clone()));
    out.insert("ir".to_string(), Value::Text(row.ir.clone()));
    out.insert("examples".to_string(), texts(&row.examples));
    out
}

/// Row source over the service's native [`JawncodeIndex`] backed by the
/// native FTS/vector index (`jawncode_index_fts`). `Plan::Search{Fts}` uses
/// BM25 (and an optional dense query vector for hybrid ranking) through
/// `JawncodeFtsIndex`/`RetrievalIndex`, mapping each hit back to its registry
/// row and preserving the ranked order for the plan's Filter/Project/Limit
/// nodes. When the native index is empty or the query errors, the search falls
/// back to the registry row scan.
pub struct NativeJawncodeSource<'a> {
    index: &'a JawncodeIndex,
    fts: &'a JawncodeFtsIndex,
    vector: Option<Vec<f32>>,
}

impl<'a> NativeJawncodeSource<'a> {
    /// A native-index-backed source with no query vector.
    pub fn new(index: &'a JawncodeIndex, fts: &'a JawncodeFtsIndex) -> Self {
        NativeJawncodeSource {
            index,
            fts,
            vector: None,
        }
    }

    /// Attach a dense query vector for hybrid BM25/vector ranking.
    pub fn with_vector(mut self, vector: Option<&[f32]>) -> Self {
        self.vector = vector.map(|values| values.to_vec());
        self
    }
}

impl ReadRowSource for NativeJawncodeSource<'_> {
    fn scan(&self, table: &str) -> Result<Vec<PlanRow>, ServiceError> {
        JawncodeRowSource::new(self.index).scan(table)
    }

    fn search(
        &self,
        table: &str,
        kind: SearchKind,
        query: &str,
    ) -> Result<Vec<PlanRow>, ServiceError> {
        if table != INDEX_COLLECTION {
            return Err(ServiceError::Unsupported(format!(
                "jawncode plan searches only the native index, not {}",
                table
            )));
        }
        if self.fts.is_empty() {
            return JawncodeRowSource::new(self.index).search(table, kind, query);
        }
        let mut retrieval = match kind {
            SearchKind::Fts => {
                let mut retrieval = RetrievalQuery::new(&folded_or_query(query));
                retrieval.vector = self.vector.clone();
                retrieval
            }
            SearchKind::Vector => {
                let Some(vector) = &self.vector else {
                    return Err(ServiceError::Unsupported(
                        "jawncode vector search needs a query vector".to_string(),
                    ));
                };
                let mut retrieval = RetrievalQuery::new("");
                retrieval.vector = Some(vector.clone());
                retrieval
            }
        };
        retrieval.limit = usize::MAX / 4;
        match self.fts.search(&retrieval) {
            Ok(hits) => {
                let mut rows = Vec::new();
                for hit in hits {
                    if let Some(row) = self.index.registry().get(&hit.uuid) {
                        let mut plan_row = plan_row_from_capability_row(row);
                        plan_row.insert("score".to_string(), Value::Float(hit.score));
                        plan_row.insert(
                            "bm25".to_string(),
                            hit.bm25.map(Value::Float).unwrap_or(Value::Null),
                        );
                        plan_row.insert(
                            "vector".to_string(),
                            hit.vector.map(Value::Float).unwrap_or(Value::Null),
                        );
                        rows.push(plan_row);
                    }
                }
                Ok(rows)
            }
            // The native index refused the query (unavailable): fall back to
            // the row scan rather than failing the read plan.
            Err(_) => JawncodeRowSource::new(self.index).search(table, kind, query),
        }
    }
}

impl ReadRowSource for JawncodeRowSource<'_> {
    fn scan(&self, table: &str) -> Result<Vec<PlanRow>, ServiceError> {
        if table != INDEX_COLLECTION {
            return Err(ServiceError::Unsupported(format!(
                "jawncode plan scans only the native index, not {}",
                table
            )));
        }
        Ok(self
            .index
            .registry()
            .rows()
            .into_iter()
            .map(plan_row_from_capability_row)
            .collect())
    }

    fn search(
        &self,
        table: &str,
        kind: SearchKind,
        query: &str,
    ) -> Result<Vec<PlanRow>, ServiceError> {
        if table != INDEX_COLLECTION {
            return Err(ServiceError::Unsupported(format!(
                "jawncode plan searches only the native index, not {}",
                table
            )));
        }
        if kind != SearchKind::Fts {
            return Err(ServiceError::Unsupported(
                "only FTS search is lowered for the jawncode index".to_string(),
            ));
        }
        // The registry ranks folded query terms over words/desc/name; its
        // ranked search reports at most 50 rows (the Perl search cap). The
        // lowered plan's Filter/Project/Limit nodes run over those rows.
        let hits = self.index.search(query, None, None, 50);
        Ok(hits
            .iter()
            .map(|hit| plan_row_from_capability_row(&hit.row))
            .collect())
    }
}

fn value_truthy(value: &Value) -> bool {
    match value {
        Value::Null => false,
        Value::Bool(on) => *on,
        Value::Int(n) => *n != 0,
        Value::Float(f) => *f != 0.0,
        Value::Text(text) => !text.is_empty(),
        Value::Array(items) => !items.is_empty(),
        _ => true,
    }
}

fn value_matches(cell: &Value, literal: &Value) -> bool {
    match cell {
        Value::Array(items) => items.iter().any(|item| item == literal) || cell == literal,
        _ => cell == literal,
    }
}

fn eval_expr(expr: &Expr, row: &PlanRow) -> Result<Value, ServiceError> {
    match expr {
        Expr::Literal(value) => Ok(value.clone()),
        Expr::Column(name) => Ok(row.get(name).cloned().unwrap_or(Value::Null)),
        Expr::Binary { op, left, right } => {
            let l = eval_expr(left, row)?;
            let r = eval_expr(right, row)?;
            let result = match op {
                BinOp::Eq => value_matches(&l, &r),
                BinOp::Ne => !value_matches(&l, &r),
                BinOp::And => value_truthy(&l) && value_truthy(&r),
                BinOp::Or => value_truthy(&l) || value_truthy(&r),
                other => {
                    return Err(ServiceError::Unsupported(format!(
                        "jawncode plan filter operator {:?} is not supported",
                        other
                    )))
                }
            };
            Ok(Value::Bool(result))
        }
        Expr::Unary { op, expr } => match op {
            jawnql_planner::UnOp::Not => {
                let value = eval_expr(expr, row)?;
                Ok(Value::Bool(!value_truthy(&value)))
            }
            other => Err(ServiceError::Unsupported(format!(
                "jawncode plan unary operator {:?} is not supported",
                other
            ))),
        },
        other => Err(ServiceError::Unsupported(format!(
            "jawncode plan expression {:?} is not supported",
            other
        ))),
    }
}

fn eval_predicate(expr: &Expr, row: &PlanRow) -> Result<bool, ServiceError> {
    Ok(value_truthy(&eval_expr(expr, row)?))
}

fn project_rows(rows: Vec<PlanRow>, columns: &[Expr]) -> Result<Vec<PlanRow>, ServiceError> {
    let mut out = Vec::with_capacity(rows.len());
    for row in rows {
        let mut projected = PlanRow::new();
        for column in columns {
            match column {
                Expr::Column(name) => {
                    projected.insert(name.clone(), row.get(name).cloned().unwrap_or(Value::Null));
                }
                Expr::Literal(value) => {
                    projected.insert(value_to_column_name(value), value.clone());
                }
                other => {
                    return Err(ServiceError::Unsupported(format!(
                        "jawncode plan projection {:?} is not supported",
                        other
                    )))
                }
            }
        }
        out.push(projected);
    }
    Ok(out)
}

fn value_to_column_name(value: &Value) -> String {
    match value {
        Value::Text(text) => text.clone(),
        other => format!("{:?}", other),
    }
}

fn scan_table(plan: &Plan) -> Result<&str, ServiceError> {
    match plan {
        Plan::Scan { table, .. } => Ok(table.as_str()),
        other => Err(ServiceError::Unsupported(format!(
            "jawncode plan search input must be a scan, got {:?}",
            other
        ))),
    }
}

/// Execute a lowered jawncode plan against `source`: Scan, Search(Fts),
/// Filter, Project and Limit over the native index rows. Any other node or
/// expression is refused (`SVC_UNSUPPORTED`) rather than guessed.
pub fn execute_plan(plan: &Plan, source: &dyn ReadRowSource) -> Result<Vec<PlanRow>, ServiceError> {
    match plan {
        Plan::Scan { table, columns } => {
            let rows = source.scan(table)?;
            if columns.is_empty() {
                Ok(rows)
            } else {
                let exprs: Vec<Expr> = columns.iter().map(|c| Expr::col(c.as_str())).collect();
                project_rows(rows, &exprs)
            }
        }
        Plan::Search { input, kind, query } => {
            let table = scan_table(input)?;
            source.search(table, *kind, query)
        }
        Plan::Filter { input, predicate } => {
            let rows = execute_plan(input, source)?;
            let mut kept = Vec::new();
            for row in rows {
                if eval_predicate(predicate, &row)? {
                    kept.push(row);
                }
            }
            Ok(kept)
        }
        Plan::Project { input, columns } => {
            let rows = execute_plan(input, source)?;
            project_rows(rows, columns)
        }
        Plan::Limit { input, limit, offset } => {
            let rows = execute_plan(input, source)?;
            Ok(rows
                .into_iter()
                .skip(*offset as usize)
                .take(*limit as usize)
                .collect())
        }
        other => Err(ServiceError::Unsupported(format!(
            "jawncode plan node {:?} is not supported",
            other
        ))),
    }
}

/// One executed read-capability row: the capability name and its compiled IR.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ReadCapabilityRow {
    /// Capability name (`jawncode_index` primary key).
    pub name: String,
    /// The row's compiled canonical IR.
    pub ir: String,
}

fn row_text(row: &PlanRow, column: &str) -> String {
    match row.get(column) {
        Some(Value::Text(text)) => text.clone(),
        _ => String::new(),
    }
}

/// Lower and execute a read-capability lookup in the service: the rows of
/// `lower_capability_read` evaluated over the native index rows.
pub fn read_capability_rows(
    index: &JawncodeIndex,
    query: &str,
    surface: Option<&str>,
    app: Option<&str>,
    limit: u64,
) -> Result<Vec<ReadCapabilityRow>, ServiceError> {
    let plan = lower_capability_read(query, surface, app, limit);
    let rows = execute_plan(&plan, &JawncodeRowSource::new(index))?;
    read_rows_from_plan_rows(rows)
}

/// Lower and execute a read-capability lookup against the native FTS/vector
/// index (`JawncodeFtsIndex`), ranking with BM25 plus an optional dense query
/// vector; falls back to the row scan when the index is empty/unavailable.
pub fn read_capability_rows_native(
    index: &JawncodeIndex,
    fts: &JawncodeFtsIndex,
    vector: Option<&[f32]>,
    query: &str,
    surface: Option<&str>,
    app: Option<&str>,
    limit: u64,
) -> Result<Vec<ReadCapabilityRow>, ServiceError> {
    let plan = lower_capability_read(query, surface, app, limit);
    let source = NativeJawncodeSource::new(index, fts).with_vector(vector);
    let rows = execute_plan(&plan, &source)?;
    read_rows_from_plan_rows(rows)
}

fn read_rows_from_plan_rows(rows: Vec<PlanRow>) -> Result<Vec<ReadCapabilityRow>, ServiceError> {
    Ok(rows
        .into_iter()
        .map(|row| ReadCapabilityRow {
            name: row_text(&row, "name"),
            ir: row_text(&row, "ir"),
        })
        .collect())
}

/// One argument of a lowered program call.
#[derive(Debug, Clone, PartialEq)]
pub enum LoweredProgramArg {
    /// A literal typed value.
    Literal(CapValue),
    /// `$name` referring to an earlier top-level `let` result.
    Result(String),
}

/// One lowered program step (mirrors `ProgramStep`, spelled for service IR).
#[derive(Debug, Clone, PartialEq)]
pub enum LoweredProgramStep {
    /// A call to a declared capability with its effect/group/fingerprint.
    Call {
        /// Capability name.
        capability: String,
        /// Arguments sorted by slot name.
        args: BTreeMap<String, LoweredProgramArg>,
        /// Declared capability effect.
        effect: String,
        /// Declared capability group.
        group: String,
        /// Whether the capability needs the fingerprint unlock.
        fingerprint: bool,
        /// Top-level `let` result binding, when present.
        bind: Option<String>,
    },
    /// Try the branches in order; the first success wins.
    Fallback {
        /// The plain-call branches.
        steps: Vec<LoweredProgramStep>,
    },
    /// Run the wrapped call; a failure becomes `nil`.
    Optional {
        /// The wrapped call.
        step: Box<LoweredProgramStep>,
    },
    /// Retry the wrapped call up to `attempts` total tries.
    Retry {
        /// Total attempts (1..=5).
        attempts: u32,
        /// The wrapped call.
        step: Box<LoweredProgramStep>,
    },
}

/// A compiled program lowered for service execution, with its structured
/// `when`/`every` preserved and every call carrying its effect metadata.
#[derive(Debug, Clone, PartialEq)]
pub struct LoweredProgram {
    /// Program name.
    pub name: String,
    /// Steps in source order.
    pub steps: Vec<LoweredProgramStep>,
    /// Least upper bound of the steps' effects.
    pub effect: String,
    /// Whether any step needs the fingerprint unlock.
    pub fingerprint: bool,
    /// Structured `when` conditions, when declared.
    pub when: Option<Vec<Condition>>,
    /// Structured `every` schedule, when declared.
    pub schedule: Option<Schedule>,
}

/// Lower one compiled program step into service IR.
pub fn lower_program_step(step: &ProgramStep) -> LoweredProgramStep {
    match step {
        ProgramStep::Call {
            capability,
            args,
            effect,
            group,
            fingerprint,
            bind,
        } => LoweredProgramStep::Call {
            capability: capability.clone(),
            args: args
                .iter()
                .map(|(slot, arg)| {
                    let lowered = match arg {
                        ProgramArg::Literal(value) => LoweredProgramArg::Literal(value.clone()),
                        ProgramArg::Result(name) => LoweredProgramArg::Result(name.clone()),
                    };
                    (slot.clone(), lowered)
                })
                .collect(),
            effect: effect.clone(),
            group: group.clone(),
            fingerprint: *fingerprint,
            bind: bind.clone(),
        },
        ProgramStep::Fallback { steps } => LoweredProgramStep::Fallback {
            steps: steps.iter().map(lower_program_step).collect(),
        },
        ProgramStep::Optional { step } => LoweredProgramStep::Optional {
            step: Box::new(lower_program_step(step)),
        },
        ProgramStep::Retry { attempts, step } => LoweredProgramStep::Retry {
            attempts: *attempts,
            step: Box::new(lower_program_step(step)),
        },
    }
}

/// Lower a compiled program into the service's execution IR.
pub fn lower_program(program: &ProgramDef) -> LoweredProgram {
    LoweredProgram {
        name: program.name.clone(),
        steps: program.steps.iter().map(lower_program_step).collect(),
        effect: program.effect.clone(),
        fingerprint: program.fingerprint,
        when: program.when.clone(),
        schedule: program.schedule.clone(),
    }
}

/// The closed allow-list and confirmation gate carried at the service boundary.
/// The Perl policy layer decides which capabilities may run and whether a
/// confirmation was given; the crate only records `requires_confirmation` and
/// refuses anything outside the list (no arbitrary evaluation). Default is
/// deny-all; [`CapabilityPolicy::read_only`] allows read capabilities.
#[derive(Debug, Clone, Default)]
pub struct CapabilityPolicy {
    allowed: BTreeSet<String>,
    confirmed: BTreeSet<String>,
    allow_all_reads: bool,
}

/// The policy decision for one capability call: the effect metadata the Perl
/// layer gates on (carried, never evaluated here).
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct DispatchDecision {
    /// Capability name.
    pub capability: String,
    /// Effect keyword (`read`/`effect`/`write`/`compute`).
    pub effect: String,
    /// Group keyword.
    pub group: String,
    /// Whether the fingerprint unlock is required.
    pub fingerprint: bool,
    /// Whether a confirmation is required (and was given).
    pub requires_confirmation: bool,
}

fn capability_fingerprint(def: &CapabilityDef) -> bool {
    def.effect.as_deref() == Some("compute")
        || matches!(def.function.as_deref(), Some("compute") | Some("run_command"))
}

impl CapabilityPolicy {
    /// A deny-all policy.
    pub fn new() -> Self {
        CapabilityPolicy::default()
    }

    /// Allow every read capability (effect `read` or absent) without a
    /// confirmation; non-read capabilities stay denied.
    pub fn read_only() -> Self {
        CapabilityPolicy {
            allow_all_reads: true,
            ..CapabilityPolicy::default()
        }
    }

    /// Allow all read capabilities.
    pub fn allow_all_reads(&mut self) {
        self.allow_all_reads = true;
    }

    /// Allow one capability by name (its allow-list entry).
    pub fn allow(&mut self, capability: &str) {
        self.allowed.insert(capability.to_string());
    }

    /// Record that a capability's confirmation has been given.
    pub fn confirm(&mut self, capability: &str) {
        self.confirmed.insert(capability.to_string());
    }

    /// Whether `def` is inside the closed allow-list.
    pub fn is_allowed(&self, def: &CapabilityDef) -> bool {
        if self.allowed.contains(&def.name) {
            return true;
        }
        if !self.allow_all_reads {
            return false;
        }
        matches!(def.effect.as_deref(), Some("read") | None)
    }

    /// Authorize one capability call: deny-list refusal first
    /// (`capability_not_allowed:<name>`), then a write/confirm capability
    /// without a recorded confirmation (`confirmation_required:<name>`).
    pub fn authorize(&self, def: &CapabilityDef) -> Result<DispatchDecision, ServiceError> {
        if !self.is_allowed(def) {
            return Err(ServiceError::Handler(format!(
                "capability_not_allowed:{}",
                def.name
            )));
        }
        let requires_confirmation = def.requires_confirmation();
        if requires_confirmation && !self.confirmed.contains(&def.name) {
            return Err(ServiceError::Handler(format!(
                "confirmation_required:{}",
                def.name
            )));
        }
        Ok(DispatchDecision {
            capability: def.name.clone(),
            effect: def.effect.clone().unwrap_or_else(|| "read".to_string()),
            group: def.group.clone().unwrap_or_else(|| "records".to_string()),
            fingerprint: capability_fingerprint(def),
            requires_confirmation,
        })
    }
}

/// One executed capability call recorded for the caller's policy layer: the
/// resolved arguments and the compile-time effect metadata.
#[derive(Debug, Clone, PartialEq)]
pub struct ProgramCallRecord {
    /// Target capability name.
    pub capability: String,
    /// Resolved arguments (literal or `$result` value), sorted by slot.
    pub args: BTreeMap<String, CapValue>,
    /// Capability effect (`read`/`effect`/`write`/`compute`).
    pub effect: String,
    /// Capability group.
    pub group: String,
    /// Whether the capability needs the fingerprint unlock.
    pub fingerprint: bool,
    /// Whether a confirmation is required (the Perl gate decides it).
    pub requires_confirmation: bool,
    /// Top-level `let` result binding, when present.
    pub bind: Option<String>,
}

/// The outcome of executing a lowered program against the native index.
#[derive(Debug, Clone, PartialEq)]
pub struct ProgramRun {
    /// The program's last value (`nil` when the `when` gate is false).
    pub value: CapValue,
    /// Program effect upper bound.
    pub effect: String,
    /// Whether any step needs the fingerprint unlock.
    pub fingerprint: bool,
    /// Executed call records in order.
    pub calls: Vec<ProgramCallRecord>,
}

fn capability_ir_with_source(
    capability: &str,
    source: &dyn ReadRowSource,
) -> Result<String, ServiceError> {
    let plan = lower_capability_name_read(capability);
    let rows = execute_plan(&plan, source)?;
    let row = rows
        .into_iter()
        .next()
        .ok_or_else(|| ServiceError::Handler(format!("unknown_capability:{}", capability)))?;
    Ok(row_text(&row, "ir"))
}

fn resolve_lowered_arg(
    arg: &LoweredProgramArg,
    bound: &BTreeMap<String, CapValue>,
) -> Result<CapValue, ServiceError> {
    match arg {
        LoweredProgramArg::Literal(value) => Ok(value.clone()),
        LoweredProgramArg::Result(name) => bound
            .get(name)
            .cloned()
            .ok_or_else(|| ServiceError::Handler(format!("missing_result:{}", name))),
    }
}

fn run_lowered_step(
    step: &LoweredProgramStep,
    index: &JawncodeIndex,
    policy: &CapabilityPolicy,
    source: &dyn ReadRowSource,
    bound: &mut BTreeMap<String, CapValue>,
    calls: &mut Vec<ProgramCallRecord>,
) -> Result<CapValue, ServiceError> {
    match step {
        LoweredProgramStep::Call {
            capability,
            args,
            effect,
            group,
            fingerprint,
            bind,
        } => {
            let mut resolved: BTreeMap<String, CapValue> = BTreeMap::new();
            for (slot, arg) in args {
                resolved.insert(slot.clone(), resolve_lowered_arg(arg, bound)?);
            }
            let def = index.registry().plan(capability);
            let requires_confirmation = def.map(|d| d.requires_confirmation()).unwrap_or(false);
            calls.push(ProgramCallRecord {
                capability: capability.clone(),
                args: resolved,
                effect: effect.clone(),
                group: group.clone(),
                fingerprint: *fingerprint,
                requires_confirmation,
                bind: bind.clone(),
            });
            let def = def.ok_or_else(|| {
                ServiceError::Handler(format!("unknown_capability:{}", capability))
            })?;
            policy.authorize(def)?;
            let ir = capability_ir_with_source(capability, source)?;
            let value = CapValue::Text(ir);
            if let Some(name) = bind {
                bound.insert(name.clone(), value.clone());
            }
            Ok(value)
        }
        LoweredProgramStep::Fallback { steps } => {
            let mut last_err: Option<ServiceError> = None;
            for branch in steps {
                match run_lowered_step(branch, index, policy, source, bound, calls) {
                    Ok(value) => return Ok(value),
                    Err(err) => last_err = Some(err),
                }
            }
            Err(last_err.unwrap_or_else(|| {
                ServiceError::Handler("fallback had no branch".to_string())
            }))
        }
        LoweredProgramStep::Optional { step } => {
            match run_lowered_step(step, index, policy, source, bound, calls) {
                Ok(value) => Ok(value),
                Err(_) => Ok(CapValue::Atom("nil".to_string())),
            }
        }
        LoweredProgramStep::Retry { attempts, step } => {
            let mut last_err: Option<ServiceError> = None;
            for _ in 0..(*attempts).max(1) {
                match run_lowered_step(step, index, policy, source, bound, calls) {
                    Ok(value) => return Ok(value),
                    Err(err) => last_err = Some(err),
                }
            }
            Err(last_err.unwrap_or_else(|| {
                ServiceError::Handler("retry exhausted".to_string())
            }))
        }
    }
}

/// Execute a compiled program against the service's native index: the
/// structured `when` is checked against `ctx` first (a false gate returns
/// `nil` without calls), then each lowered step resolves its literal/`$result`
/// arguments and reads the target capability's row through the lowered read
/// plan. Fallback tries branches in order, optional swallows a failure into
/// `nil`, and retry runs up to `attempts` total tries — mirroring
/// `jawnql_jawncode::Vm::run_program` and `CapabilityLang.pm`.
/// Execute a compiled program under an explicit closed allow-list/confirm
/// policy and native-index read source.
pub fn run_program_with_policy_and_source(
    program: &ProgramDef,
    index: &JawncodeIndex,
    ctx: &VmContext,
    policy: &CapabilityPolicy,
    source: &dyn ReadRowSource,
) -> Result<ProgramRun, ServiceError> {
    if !vm_condition_ok(program.when.as_deref(), ctx) {
        return Ok(ProgramRun {
            value: CapValue::Atom("nil".to_string()),
            effect: program.effect.clone(),
            fingerprint: program.fingerprint,
            calls: Vec::new(),
        });
    }
    let lowered = lower_program(program);
    run_lowered_program_with_policy_and_source(&lowered, index, ctx, policy, source)
}

/// Execute a compiled program under the default read-only policy.
pub fn run_program(
    program: &ProgramDef,
    index: &JawncodeIndex,
    ctx: &VmContext,
) -> Result<ProgramRun, ServiceError> {
    run_program_with_policy(program, index, ctx, &CapabilityPolicy::read_only())
}

/// Execute a compiled program under an explicit closed allow-list/confirm
/// policy (row-scan reads).
pub fn run_program_with_policy(
    program: &ProgramDef,
    index: &JawncodeIndex,
    ctx: &VmContext,
    policy: &CapabilityPolicy,
) -> Result<ProgramRun, ServiceError> {
    if !vm_condition_ok(program.when.as_deref(), ctx) {
        return Ok(ProgramRun {
            value: CapValue::Atom("nil".to_string()),
            effect: program.effect.clone(),
            fingerprint: program.fingerprint,
            calls: Vec::new(),
        });
    }
    let lowered = lower_program(program);
    run_lowered_program_with_policy(&lowered, index, ctx, policy)
}

/// Execute an already lowered program under the default read-only policy.
pub fn run_lowered_program(
    program: &LoweredProgram,
    index: &JawncodeIndex,
    ctx: &VmContext,
) -> Result<ProgramRun, ServiceError> {
    run_lowered_program_with_policy(program, index, ctx, &CapabilityPolicy::read_only())
}

/// Execute an already lowered program under an explicit closed allow-list /
/// confirmation policy (row-scan reads).
pub fn run_lowered_program_with_policy(
    program: &LoweredProgram,
    index: &JawncodeIndex,
    ctx: &VmContext,
    policy: &CapabilityPolicy,
) -> Result<ProgramRun, ServiceError> {
    let source = JawncodeRowSource::new(index);
    run_lowered_program_with_policy_and_source(program, index, ctx, policy, &source)
}

/// Execute an already lowered program under an explicit closed allow-list /
/// confirmation policy and a caller-chosen read source (for example the
/// native FTS/vector index).
pub fn run_lowered_program_with_policy_and_source(
    program: &LoweredProgram,
    index: &JawncodeIndex,
    ctx: &VmContext,
    policy: &CapabilityPolicy,
    source: &dyn ReadRowSource,
) -> Result<ProgramRun, ServiceError> {
    if !vm_condition_ok(program.when.as_deref(), ctx) {
        return Ok(ProgramRun {
            value: CapValue::Atom("nil".to_string()),
            effect: program.effect.clone(),
            fingerprint: program.fingerprint,
            calls: Vec::new(),
        });
    }
    let mut bound: BTreeMap<String, CapValue> = BTreeMap::new();
    let mut calls = Vec::new();
    let mut last = CapValue::Atom("nil".to_string());
    for step in &program.steps {
        last = run_lowered_step(step, index, policy, source, &mut bound, &mut calls)?;
    }
    Ok(ProgramRun {
        value: last,
        effect: program.effect.clone(),
        fingerprint: program.fingerprint,
        calls,
    })
}

/// Dispatch one capability by name through the closed allow-list and confirm
/// gate. A read capability runs its lowered name plan; any authorized call
/// reports its dispatch decision and call record (write app routes stay with
/// the Perl layer).
pub fn dispatch_capability(
    index: &JawncodeIndex,
    policy: &CapabilityPolicy,
    capability: &str,
    args: &BTreeMap<String, CapValue>,
    ctx: &VmContext,
) -> Result<ProgramRun, ServiceError> {
    let def = index
        .registry()
        .plan(capability)
        .ok_or_else(|| ServiceError::Handler(format!("unknown_capability:{}", capability)))?;
    let decision = policy.authorize(def)?;
    let program = LoweredProgram {
        name: format!("dispatch_{}", capability),
        steps: vec![LoweredProgramStep::Call {
            capability: capability.to_string(),
            args: args
                .iter()
                .map(|(slot, value)| {
                    (slot.clone(), LoweredProgramArg::Literal(value.clone()))
                })
                .collect(),
            effect: decision.effect.clone(),
            group: decision.group.clone(),
            fingerprint: decision.fingerprint,
            bind: None,
        }],
        effect: decision.effect,
        fingerprint: decision.fingerprint,
        when: None,
        schedule: None,
    };
    run_lowered_program_with_policy(&program, index, ctx, policy)
}

/// Compile program source text and run every program it defines against the
/// index under the read-only policy.
pub fn compile_and_run_programs(
    source: &str,
    index: &JawncodeIndex,
    ctx: &VmContext,
) -> Result<Vec<(String, ProgramRun)>, ServiceError> {
    compile_and_run_programs_with_policy(source, index, ctx, &CapabilityPolicy::read_only())
}

/// Compile program source text and run every program it defines under an
/// explicit closed allow-list/confirm policy and a caller-chosen read source.
pub fn compile_and_run_programs_with_policy_and_source(
    source: &str,
    index: &JawncodeIndex,
    ctx: &VmContext,
    policy: &CapabilityPolicy,
    row_source: &dyn ReadRowSource,
) -> Result<Vec<(String, ProgramRun)>, ServiceError> {
    let compiled = jawnql_jawncode::compile_source(source)
        .map_err(|err| ServiceError::Handler(format!("program compile: {}", err)))?;
    let mut out = Vec::new();
    for program in &compiled.programs {
        out.push((
            program.name.clone(),
            run_program_with_policy_and_source(program, index, ctx, policy, row_source)?,
        ));
    }
    Ok(out)
}

/// Compile program source text and run every program it defines under an
/// explicit closed allow-list/confirm policy (row-scan reads).
pub fn compile_and_run_programs_with_policy(
    source: &str,
    index: &JawncodeIndex,
    ctx: &VmContext,
    policy: &CapabilityPolicy,
) -> Result<Vec<(String, ProgramRun)>, ServiceError> {
    let row_source = JawncodeRowSource::new(index);
    compile_and_run_programs_with_policy_and_source(
        source,
        index,
        ctx,
        policy,
        &row_source,
    )
}

/// The set of capability names referenced by a program's calls (for the
/// caller's allow-list check before execution).
pub fn program_capabilities(program: &LoweredProgram) -> BTreeSet<String> {
    fn walk(step: &LoweredProgramStep, out: &mut BTreeSet<String>) {
        match step {
            LoweredProgramStep::Call { capability, .. } => {
                out.insert(capability.clone());
            }
            LoweredProgramStep::Fallback { steps } => {
                for branch in steps {
                    walk(branch, out);
                }
            }
            LoweredProgramStep::Optional { step } | LoweredProgramStep::Retry { step, .. } => {
                walk(step, out)
            }
        }
    }
    let mut out = BTreeSet::new();
    for step in &program.steps {
        walk(step, &mut out);
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;
    use jawnql_planner::BinOp;

    const SOURCE: &str = r#"
(define-capability (mailbox_count_threads)
  (words "count threads in a folder")
  (desc "count threads in a folder")
  (effect :read)
  (group :comms)
  (surfaces :voice :guide)
  (applies :computer :server)
  (does (app "mailbox" "count_threads" (folder $folder)))
  (slots
    (folder string "which folder" required "which folder")
  )
)
(define-capability (notes_search)
  (words "search notes by text")
  (desc "search notes by text")
  (effect :read)
  (group :records)
  (surfaces :guide)
  (does (app "notes" "search" (query $query)))
  (slots (query string "the words" required "what to search for"))
)
"#;

    #[test]
    fn read_capability_lowers_to_an_fts_search_over_the_index() {
        let plan = lower_capability_read("count threads", None, None, 5);
        let Plan::Limit { input, limit, offset } = &plan else {
            panic!("expected a limit, got {plan:?}");
        };
        assert_eq!(*limit, 5);
        assert_eq!(*offset, 0);
        let Plan::Project { input, columns } = input.as_ref() else {
            panic!("expected a project, got {input:?}");
        };
        assert_eq!(columns.len(), 2);
        let Plan::Search { input, kind, query } = input.as_ref() else {
            panic!("expected a search, got {input:?}");
        };
        assert_eq!(*kind, SearchKind::Fts);
        assert_eq!(query, "count threads");
        let Plan::Scan { table, columns } = input.as_ref() else {
            panic!("expected a scan, got {input:?}");
        };
        assert_eq!(table, "jawncode_index");
        assert!(columns.is_empty());
    }

    #[test]
    fn app_and_surface_become_filter_predicates_and_limit_is_at_least_one() {
        let plan = lower_capability_read("threads", Some("voice"), Some("mailbox"), 0);
        // Walk the plan: Limit -> Project -> Filter(surface) -> Filter(app) -> Search.
        let Plan::Limit { input, limit, .. } = &plan else {
            panic!("expected a limit");
        };
        assert_eq!(*limit, 1);
        let Plan::Project { input, .. } = input.as_ref() else {
            panic!("expected a project");
        };
        let Plan::Filter { input, predicate } = input.as_ref() else {
            panic!("expected a surface filter");
        };
        assert_eq!(
            predicate,
            &Expr::Binary {
                op: BinOp::Eq,
                left: Box::new(Expr::Column("surfaces".to_string())),
                right: Box::new(Expr::Literal(Value::Text("voice".to_string()))),
            }
        );
        let Plan::Filter { input, predicate } = input.as_ref() else {
            panic!("expected an app filter");
        };
        assert_eq!(
            predicate,
            &Expr::Binary {
                op: BinOp::Eq,
                left: Box::new(Expr::Column("app".to_string())),
                right: Box::new(Expr::Literal(Value::Text("mailbox".to_string()))),
            }
        );
        assert!(matches!(input.as_ref(), Plan::Search { .. }));
    }

    #[test]
    fn lowered_read_plan_executes_against_the_index_rows() {
        let index = JawncodeIndex::from_sources(&[SOURCE]).unwrap();
        let rows = read_capability_rows(&index, "count threads in a folder", Some("voice"), Some("mailbox"), 5)
            .expect("read plan runs");
        assert_eq!(rows.len(), 1, "rows: {:?}", rows);
        assert_eq!(rows[0].name, "mailbox_count_threads");
        assert!(rows[0].ir.contains("mailbox_count_threads"));

        // The surface filter excludes the notes capability on voice.
        let no_hits = read_capability_rows(&index, "search notes", Some("voice"), None, 5).unwrap();
        assert!(no_hits.iter().all(|row| row.name != "notes_search"), "rows: {:?}", no_hits);

        // A limit of 0 clamps to 1 (lowering), and no query terms matches nothing.
        let none = read_capability_rows(&index, "zzzzz", None, None, 0).unwrap();
        assert!(none.is_empty());
    }

    #[test]
    fn read_plan_executes_scan_project_and_limit_generally() {
        let index = JawncodeIndex::from_sources(&[SOURCE]).unwrap();
        let source = JawncodeRowSource::new(&index);
        let plan = Plan::scan("jawncode_index")
            .filter(Expr::eq(
                Expr::col("app"),
                Expr::lit(Value::Text("notes".to_string())),
            ))
            .project(vec![Expr::col("name")])
            .limit(1);
        let rows = execute_plan(&plan, &source).expect("scan plan runs");
        assert_eq!(rows.len(), 1);
        assert_eq!(rows[0].get("name"), Some(&Value::Text("notes_search".to_string())));
        assert!(rows[0].get("ir").is_none(), "projection keeps only name");

        // Unsupported plan shapes are refused, never guessed.
        let unsupported = Plan::scan("jawncode_index").filter(Expr::Binary {
            op: BinOp::Add,
            left: Box::new(Expr::Column("name".to_string())),
            right: Box::new(Expr::Literal(Value::Int(1))),
        });
        assert_eq!(
            execute_plan(&unsupported, &source).unwrap_err().code(),
            "SVC_UNSUPPORTED"
        );
    }

    const PROGRAM_SOURCE: &str = r#"
(define-capability (inbox_count)
  (words "count threads")
  (desc "count threads in a folder")
  (effect :read)
  (group :comms)
  (slots (folder string "which folder" required "which folder"))
  (does (app "email" "count" (folder $folder)))
)
(define-capability (pace_report)
  (words "programming pace")
  (desc "report how much programming is done")
  (effect :read)
  (slots (since string "since when"))
  (does (tool "measure" (since $since)))
)
(define-capability (nudge)
  (words "nudge")
  (desc "send a quiet nudge")
  (effect :write)
  (group :records)
  (slots (level string "nudge level"))
  (does (app "clock" "nudge" (level $level)))
)
(define-capability (fetch_a)
  (words "fetch a")
  (desc "fetch from source a")
  (effect :read)
  (slots (id number "id to fetch"))
  (does (app "fetch" "a" (id $id)))
)
(program evening
  (when (time "18:00" "22:00") (setting "music" "enabled" :on))
  (every (day "20:30"))
  (let projects (call "inbox_count" (folder "inbox")))
  (call "pace_report" (since "week"))
  (optional (call "nudge" (level "quiet")))
  (fallback (call "fetch_a" (id 1)) (call "pace_report" (since "day")))
  (retry 2 (call "inbox_count" (folder "projects")))
  (call "pace_report" (since $projects))
)
"#;

    fn program_index() -> (JawncodeIndex, Vec<ProgramDef>) {
        let compiled = jawnql_jawncode::compile_source(PROGRAM_SOURCE).unwrap();
        let mut index = JawncodeIndex::new();
        index.registry_mut().add_source(PROGRAM_SOURCE).unwrap();
        (index, compiled.programs)
    }

    #[test]
    fn program_lowering_carries_effect_args_wrappers_and_schedule() {
        let (_, programs) = program_index();
        let lowered = lower_program(&programs[0]);
        assert_eq!(lowered.name, "evening");
        assert_eq!(lowered.effect, "write");
        assert!(!lowered.fingerprint);
        assert!(lowered.when.is_some());
        assert!(lowered.schedule.is_some());
        let caps = program_capabilities(&lowered);
        assert!(caps.contains("inbox_count"));
        assert!(caps.contains("pace_report"));
        assert!(caps.contains("nudge"));
        assert!(caps.contains("fetch_a"));

        // The let's bind rides on the call and sorts its args by slot.
        let LoweredProgramStep::Call { capability, args, effect, group, bind, .. } = &lowered.steps[0]
        else {
            panic!("expected the let call first, got {:?}", lowered.steps[0]);
        };
        assert_eq!(capability, "inbox_count");
        assert_eq!(effect, "read");
        assert_eq!(group, "comms");
        assert_eq!(bind.as_deref(), Some("projects"));
        assert_eq!(
            args.get("folder"),
            Some(&LoweredProgramArg::Literal(CapValue::Text("inbox".to_string())))
        );

        // Wrappers survive lowering with their attempts.
        let retry = lowered
            .steps
            .iter()
            .find(|step| matches!(step, LoweredProgramStep::Retry { .. }))
            .expect("a retry step");
        assert!(matches!(retry, LoweredProgramStep::Retry { attempts: 2, .. }));
    }

    #[test]
    fn program_runs_against_the_index_with_fallback_optional_retry_and_let() {
        let (mut index, programs) = program_index();
        // fetch_a is compiled into the program but absent from the service index:
        // the fallback's first branch fails at run time and the second runs.
        assert!(index.remove("fetch_a"));
        let mut ctx = VmContext::default();
        ctx.now_ms = Some(0);
        ctx.minute = Some(19 * 60); // 19:00 inside the 18:00-22:00 when.
        ctx.app_state.insert(
            "music/enabled".to_string(),
            jawnql_jawncode::SettingValue::Bool(true),
        );
        let run = run_program(&programs[0], &index, &ctx).expect("program runs");
        // Calls: inbox_count(let), pace_report, optional(nudge), fallback(fetch_a fail -> pace_report),
        // retry(inbox_count), final pace_report($projects).
        let caps: Vec<&str> = run.calls.iter().map(|c| c.capability.as_str()).collect();
        assert_eq!(
            caps,
            vec![
                "inbox_count",
                "pace_report",
                "nudge",
                "fetch_a",
                "pace_report",
                "inbox_count",
                "pace_report",
            ]
        );
        // The final call's $result arg resolved to the earlier let's value (the IR text).
        let last = run.calls.last().unwrap();
        assert!(
            matches!(last.args.get("since"), Some(CapValue::Text(text)) if text.contains("inbox_count")),
            "since: {:?}",
            last.args.get("since")
        );
        // The program's value is the last call's returned capability IR.
        assert!(matches!(run.value, CapValue::Text(ref text) if text.contains("pace_report")));

        // The when gate refuses outside the window without running any call.
        ctx.minute = Some(12 * 60);
        let gated = run_program(&programs[0], &index, &ctx).expect("gated program returns nil");
        assert!(gated.calls.is_empty());
        assert_eq!(gated.value, CapValue::Atom("nil".to_string()));
    }

    #[test]
    fn missing_capability_fails_unless_wrapped_and_optional_swallows_it() {
        // The compiler accepts nope (it is declared), but the service index only
        // holds known: the read plan finds no row for nope at run time.
        let index = JawncodeIndex::from_sources(&[r#"
(define-capability (known)
  (words "known")
  (desc "a known capability")
  (effect :read)
  (does (app "app" "known"))
)
"#])
        .unwrap();
        let source = r#"
(define-capability (known)
  (words "known")
  (desc "a known capability")
  (effect :read)
  (does (app "app" "known"))
)
(define-capability (nope)
  (words "nope")
  (desc "an unindexed capability")
  (effect :read)
  (does (app "app" "nope"))
)
(program wrapped
  (optional (call "nope"))
  (fallback (call "nope") (call "known"))
)
(program bare
  (call "nope")
)
"#;
        let compiled = jawnql_jawncode::compile_source(source).unwrap();
        let ctx = VmContext::default();
        let wrapped = run_program(&compiled.programs[0], &index, &ctx).expect("wrapped runs");
        assert_eq!(
            wrapped.calls.iter().map(|c| c.capability.as_str()).collect::<Vec<_>>(),
            vec!["nope", "nope", "known"]
        );
        assert!(matches!(wrapped.value, CapValue::Text(ref text) if text.contains("known")));

        let err = run_program(&compiled.programs[1], &index, &ctx).unwrap_err();
        assert_eq!(err.code(), "SVC_HANDLER_ERROR");
        assert!(err.to_string().contains("unknown_capability:nope"));
    }

    #[test]
    fn dispatch_policy_gates_reads_writes_and_confirmation() {
        let (index, _) = program_index();
        let ctx = VmContext::default();
        let args = BTreeMap::new();

        // Default policy is deny-all.
        let denied = dispatch_capability(&index, &CapabilityPolicy::new(), "inbox_count", &args, &ctx)
            .unwrap_err();
        assert!(denied.to_string().contains("capability_not_allowed:inbox_count"));

        // read_only allows reads and records their effect metadata.
        let run = dispatch_capability(&index, &CapabilityPolicy::read_only(), "inbox_count", &args, &ctx)
            .expect("read dispatch");
        assert_eq!(run.calls.len(), 1);
        assert_eq!(run.calls[0].effect, "read");
        assert_eq!(run.calls[0].group, "comms");
        assert!(!run.calls[0].requires_confirmation);

        // A write capability needs both an allow-list entry and a confirmation.
        let denied = dispatch_capability(&index, &CapabilityPolicy::read_only(), "nudge", &args, &ctx)
            .unwrap_err();
        assert!(denied.to_string().contains("capability_not_allowed:nudge"));
        let mut policy = CapabilityPolicy::read_only();
        policy.allow("nudge");
        let unconfirmed = dispatch_capability(&index, &policy, "nudge", &args, &ctx).unwrap_err();
        assert!(unconfirmed.to_string().contains("confirmation_required:nudge"));
        policy.confirm("nudge");
        let run = dispatch_capability(&index, &policy, "nudge", &args, &ctx)
            .expect("confirmed write dispatch");
        assert_eq!(run.effect, "write");
        assert_eq!(run.calls[0].effect, "write");
        assert!(run.calls[0].requires_confirmation);

        // Program execution under read_only refuses a write step instead of
        // silently running it; the optional wrapper swallows the refusal.
        let compiled = jawnql_jawncode::compile_source(
            r#"
(define-capability (nudge)
  (words "nudge") (desc "nudge")
  (effect :write) (group :records)
  (does (app "clock" "nudge"))
)
(program write_only
  (call "nudge")
)
"#,
        )
        .unwrap();
        let mut idx = JawncodeIndex::new();
        idx.registry_mut()
            .add_source(
                r#"
(define-capability (nudge)
  (words "nudge") (desc "nudge")
  (effect :write) (group :records)
  (does (app "clock" "nudge"))
)
"#,
            )
            .unwrap();
        let err = run_program(&compiled.programs[0], &idx, &ctx).unwrap_err();
        assert!(err.to_string().contains("capability_not_allowed:nudge"));
    }

    #[cfg(feature = "service")]
    #[test]
    fn native_index_serves_ranked_read_plan_with_vector_and_row_fallback() {
        let index = JawncodeIndex::from_sources(&[SOURCE]).unwrap();
        let plain = index.native_index();
        let rows = read_capability_rows_native(
            &index,
            &plain,
            None,
            "count threads in a folder",
            Some("voice"),
            Some("mailbox"),
            5,
        )
        .unwrap();
        assert_eq!(rows.len(), 1);
        assert_eq!(rows[0].name, "mailbox_count_threads");

        // Surface filter applies over the ranked native hits.
        let notes = read_capability_rows_native(&index, &plain, None, "search notes", Some("guide"), None, 5)
            .unwrap();
        assert_eq!(notes.len(), 1);
        assert_eq!(notes[0].name, "notes_search");
        let none = read_capability_rows_native(&index, &plain, None, "search notes", Some("voice"), None, 5)
            .unwrap();
        assert!(none.is_empty());
        // Limit applies to the ranked rows.
        let limited = read_capability_rows_native(
            &index,
            &plain,
            None,
            "count threads search notes",
            None,
            None,
            1,
        )
        .unwrap();
        assert_eq!(limited.len(), 1);

        // Vector ranking through RetrievalIndex: mailbox [1,0], notes [0,1];
        // querying with the notes vector ranks notes first.
        let mut fts = jawnql_fts::jawncode_fts::JawncodeFtsIndex::new();
        for doc in index.documents() {
            let vector = if doc.name == "notes_search" {
                vec![0.0, 1.0]
            } else {
                vec![1.0, 0.0]
            };
            fts.upsert_fields(&doc.name, &doc.fts, &doc.search_text, Some(&vector));
        }
        let ranked = read_capability_rows_native(
            &index,
            &fts,
            Some(&[0.0, 1.0]),
            "search",
            None,
            None,
            5,
        )
        .unwrap();
        assert_eq!(
            ranked.first().map(|row| row.name.as_str()),
            Some("notes_search"),
            "rows: {:?}",
            ranked
        );

        // Empty native index falls back to the row scan.
        let empty = jawnql_fts::jawncode_fts::JawncodeFtsIndex::new();
        let fallback = read_capability_rows_native(
            &index,
            &empty,
            None,
            "count threads in a folder",
            Some("voice"),
            Some("mailbox"),
            5,
        )
        .unwrap();
        assert_eq!(fallback.len(), 1);
        assert_eq!(fallback[0].name, "mailbox_count_threads");

        // Program execution through the native source resolves capability
        // names through the same FTS path.
        let (prog_index, programs) = program_index();
        let native = prog_index.native_index();
        let source = NativeJawncodeSource::new(&prog_index, &native);
        let mut ctx = VmContext::default();
        ctx.now_ms = Some(0);
        ctx.minute = Some(19 * 60);
        ctx.app_state.insert(
            "music/enabled".to_string(),
            jawnql_jawncode::SettingValue::Bool(true),
        );
        let run = run_program_with_policy_and_source(
            &programs[0],
            &prog_index,
            &ctx,
            &CapabilityPolicy::read_only(),
            &source,
        )
        .unwrap();
        assert!(run.calls.iter().any(|call| call.capability == "inbox_count"));
    }
}
