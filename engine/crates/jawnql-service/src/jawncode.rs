//! Native jawncode at the service boundary (slice 13, job 00000786; docs/jawnql.md
//! decision 24). Wraps the in-crate `jawnql_jawncode::CapabilityRegistry` so the
//! service can serve the compiled capability index: FTS/vector index documents
//! derived from `CapabilityIndexRow::to_fts_fields()`/`search_text()` (ready for
//! the storage and change-feed wiring) and the Guide/voice one-call
//! best-capability-plus-plan lookup.

use std::collections::{BTreeMap, BTreeSet};

use jawnql_jawncode::{
    parse_program, CapValue, CapabilityIndexRow, CapabilityRegistry, Condition, FtsFields,
    JawncodeError, ProgramArg, ProgramDef, ProgramStep, RegistryHit, Schedule, Sexpr,
};
#[cfg(feature = "service")]
use jawnql_fts::jawncode_fts::JawncodeFtsIndex;

/// One capability's FTS/vector index document at the service boundary: the
/// stable key (capability name), the FTS mirror fields and the folded
/// searchable text a vector embedding derives from.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct JawncodeIndexDocument {
    /// Primary key in `jawncode_index` (the capability name).
    pub name: String,
    /// FTS mirror fields (`to_fts_fields`).
    pub fts: FtsFields,
    /// Searchable text (`search_text`), the FTS/vector input.
    pub search_text: String,
    /// The compiled canonical IR (`ir` column).
    pub ir: String,
    /// Source hash (`source_hash` column) for change detection.
    pub source_hash: String,
}

impl JawncodeIndexDocument {
    /// Derive the index document for one registry row.
    pub fn from_row(row: &CapabilityIndexRow) -> Self {
        JawncodeIndexDocument {
            name: row.name.clone(),
            fts: row.to_fts_fields(),
            search_text: row.search_text(),
            ir: row.ir.clone(),
            source_hash: row.source_hash.clone(),
        }
    }
}

/// The leaf-scoped one-call lookup outcome: the best capability the leaf's
/// recent set holds, how many scored candidates outside that set were
/// withheld, and whether the leaf should ask its hub for a deep lookup.
#[derive(Debug, Clone, PartialEq)]
pub struct JawncodeLeafLookup {
    /// The best capability inside the leaf's recent set (none when withheld-only).
    pub hit: Option<RegistryHit>,
    /// Scored candidates outside the recent set (withheld from a leaf).
    pub withheld: usize,
    /// Whether a leaf should ask its hub: rows were withheld or nothing recent matched.
    pub ask_hub: bool,
}

/// The service-boundary capability index over a compiled `CapabilityRegistry`,
/// plus the compiled `(program …)` definitions it owns. Programs are stored
/// under their normalised name, encoded as one canonical `(program-def …)`
/// line (structural, so a durable reopen restores the exact `ProgramDef`
/// without recompiling capabilities).
#[derive(Debug, Default, Clone)]
pub struct JawncodeIndex {
    registry: CapabilityRegistry,
    programs: BTreeMap<String, ProgramDef>,
}

impl JawncodeIndex {
    /// An empty index (the change feed upserts rows by name).
    pub fn new() -> Self {
        JawncodeIndex {
            registry: CapabilityRegistry::new(),
            programs: BTreeMap::new(),
        }
    }

    /// Build from registry sources (the emitted registry text).
    pub fn from_sources(sources: &[&str]) -> Result<Self, JawncodeError> {
        let mut index = JawncodeIndex::new();
        for source in sources {
            index.add_source(source)?;
        }
        Ok(index)
    }

    /// Compile and upsert one source (capabilities and any programs it
    /// defines); returns how many capabilities were stored.
    pub fn add_source(&mut self, source_text: &str) -> Result<usize, JawncodeError> {
        let compiled = jawnql_jawncode::compile_source(source_text)?;
        let count = compiled.capabilities.len();
        for def in &compiled.capabilities {
            self.registry.insert(def, source_text);
        }
        for program in compiled.programs {
            self.programs.insert(program.name.clone(), program);
        }
        Ok(count)
    }

    /// The compiled programs in name order.
    pub fn programs(&self) -> Vec<&ProgramDef> {
        self.programs.values().collect()
    }

    /// The compiled program for `name`, when indexed.
    pub fn program(&self, name: &str) -> Option<&ProgramDef> {
        self.programs.get(name)
    }

    /// How many programs are indexed.
    pub fn program_count(&self) -> usize {
        self.programs.len()
    }

    /// Upsert one program from its canonical `(program-def …)` line; returns
    /// the program name. A malformed line is refused.
    pub fn put_program_line(&mut self, line: &str) -> Result<String, JawncodeError> {
        let program = program_from_line(line)?;
        let name = program.name.clone();
        self.programs.insert(name.clone(), program);
        Ok(name)
    }

    /// Remove one program by name (the change-feed delete).
    pub fn remove_program(&mut self, name: &str) -> bool {
        self.programs.remove(name).is_some()
    }

    /// Every program as canonical lines (name order), the durable manifest.
    pub fn programs_manifest(&self) -> String {
        self.programs
            .values()
            .map(program_to_line)
            .collect::<Vec<String>>()
            .join("\n")
    }

    /// Restore programs from a manifest of canonical lines.
    pub fn apply_programs_manifest(&mut self, text: &str) -> Result<usize, JawncodeError> {
        let mut applied = 0;
        for line in text.lines() {
            let line = line.trim();
            if line.is_empty() {
                continue;
            }
            let program = program_from_line(line)?;
            self.programs.insert(program.name.clone(), program);
            applied += 1;
        }
        Ok(applied)
    }

    /// Apply a JSONL batch of native capability rows (the change feed / emit
    /// importer): each row is parsed and upserted by name.
    pub fn apply_jsonl(&mut self, text: &str) -> Result<usize, JawncodeError> {
        self.registry.apply_jsonl(text)
    }

    /// Upsert one native row by name (the change feed replace).
    pub fn apply_row(&mut self, row: CapabilityIndexRow) -> Result<(), JawncodeError> {
        self.registry.apply_row(row)
    }

    /// The wrapped registry.
    pub fn registry(&self) -> &CapabilityRegistry {
        &self.registry
    }

    /// The wrapped registry (mutable; change-feed upserts and removals).
    pub fn registry_mut(&mut self) -> &mut CapabilityRegistry {
        &mut self.registry
    }

    /// How many capabilities are indexed.
    pub fn len(&self) -> usize {
        self.registry.len()
    }

    /// Whether the index is empty.
    pub fn is_empty(&self) -> bool {
        self.registry.is_empty()
    }

    /// Every capability's FTS/vector index document, in name order.
    pub fn documents(&self) -> Vec<JawncodeIndexDocument> {
        self.registry
            .rows()
            .into_iter()
            .map(JawncodeIndexDocument::from_row)
            .collect()
    }

    /// The one document for `name`, when indexed.
    pub fn document(&self, name: &str) -> Option<JawncodeIndexDocument> {
        self.registry.get(name).map(JawncodeIndexDocument::from_row)
    }

    /// The Guide/voice one-call lookup: the best capability for `query` on
    /// `surface`, with its compiled plan, when anything scores above zero.
    pub fn lookup_best(&self, query: &str, surface: Option<&str>) -> Option<RegistryHit> {
        self.registry.lookup_best(query, surface)
    }

    /// Ranked search (surface/app filters, limit clamped 1..=50).
    pub fn search(
        &self,
        query: &str,
        surface: Option<&str>,
        app: Option<&str>,
        limit: usize,
    ) -> Vec<RegistryHit> {
        self.registry.search(query, surface, app, limit)
    }

    /// Remove a capability by name from the registry (the change-feed delete).
    pub fn remove(&mut self, name: &str) -> bool {
        self.registry.remove(name)
    }

    /// Persist every capability's FTS/vector document into the native
    /// `jawncode_index_fts` index (upsert by capability name).
    #[cfg(feature = "service")]
    pub fn sync_native(&self, fts: &mut JawncodeFtsIndex) {
        self.sync_native_with_vectors(fts, |_| None);
    }

    /// Like [`Self::sync_native`], deriving an optional dense vector for each
    /// document so vector rows are stored beside the FTS fields.
    #[cfg(feature = "service")]
    pub fn sync_native_with_vectors<F>(&self, fts: &mut JawncodeFtsIndex, vector_for: F)
    where
        F: Fn(&JawncodeIndexDocument) -> Option<Vec<f32>>,
    {
        for document in self.documents() {
            let vector = vector_for(&document);
            fts.upsert_fields(
                &document.name,
                &document.fts,
                &document.search_text,
                vector.as_deref(),
            );
        }
    }

    /// A fresh native FTS/vector index over the current capabilities.
    #[cfg(feature = "service")]
    pub fn native_index(&self) -> JawncodeFtsIndex {
        let mut fts = JawncodeFtsIndex::new();
        self.sync_native(&mut fts);
        fts
    }

    /// Import a JSONL batch of native rows (the emitter/change-feed spelling)
    /// and persist them into the native FTS/vector index.
    #[cfg(feature = "service")]
    pub fn apply_jsonl_native(
        &mut self,
        text: &str,
        fts: &mut JawncodeFtsIndex,
    ) -> Result<usize, JawncodeError> {
        let applied = self.apply_jsonl(text)?;
        self.sync_native(fts);
        Ok(applied)
    }

    /// Remove a capability from both the registry and the native FTS/vector
    /// index (the change-feed delete).
    #[cfg(feature = "service")]
    pub fn remove_native(&mut self, name: &str, fts: &mut JawncodeFtsIndex) -> bool {
        let removed = self.registry.remove(name);
        let was_indexed = fts.remove(name);
        removed || was_indexed
    }

    /// The Guide/voice one-call lookup served over the native FTS/vector
    /// index: the best indexed capability (with its compiled plan) for
    /// `query`, optionally filtered by `surface`/`app` and ranked with a dense
    /// `vector`.
    #[cfg(feature = "service")]
    pub fn lookup_best_native(
        &self,
        fts: &JawncodeFtsIndex,
        query: &str,
        surface: Option<&str>,
        app: Option<&str>,
        vector: Option<&[f32]>,
    ) -> Option<RegistryHit> {
        let mut retrieval = jawnql_fts::RetrievalQuery::new(&jawnql_fts::jawncode_fts::folded_or_query(query));
        retrieval.app = app.map(str::to_string);
        retrieval.vector = vector.map(|values| values.to_vec());
        retrieval.limit = usize::MAX / 4;
        let hits = fts.search(&retrieval).ok()?;
        for hit in hits {
            let Some(mut row_hit) = self.registry.hit(&hit.uuid) else {
                continue;
            };
            if let Some(surface) = surface {
                if !row_hit.row.surfaces.iter().any(|name| name == surface) {
                    continue;
                }
            }
            row_hit.score = (hit.score * 100.0).round() as i64;
            return Some(row_hit);
        }
        None
    }

    /// The leaf-scoped one-call lookup (docs/jawnql.md decision 24, mirroring
    /// `retrieval_search`): a leaf keeps only the recent capability names in
    /// `recent`; scored candidates outside that set are withheld and counted,
    /// and `ask_hub` tells the leaf to ask its hub for a deep lookup (the hub
    /// serves the full index through `lookup_best_native`).
    #[cfg(feature = "service")]
    pub fn lookup_best_leaf(
        &self,
        fts: &JawncodeFtsIndex,
        query: &str,
        surface: Option<&str>,
        app: Option<&str>,
        vector: Option<&[f32]>,
        recent: &BTreeSet<String>,
    ) -> JawncodeLeafLookup {
        let mut retrieval = jawnql_fts::RetrievalQuery::new(
            &jawnql_fts::jawncode_fts::folded_or_query(query),
        );
        retrieval.app = app.map(str::to_string);
        retrieval.vector = vector.map(|values| values.to_vec());
        retrieval.limit = usize::MAX / 4;
        let hits = match fts.search(&retrieval) {
            Ok(hits) => hits,
            Err(_) => {
                return JawncodeLeafLookup {
                    hit: None,
                    withheld: 0,
                    ask_hub: false,
                }
            }
        };
        let mut best: Option<RegistryHit> = None;
        let mut withheld = 0usize;
        for hit in hits {
            let Some(mut row_hit) = self.registry.hit(&hit.uuid) else {
                continue;
            };
            if let Some(surface) = surface {
                if !row_hit.row.surfaces.iter().any(|name| name == surface) {
                    continue;
                }
            }
            row_hit.score = (hit.score * 100.0).round() as i64;
            if recent.contains(&row_hit.row.name) {
                if best.is_none() {
                    best = Some(row_hit);
                }
            } else {
                withheld += 1;
            }
        }
        let ask_hub = best.is_none() || withheld > 0;
        JawncodeLeafLookup {
            hit: best,
            withheld,
            ask_hub,
        }
    }
}

fn prog_atom(text: &str) -> Sexpr {
    Sexpr::Atom(text.to_string())
}

fn prog_text(text: &str) -> Sexpr {
    Sexpr::Str(text.to_string())
}

fn prog_list(items: Vec<Sexpr>) -> Sexpr {
    Sexpr::List(items)
}

fn prog_string_at(node: Option<&Sexpr>) -> Result<String, JawncodeError> {
    match node {
        Some(Sexpr::Str(text)) => Ok(text.clone()),
        Some(Sexpr::Atom(atom)) => Ok(atom.clone()),
        _ => Err(JawncodeError::BadCapability(
            "program line expected a string".to_string(),
        )),
    }
}

fn prog_atom_at(node: Option<&Sexpr>) -> Result<String, JawncodeError> {
    match node {
        Some(Sexpr::Atom(atom)) => Ok(atom.clone()),
        Some(Sexpr::Str(text)) => Ok(text.clone()),
        _ => Err(JawncodeError::BadCapability(
            "program line expected an atom".to_string(),
        )),
    }
}

fn find_prog_field<'a>(fields: &'a [Sexpr], key: &str) -> Option<&'a [Sexpr]> {
    for field in fields {
        if let Sexpr::List(items) = field {
            if let Some(Sexpr::Atom(head)) = items.first() {
                if head == key {
                    return Some(items);
                }
            }
        }
    }
    None
}

fn prog_field_string(fields: &[Sexpr], key: &str) -> Result<String, JawncodeError> {
    let field = find_prog_field(fields, key).ok_or_else(|| {
        JawncodeError::BadCapability(format!("program line missing {}", key))
    })?;
    prog_string_at(field.get(1))
}

fn prog_field_atom(fields: &[Sexpr], key: &str) -> Result<String, JawncodeError> {
    let field = find_prog_field(fields, key).ok_or_else(|| {
        JawncodeError::BadCapability(format!("program line missing {}", key))
    })?;
    prog_atom_at(field.get(1))
}

fn cap_value_sexpr(value: &CapValue) -> Sexpr {
    match value {
        CapValue::Keyword(name) => prog_list(vec![prog_atom("kw"), prog_text(name)]),
        CapValue::Text(text) => prog_list(vec![prog_atom("text"), prog_text(text)]),
        CapValue::Int(int) => prog_list(vec![prog_atom("int"), prog_atom(&int.to_string())]),
        CapValue::Real(real) => prog_list(vec![prog_atom("real"), prog_atom(&format!("{}", real))]),
        CapValue::Atom(atom) => prog_list(vec![prog_atom("atom"), prog_text(atom)]),
        CapValue::List(items) => {
            let mut parts = vec![prog_atom("list")];
            parts.extend(items.iter().map(cap_value_sexpr));
            prog_list(parts)
        }
    }
}

fn cap_value_from_sexpr(node: &Sexpr) -> Result<CapValue, JawncodeError> {
    let bad = |message: &str| JawncodeError::BadCapability(message.to_string());
    let Sexpr::List(items) = node else {
        return Err(bad("program value is not a list"));
    };
    let head = match items.first() {
        Some(Sexpr::Atom(atom)) => atom.as_str(),
        _ => return Err(bad("program value has no tag")),
    };
    match head {
        "kw" => Ok(CapValue::Keyword(prog_string_at(items.get(1))?)),
        "text" => Ok(CapValue::Text(prog_string_at(items.get(1))?)),
        "int" => {
            let text = prog_atom_at(items.get(1))?;
            text.parse::<i64>()
                .map(CapValue::Int)
                .map_err(|_| bad("bad program integer"))
        }
        "real" => {
            let text = prog_atom_at(items.get(1))?;
            text.parse::<f64>()
                .map(CapValue::Real)
                .map_err(|_| bad("bad program real"))
        }
        "atom" => Ok(CapValue::Atom(prog_string_at(items.get(1))?)),
        "list" => {
            let mut out = Vec::new();
            for item in &items[1..] {
                out.push(cap_value_from_sexpr(item)?);
            }
            Ok(CapValue::List(out))
        }
        _ => Err(bad("unknown program value tag")),
    }
}

fn condition_sexpr(condition: &Condition) -> Sexpr {
    match condition {
        Condition::Time { from, to } => prog_list(vec![
            prog_atom("cond-time"),
            prog_atom(&from.to_string()),
            prog_atom(&to.to_string()),
        ]),
        Condition::Days { days } => {
            let mut parts = vec![prog_atom("cond-days")];
            parts.extend(days.iter().map(|day| prog_atom(&day.to_string())));
            prog_list(parts)
        }
        Condition::Date { date } => {
            prog_list(vec![prog_atom("cond-date"), prog_text(date)])
        }
        Condition::Place { place } => {
            prog_list(vec![prog_atom("cond-place"), prog_text(place)])
        }
        Condition::Setting { app, setting, on } => prog_list(vec![
            prog_atom("cond-setting"),
            prog_text(app),
            prog_text(setting),
            prog_atom(if *on { "1" } else { "0" }),
        ]),
    }
}

fn condition_from_sexpr(node: &Sexpr) -> Result<Condition, JawncodeError> {
    let bad = |message: &str| JawncodeError::BadCapability(message.to_string());
    let Sexpr::List(items) = node else {
        return Err(bad("program condition is not a list"));
    };
    let head = match items.first() {
        Some(Sexpr::Atom(atom)) => atom.as_str(),
        _ => return Err(bad("program condition has no tag")),
    };
    match head {
        "cond-time" => Ok(Condition::Time {
            from: prog_atom_at(items.get(1))?
                .parse::<u32>()
                .map_err(|_| bad("bad time condition"))?,
            to: prog_atom_at(items.get(2))?
                .parse::<u32>()
                .map_err(|_| bad("bad time condition"))?,
        }),
        "cond-days" => {
            let mut days = Vec::new();
            for item in &items[1..] {
                days.push(
                    prog_atom_at(Some(item))?
                        .parse::<u8>()
                        .map_err(|_| bad("bad days condition"))?,
                );
            }
            Ok(Condition::Days { days })
        }
        "cond-date" => Ok(Condition::Date {
            date: prog_string_at(items.get(1))?,
        }),
        "cond-place" => Ok(Condition::Place {
            place: prog_string_at(items.get(1))?,
        }),
        "cond-setting" => Ok(Condition::Setting {
            app: prog_string_at(items.get(1))?,
            setting: prog_string_at(items.get(2))?,
            on: prog_atom_at(items.get(3))? != "0",
        }),
        _ => Err(bad("unknown program condition tag")),
    }
}

fn schedule_sexpr(schedule: &Schedule) -> Sexpr {
    match schedule {
        Schedule::Daily { at } => {
            prog_list(vec![prog_atom("sched-daily"), prog_atom(&at.to_string())])
        }
        Schedule::Weekday { at } => {
            prog_list(vec![prog_atom("sched-weekday"), prog_atom(&at.to_string())])
        }
        Schedule::Interval { ms } => {
            prog_list(vec![prog_atom("sched-interval"), prog_atom(&ms.to_string())])
        }
        Schedule::Once { at } => {
            prog_list(vec![prog_atom("sched-once"), prog_atom(&at.to_string())])
        }
    }
}

fn schedule_from_sexpr(node: &Sexpr) -> Result<Schedule, JawncodeError> {
    let bad = |message: &str| JawncodeError::BadCapability(message.to_string());
    let Sexpr::List(items) = node else {
        return Err(bad("program schedule is not a list"));
    };
    let head = match items.first() {
        Some(Sexpr::Atom(atom)) => atom.as_str(),
        _ => return Err(bad("program schedule has no tag")),
    };
    match head {
        "sched-daily" => Ok(Schedule::Daily {
            at: prog_atom_at(items.get(1))?
                .parse::<u32>()
                .map_err(|_| bad("bad daily schedule"))?,
        }),
        "sched-weekday" => Ok(Schedule::Weekday {
            at: prog_atom_at(items.get(1))?
                .parse::<u32>()
                .map_err(|_| bad("bad weekday schedule"))?,
        }),
        "sched-interval" => Ok(Schedule::Interval {
            ms: prog_atom_at(items.get(1))?
                .parse::<i64>()
                .map_err(|_| bad("bad interval schedule"))?,
        }),
        "sched-once" => Ok(Schedule::Once {
            at: prog_atom_at(items.get(1))?
                .parse::<i64>()
                .map_err(|_| bad("bad once schedule"))?,
        }),
        _ => Err(bad("unknown program schedule tag")),
    }
}

fn program_arg_sexpr(arg: &ProgramArg) -> Sexpr {
    match arg {
        ProgramArg::Literal(value) => {
            prog_list(vec![prog_atom("lit"), cap_value_sexpr(value)])
        }
        ProgramArg::Result(name) => prog_list(vec![prog_atom("res"), prog_text(name)]),
    }
}

fn program_arg_from_sexpr(node: &Sexpr) -> Result<ProgramArg, JawncodeError> {
    let bad = |message: &str| JawncodeError::BadCapability(message.to_string());
    let Sexpr::List(items) = node else {
        return Err(bad("program arg is not a list"));
    };
    match items.first() {
        Some(Sexpr::Atom(tag)) if tag == "lit" => Ok(ProgramArg::Literal(
            cap_value_from_sexpr(items.get(1).ok_or_else(|| bad("empty literal arg"))?)?,
        )),
        Some(Sexpr::Atom(tag)) if tag == "res" => {
            Ok(ProgramArg::Result(prog_string_at(items.get(1))?))
        }
        _ => Err(bad("unknown program arg tag")),
    }
}

fn program_step_sexpr(step: &ProgramStep) -> Sexpr {
    match step {
        ProgramStep::Call {
            capability,
            args,
            effect,
            group,
            fingerprint,
            bind,
        } => {
            let mut args_parts = vec![prog_atom("args")];
            for (slot, arg) in args {
                args_parts.push(prog_list(vec![
                    prog_atom("arg"),
                    prog_text(slot),
                    program_arg_sexpr(arg),
                ]));
            }
            let bind_field = match bind {
                Some(name) => prog_text(name),
                None => prog_list(Vec::new()),
            };
            prog_list(vec![
                prog_atom("call"),
                prog_list(vec![prog_atom("capability"), prog_text(capability)]),
                prog_list(vec![prog_atom("effect"), prog_text(effect)]),
                prog_list(vec![prog_atom("group"), prog_text(group)]),
                prog_list(vec![
                    prog_atom("fingerprint"),
                    prog_atom(if *fingerprint { "1" } else { "0" }),
                ]),
                prog_list(vec![prog_atom("bind"), bind_field]),
                prog_list(args_parts),
            ])
        }
        ProgramStep::Fallback { steps } => {
            let mut parts = vec![prog_atom("fallback")];
            parts.extend(steps.iter().map(program_step_sexpr));
            prog_list(parts)
        }
        ProgramStep::Optional { step } => {
            prog_list(vec![prog_atom("optional"), program_step_sexpr(step)])
        }
        ProgramStep::Retry { attempts, step } => prog_list(vec![
            prog_atom("retry"),
            prog_atom(&attempts.to_string()),
            program_step_sexpr(step),
        ]),
    }
}

fn program_step_from_sexpr(node: &Sexpr) -> Result<ProgramStep, JawncodeError> {
    let bad = |message: &str| JawncodeError::BadCapability(message.to_string());
    let Sexpr::List(items) = node else {
        return Err(bad("program step is not a list"));
    };
    let head = match items.first() {
        Some(Sexpr::Atom(atom)) => atom.as_str(),
        _ => return Err(bad("program step has no tag")),
    };
    match head {
        "call" => {
            let fields = &items[1..];
            let capability = prog_field_string(fields, "capability")?;
            let effect = prog_field_string(fields, "effect")?;
            let group = prog_field_string(fields, "group")?;
            let fingerprint = prog_field_atom(fields, "fingerprint")? != "0";
            let bind = find_prog_field(fields, "bind")
                .and_then(|field| field.get(1))
                .and_then(|value| match value {
                    Sexpr::Str(text) => Some(text.clone()),
                    _ => None,
                });
            let mut args = BTreeMap::new();
            if let Some(args_field) = find_prog_field(fields, "args") {
                for entry in &args_field[1..] {
                    let Sexpr::List(parts) = entry else {
                        return Err(bad("program arg entry is not a list"));
                    };
                    if parts.len() != 3 {
                        return Err(bad("program arg entry is not (arg slot value)"));
                    }
                    args.insert(
                        prog_string_at(parts.get(1))?,
                        program_arg_from_sexpr(&parts[2])?,
                    );
                }
            }
            Ok(ProgramStep::Call {
                capability,
                args,
                effect,
                group,
                fingerprint,
                bind,
            })
        }
        "fallback" => {
            let mut steps = Vec::new();
            for item in &items[1..] {
                steps.push(program_step_from_sexpr(item)?);
            }
            Ok(ProgramStep::Fallback { steps })
        }
        "optional" => Ok(ProgramStep::Optional {
            step: Box::new(program_step_from_sexpr(
                items.get(1).ok_or_else(|| bad("optional step missing"))?,
            )?),
        }),
        "retry" => {
            let attempts = prog_atom_at(items.get(1))?
                .parse::<u32>()
                .map_err(|_| bad("bad retry attempts"))?;
            Ok(ProgramStep::Retry {
                attempts,
                step: Box::new(program_step_from_sexpr(
                    items.get(2).ok_or_else(|| bad("retry step missing"))?,
                )?),
            })
        }
        _ => Err(bad("unknown program step tag")),
    }
}

/// Encode one compiled program as a canonical `(program-def …)` line. The
/// encoding is structural (steps, args, values, conditions and schedule) so
/// `program_from_line` restores the exact `ProgramDef` without recompiling the
/// capability source it came from.
pub fn program_to_line(program: &ProgramDef) -> String {
    let mut parts = vec![
        prog_atom("program-def"),
        prog_list(vec![prog_atom("name"), prog_text(&program.name)]),
        prog_list(vec![prog_atom("effect"), prog_text(&program.effect)]),
        prog_list(vec![
            prog_atom("fingerprint"),
            prog_atom(if program.fingerprint { "1" } else { "0" }),
        ]),
        prog_list(vec![prog_atom("source"), prog_text(&program.source)]),
    ];
    if let Some(conditions) = &program.when {
        let mut when_parts = vec![prog_atom("when")];
        when_parts.extend(conditions.iter().map(condition_sexpr));
        parts.push(prog_list(when_parts));
    }
    if let Some(schedule) = &program.schedule {
        parts.push(prog_list(vec![prog_atom("schedule"), schedule_sexpr(schedule)]));
    }
    let mut steps_parts = vec![prog_atom("steps")];
    steps_parts.extend(program.steps.iter().map(program_step_sexpr));
    parts.push(prog_list(steps_parts));
    prog_list(parts).to_canonical()
}

/// Decode a `(program-def …)` line back into the exact `ProgramDef`.
pub fn program_from_line(line: &str) -> Result<ProgramDef, JawncodeError> {
    let bad = |message: &str| JawncodeError::BadCapability(message.to_string());
    let forms = parse_program(line)?;
    let form = forms
        .first()
        .ok_or_else(|| bad("empty program line"))?;
    let Sexpr::List(items) = form else {
        return Err(bad("program line is not a list"));
    };
    if items.first() != Some(&prog_atom("program-def")) {
        return Err(bad("program line is not a program-def"));
    }
    let fields = &items[1..];
    let name = prog_field_string(fields, "name")?;
    let effect = prog_field_string(fields, "effect")?;
    let fingerprint = prog_field_atom(fields, "fingerprint")? != "0";
    let source = prog_field_string(fields, "source")?;
    let when = match find_prog_field(fields, "when") {
        Some(field) => {
            let mut conditions = Vec::new();
            for item in &field[1..] {
                conditions.push(condition_from_sexpr(item)?);
            }
            Some(conditions)
        }
        None => None,
    };
    let schedule = match find_prog_field(fields, "schedule").and_then(|field| field.get(1)) {
        Some(node) => Some(schedule_from_sexpr(node)?),
        None => None,
    };
    let steps_field = find_prog_field(fields, "steps")
        .ok_or_else(|| bad("program line has no steps"))?;
    let mut steps = Vec::new();
    for item in &steps_field[1..] {
        steps.push(program_step_from_sexpr(item)?);
    }
    Ok(ProgramDef {
        name,
        steps,
        effect,
        fingerprint,
        source,
        when,
        schedule,
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    const SOURCE: &str = r#"
(define-capability (mailbox_count_threads)
  (words "count threads in a folder")
  (desc "count threads in a folder")
  (effect :read)
  (group :comms)
  (route "/manager/mailbox/count")
  (method "get")
  (surfaces :voice :guide :associate :script)
  (applies :computer :server)
  (returns "the count, spoken")
  (answers "how many threads are in my inbox?")
  (cost :fast)
  (scope :local)
  (permission :member)
  (speech builtin)
  (slots
    (folder string "inbox, starred, drafts, sent, outbox, archive, trash or contacts" required "which folder")
  )
  (does (app "mailbox" "count_threads" (folder $folder)))
  (example "how many threads in my inbox?" (folder "inbox"))
)
"#;

    #[test]
    fn change_feed_jsonl_upserts_native_rows() {
        let seeded = JawncodeIndex::from_sources(&[SOURCE]).unwrap();
        let line = seeded
            .registry()
            .get("mailbox_count_threads")
            .unwrap()
            .to_json_line();

        let mut imported = JawncodeIndex::new();
        assert_eq!(imported.apply_jsonl(&line).unwrap(), 1);
        assert_eq!(imported.len(), 1);
        assert_eq!(
            imported.document("mailbox_count_threads").unwrap().name,
            "mailbox_count_threads"
        );
        assert!(imported
            .lookup_best("count threads in a folder", None)
            .is_some());

        // Applying the same row again replaces it in place.
        assert_eq!(imported.apply_jsonl(&line).unwrap(), 1);
        assert_eq!(imported.len(), 1);
    }

    #[test]
    fn documents_carry_fts_fields_and_search_text() {
        let index = JawncodeIndex::from_sources(&[SOURCE]).unwrap();
        assert_eq!(index.len(), 1);
        assert!(!index.is_empty());

        let doc = index.document("mailbox_count_threads").unwrap();
        assert_eq!(doc.name, "mailbox_count_threads");
        assert_eq!(doc.fts.name, "mailbox_count_threads");
        assert!(doc.fts.words.contains("count threads"), "words: {}", doc.fts.words);
        assert!(doc.fts.surfaces.contains("voice"), "surfaces: {}", doc.fts.surfaces);
        assert!(doc.search_text.contains("mailbox_count_threads"));
        assert!(doc.search_text.contains("count threads"));
        assert!(!doc.ir.is_empty());
        assert_eq!(doc.source_hash.len(), 64);

        let docs = index.documents();
        assert_eq!(docs.len(), 1);
        assert_eq!(docs[0], doc);
    }

    #[test]
    fn lookup_best_returns_the_capability_and_plan() {
        let mut index = JawncodeIndex::from_sources(&[SOURCE]).unwrap();
        let hit = index
            .lookup_best("how many threads in my inbox", Some("voice"))
            .expect("a best capability");
        assert_eq!(hit.row.name, "mailbox_count_threads");
        assert!(hit.plan.to_canonical().contains("mailbox_count_threads"));
        assert!(index.lookup_best("zzzz", None).is_none());

        // The change feed removes a capability by name through the registry.
        assert!(index.registry_mut().remove("mailbox_count_threads"));
        assert!(index.is_empty());
        assert!(index.document("mailbox_count_threads").is_none());
        assert!(index.documents().is_empty());
    }

    #[cfg(feature = "service")]
    #[test]
    fn native_index_persists_documents_and_serves_lookup_best() {
        let mut index = JawncodeIndex::from_sources(&[SOURCE]).unwrap();
        let fts = index.native_index();
        assert_eq!(fts.len(), 1);
        let hit = index
            .lookup_best_native(
                &fts,
                "how many threads in my inbox",
                Some("voice"),
                None,
                None,
            )
            .expect("native lookup hit");
        assert_eq!(hit.row.name, "mailbox_count_threads");
        assert!(hit.plan.to_canonical().contains("mailbox_count_threads"));
        assert!(index
            .lookup_best_native(&fts, "how many threads", None, Some("notes"), None)
            .is_none());

        // The emitter/change-feed JSONL importer populates both the registry
        // and the native FTS/vector index.
        let line = index
            .registry()
            .get("mailbox_count_threads")
            .unwrap()
            .to_json_line();
        let mut imported = JawncodeIndex::new();
        let mut imported_fts = JawncodeFtsIndex::new();
        assert_eq!(imported.apply_jsonl_native(&line, &mut imported_fts).unwrap(), 1);
        assert_eq!(imported_fts.len(), 1);
        assert!(imported
            .lookup_best_native(&imported_fts, "count threads", None, None, None)
            .is_some());

        // Change-feed delete drops the capability from both.
        assert!(imported.remove_native("mailbox_count_threads", &mut imported_fts));
        assert!(imported_fts.is_empty());
        assert!(imported
            .lookup_best_native(&imported_fts, "count threads", None, None, None)
            .is_none());
    }

    #[test]
    fn program_definitions_round_trip_through_the_manifest() {
        const SRC: &str = r#"
(define-capability (inbox_count)
  (words "count threads")
  (desc "count threads")
  (effect :read)
  (group :comms)
  (slots (folder string "which folder" required "which folder"))
  (does (app "email" "count" (folder $folder)))
)
(define-capability (pace_report)
  (words "pace")
  (desc "pace report")
  (effect :read)
  (slots (since string "since when"))
  (does (tool "measure" (since $since)))
)
(program evening
  (when (time "18:00" "22:00") (setting "music" "enabled" :on) (days :mon :fri) (date "2026-12-31") (place :home))
  (every (day "20:30"))
  (let projects (call "inbox_count" (folder "inbox")))
  (call "pace_report" (since $projects))
  (optional (call "inbox_count" (folder "archive")))
  (fallback (call "inbox_count" (folder "a")) (call "inbox_count" (folder "b")))
  (retry 2 (call "inbox_count" (folder "inbox")))
)
(program every_30
  (every (minutes 30))
  (call "pace_report" (since "day"))
)
"#;
        let index = JawncodeIndex::from_sources(&[SRC]).unwrap();
        assert_eq!(index.program_count(), 2);
        let evening = index.program("evening").expect("evening program").clone();
        let line = program_to_line(&evening);
        assert_eq!(program_from_line(&line).unwrap(), evening);
        assert_eq!(program_to_line(&program_from_line(&line).unwrap()), line);

        // The durable manifest restores both programs exactly.
        let manifest = index.programs_manifest();
        let mut restored = JawncodeIndex::new();
        assert_eq!(restored.apply_programs_manifest(&manifest).unwrap(), 2);
        assert_eq!(restored.program("evening"), Some(&evening));
        assert_eq!(
            program_to_line(restored.program("every_30").unwrap()),
            program_to_line(index.program("every_30").unwrap())
        );

        // The change-feed upsert and delete drive the program store.
        assert_eq!(restored.put_program_line(&line).unwrap(), "evening");
        assert!(restored.remove_program("every_30"));
        assert!(restored.program("every_30").is_none());
        assert!(program_from_line("(program-def (name \"x\"))").is_err());
    }
}
