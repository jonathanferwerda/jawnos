//! jawnql-jawncode: native jawncode compiler, closed condition/schedule
//! VM and the capability registry shape (slice 13 part 1, job 723).
//!
//! The Rust twin of the Perl capability language (`CapabilityLang.pm` +
//! `JawncodeVm.pm`, docs/jawncode.md decision 24), in four layers:
//!
//! * **Reader.** S-expression parser for `.jawncode` sources: `;`
//!   comments, strings with escapes, `:keywords`, `$variables`,
//!   quasiquote (`` ` ``) and unquote (`,`).
//! * **Macro expander.** `(defmacro (name params…) "desc" \`template)`
//!   forms are collected first (a source may call a macro declared after
//!   it; redefining a library macro is refused, matching the Perl
//!   compiler). Calls expand by substituting unquotes with the caller's
//!   raw argument nodes, then re-walking the expansion, depth-capped.
//! * **Capability compiler.** `(define-capability (name) …)` forms
//!   compile to [`CapabilityDef`] — the same contract rows the Perl
//!   emitter writes ([`CapabilityDef::to_canonical`] is the shared IR
//!   spelling the golden fixtures compare against). `does` clauses
//!   compile app/tool calls with `$slot` arguments.
//! * **Closed VM.** [`Vm`] executes compiled steps against a
//!   [`CapabilityHost`] only through an explicit allow-list — no
//!   arbitrary evaluation exists in this crate. Step combinators mirror
//!   the Perl VM's control vocabulary: `seq`, `when` (fact conditions),
//!   `optional`, `fallback`, `retry`. Conditions evaluate over a fact
//!   map with `and`/`or`/`not` and comparisons.
//!
//! Golden parity over the emitted-registry vocabulary is pinned by the
//! shared corpus in `t/fixtures/jawnql-jawncode-golden.{jawncode,canonical}`
//! (both compilers render it; see `t/jawnql-jawncode.t`), structured
//! `when`/`every` compile and the schedule VM are at parity with
//! `JawncodeVm.pm` (`vm_fixture_matches_shared_canonical` /
//! `vm_cases_match_shared_expectations`), and the whole emitted registry
//! compiles through [`compile_registry`], and the in-process
//! [`CapabilityRegistry`] stores rows + compiled plans with the Perl
//! search contract and the one-call [`CapabilityRegistry::lookup_best`].
//! Remaining acceptance steps of job 723 live outside this crate:
//! wiring the registry store/search into the slice 5/6 service and
//! FTS crates (change-feed freshness plus the emitted-registry
//! emitter), read capabilities/programs lowering to query IR, and
//! the Guide/voice one-call lookup at the service boundary.

use std::collections::{BTreeMap, BTreeSet};
use std::fmt;

/// Package/crate name for per-crate `-p` test selection and build_jawnql.pl.
pub const CRATE_NAME: &str = "jawnql-jawncode";

/// Crate version from the package manifest.
pub const VERSION: &str = env!("CARGO_PKG_VERSION");

/// Maximum macro expansion depth before the expander refuses.
pub const MAX_EXPANSION_DEPTH: usize = 32;

/// Why reading/compiling/running was refused.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum JawncodeError {
    /// Source text did not parse.
    Parse(String),
    /// A macro name was defined twice.
    DuplicateMacro(String),
    /// Macro expansion exceeded the depth cap (runaway recursion).
    ExpansionDepth,
    /// A capability form was malformed.
    BadCapability(String),
    /// A condition form was malformed.
    BadCondition(String),
    /// A `$slot` had no value at run time.
    MissingSlot(String),
    /// The call is not on the VM allow-list (closed primitive gate).
    NotAllowed(String),
    /// The host refused the call.
    Host(String),
}

impl JawncodeError {
    /// Stable machine-readable code.
    pub fn code(&self) -> &'static str {
        match self {
            JawncodeError::Parse(_) => "JC_PARSE",
            JawncodeError::DuplicateMacro(_) => "JC_DUPLICATE_MACRO",
            JawncodeError::ExpansionDepth => "JC_EXPANSION_DEPTH",
            JawncodeError::BadCapability(_) => "JC_BAD_CAPABILITY",
            JawncodeError::BadCondition(_) => "JC_BAD_CONDITION",
            JawncodeError::MissingSlot(_) => "JC_MISSING_SLOT",
            JawncodeError::NotAllowed(_) => "JC_NOT_ALLOWED",
            JawncodeError::Host(_) => "JC_HOST_ERROR",
        }
    }
}

impl fmt::Display for JawncodeError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            JawncodeError::Parse(msg) => write!(f, "jawncode parse: {}", msg),
            JawncodeError::DuplicateMacro(name) => {
                write!(f, "jawncode macro {} is already defined", name)
            }
            JawncodeError::ExpansionDepth => {
                write!(f, "jawncode macro expansion exceeded depth cap")
            }
            JawncodeError::BadCapability(msg) => write!(f, "bad capability form: {}", msg),
            JawncodeError::BadCondition(msg) => write!(f, "bad condition form: {}", msg),
            JawncodeError::MissingSlot(name) => write!(f, "no value for slot ${}", name),
            JawncodeError::NotAllowed(what) => write!(f, "not allowed by closed VM: {}", what),
            JawncodeError::Host(msg) => write!(f, "capability host: {}", msg),
        }
    }
}

impl std::error::Error for JawncodeError {}

/// One reader node.
#[derive(Debug, Clone, PartialEq)]
pub enum Sexpr {
    /// A bare atom: symbol, number, or `builtin`-style word.
    Atom(String),
    /// A `"…"` string literal (decoded).
    Str(String),
    /// A `:keyword` (stored without the colon).
    Keyword(String),
    /// A `$slot` variable (stored without the `$`).
    Var(String),
    /// A parenthesised list.
    List(Vec<Sexpr>),
    /// A quasiquoted form (macro template).
    Quasiquote(Box<Sexpr>),
    /// An unquoted splice inside a template.
    Unquote(Box<Sexpr>),
}

impl Sexpr {
    /// Canonical one-line spelling (the golden-compare form).
    pub fn to_canonical(&self) -> String {
        let mut out = String::new();
        self.write_canonical(&mut out);
        out
    }

    fn write_canonical(&self, out: &mut String) {
        match self {
            Sexpr::Atom(atom) => out.push_str(atom),
            Sexpr::Str(text) => {
                out.push('"');
                for ch in text.chars() {
                    match ch {
                        '"' => out.push_str("\\\""),
                        '\\' => out.push_str("\\\\"),
                        '\n' => out.push_str("\\n"),
                        ch => out.push(ch),
                    }
                }
                out.push('"');
            }
            Sexpr::Keyword(keyword) => {
                out.push(':');
                out.push_str(keyword);
            }
            Sexpr::Var(name) => {
                out.push('$');
                out.push_str(name);
            }
            Sexpr::List(items) => {
                out.push('(');
                for (idx, item) in items.iter().enumerate() {
                    if idx > 0 {
                        out.push(' ');
                    }
                    item.write_canonical(out);
                }
                out.push(')');
            }
            Sexpr::Quasiquote(inner) => {
                out.push('`');
                inner.write_canonical(out);
            }
            Sexpr::Unquote(inner) => {
                out.push(',');
                inner.write_canonical(out);
            }
        }
    }

    /// The head symbol of a list form, if any.
    pub fn head_symbol(&self) -> Option<&str> {
        match self {
            Sexpr::List(items) => match items.first() {
                Some(Sexpr::Atom(atom)) => Some(atom.as_str()),
                _ => None,
            },
            _ => None,
        }
    }
}

/// Parse a whole source text into top-level forms.
pub fn parse_program(text: &str) -> Result<Vec<Sexpr>, JawncodeError> {
    let chars: Vec<char> = text.chars().collect();
    let mut pos = 0usize;
    let mut forms = Vec::new();
    loop {
        skip_layout(&chars, &mut pos);
        if pos >= chars.len() {
            break;
        }
        forms.push(parse_form(&chars, &mut pos)?);
    }
    Ok(forms)
}

fn skip_layout(chars: &[char], pos: &mut usize) {
    loop {
        while *pos < chars.len() && chars[*pos].is_whitespace() {
            *pos += 1;
        }
        if *pos < chars.len() && chars[*pos] == ';' {
            while *pos < chars.len() && chars[*pos] != '\n' {
                *pos += 1;
            }
        } else {
            return;
        }
    }
}

fn parse_form(chars: &[char], pos: &mut usize) -> Result<Sexpr, JawncodeError> {
    skip_layout(chars, pos);
    let Some(ch) = chars.get(*pos) else {
        return Err(JawncodeError::Parse("unexpected end of input".to_string()));
    };
    match *ch {
        '(' => {
            *pos += 1;
            let mut items = Vec::new();
            loop {
                skip_layout(chars, pos);
                match chars.get(*pos) {
                    Some(')') => {
                        *pos += 1;
                        return Ok(Sexpr::List(items));
                    }
                    Some(_) => items.push(parse_form(chars, pos)?),
                    None => return Err(JawncodeError::Parse("unterminated list".to_string())),
                }
            }
        }
        ')' => Err(JawncodeError::Parse("unexpected ')'".to_string())),
        '`' => {
            *pos += 1;
            Ok(Sexpr::Quasiquote(Box::new(parse_form(chars, pos)?)))
        }
        ',' => {
            *pos += 1;
            Ok(Sexpr::Unquote(Box::new(parse_form(chars, pos)?)))
        }
        '"' => {
            *pos += 1;
            let mut out = String::new();
            loop {
                match chars.get(*pos) {
                    None => return Err(JawncodeError::Parse("unterminated string".to_string())),
                    Some('"') => {
                        *pos += 1;
                        return Ok(Sexpr::Str(out));
                    }
                    Some('\\') => {
                        *pos += 1;
                        match chars.get(*pos) {
                            Some('"') => out.push('"'),
                            Some('\\') => out.push('\\'),
                            Some('n') => out.push('\n'),
                            Some('t') => out.push('\t'),
                            Some(other) => {
                                return Err(JawncodeError::Parse(format!(
                                    "unsupported string escape \\{}",
                                    other
                                )))
                            }
                            None => {
                                return Err(JawncodeError::Parse(
                                    "unterminated string escape".to_string(),
                                ))
                            }
                        }
                        *pos += 1;
                    }
                    Some(other) => {
                        out.push(*other);
                        *pos += 1;
                    }
                }
            }
        }
        _ => {
            let start = *pos;
            while *pos < chars.len()
                && !chars[*pos].is_whitespace()
                && !matches!(chars[*pos], '(' | ')' | ';' | '"' | '`' | ',')
            {
                *pos += 1;
            }
            if start == *pos {
                return Err(JawncodeError::Parse(format!("unexpected char {}", ch)));
            }
            let atom: String = chars[start..*pos].iter().collect();
            if let Some(keyword) = atom.strip_prefix(':') {
                Ok(Sexpr::Keyword(keyword.to_string()))
            } else if let Some(var) = atom.strip_prefix('$') {
                Ok(Sexpr::Var(var.to_string()))
            } else {
                Ok(Sexpr::Atom(atom))
            }
        }
    }
}

/// One collected macro definition.
#[derive(Debug, Clone)]
pub struct MacroDef {
    /// Macro name.
    pub name: String,
    /// Parameter names in order.
    pub params: Vec<String>,
    /// One-line description (the string after the signature).
    pub description: String,
    /// The quasiquote template (stored unquoted).
    pub template: Sexpr,
}

/// Collect `(defmacro …)` forms from a program; duplicates refuse.
/// Non-macro forms pass through untouched in the returned list.
pub fn collect_macros(forms: Vec<Sexpr>) -> Result<(Vec<Sexpr>, BTreeMap<String, MacroDef>), JawncodeError> {
    let mut macros: BTreeMap<String, MacroDef> = BTreeMap::new();
    let mut rest = Vec::new();
    for form in forms {
        if form.head_symbol() == Some("defmacro") {
            let items = match &form {
                Sexpr::List(items) => items,
                _ => unreachable!(),
            };
            let signature = items.get(1).ok_or_else(|| {
                JawncodeError::BadCapability("defmacro without signature".to_string())
            })?;
            let (name, params) = match signature {
                Sexpr::List(parts) => {
                    let name = match parts.first() {
                        Some(Sexpr::Atom(atom)) => atom.clone(),
                        _ => {
                            return Err(JawncodeError::BadCapability(
                                "defmacro signature needs a name".to_string(),
                            ))
                        }
                    };
                    let params = parts[1..]
                        .iter()
                        .map(|part| match part {
                            Sexpr::Atom(atom) => Ok(atom.clone()),
                            _ => Err(JawncodeError::BadCapability(
                                "defmacro parameters must be atoms".to_string(),
                            )),
                        })
                        .collect::<Result<Vec<_>, _>>()?;
                    (name, params)
                }
                _ => {
                    return Err(JawncodeError::BadCapability(
                        "defmacro signature must be a list".to_string(),
                    ))
                }
            };
            let description = match items.get(2) {
                Some(Sexpr::Str(text)) => text.clone(),
                _ => String::new(),
            };
            let template = match items.get(3) {
                Some(Sexpr::Quasiquote(inner)) => (**inner).clone(),
                Some(other) => other.clone(),
                None => {
                    return Err(JawncodeError::BadCapability(format!(
                        "macro {} has no template",
                        name
                    )))
                }
            };
            if macros.contains_key(&name) {
                return Err(JawncodeError::DuplicateMacro(name));
            }
            macros.insert(
                name.clone(),
                MacroDef {
                    name,
                    params,
                    description,
                    template,
                },
            );
        } else {
            rest.push(form);
        }
    }
    Ok((rest, macros))
}

fn substitute(template: &Sexpr, params: &[String], args: &[Sexpr]) -> Sexpr {
    match template {
        Sexpr::Unquote(inner) => match &**inner {
            Sexpr::Atom(name) => {
                if let Some(idx) = params.iter().position(|p| p == name) {
                    args.get(idx).cloned().unwrap_or(Sexpr::Atom("nil".to_string()))
                } else {
                    template.clone()
                }
            }
            _ => template.clone(),
        },
        Sexpr::List(items) => Sexpr::List(
            items
                .iter()
                .map(|item| substitute(item, params, args))
                .collect(),
        ),
        Sexpr::Quasiquote(inner) => {
            Sexpr::Quasiquote(Box::new(substitute(inner, params, args)))
        }
        other => other.clone(),
    }
}

/// Expand macro calls anywhere in a form tree (nested calls re-walk,
/// so macros compose; the depth cap refuses runaway recursion).
pub fn expand_macros(form: &Sexpr, macros: &BTreeMap<String, MacroDef>) -> Result<Sexpr, JawncodeError> {
    expand_at(form, macros, 0)
}

fn expand_at(
    form: &Sexpr,
    macros: &BTreeMap<String, MacroDef>,
    depth: usize,
) -> Result<Sexpr, JawncodeError> {
    if depth > MAX_EXPANSION_DEPTH {
        return Err(JawncodeError::ExpansionDepth);
    }
    if let Sexpr::List(items) = form {
        if let Some(Sexpr::Atom(head)) = items.first() {
            if let Some(def) = macros.get(head) {
                let args: Vec<Sexpr> = items[1..].to_vec();
                if args.len() != def.params.len() {
                    return Err(JawncodeError::BadCapability(format!(
                        "macro {} takes {} argument(s), got {}",
                        head,
                        def.params.len(),
                        args.len()
                    )));
                }
                let expanded = substitute(&def.template, &def.params, &args);
                return expand_at(&expanded, macros, depth + 1);
            }
        }
        let mut out = Vec::with_capacity(items.len());
        for item in items {
            out.push(expand_at(item, macros, depth)?);
        }
        return Ok(Sexpr::List(out));
    }
    Ok(form.clone())
}

/// A literal value in a compiled call/condition.
#[derive(Debug, Clone, PartialEq)]
pub enum CapValue {
    /// Keyword (`:read` → Keyword("read")).
    Keyword(String),
    /// String.
    Text(String),
    /// Integer.
    Int(i64),
    /// Real.
    Real(f64),
    /// Bare atom (`builtin`, `nil`, …) kept as its spelling.
    Atom(String),
    /// List value (structured argument).
    List(Vec<CapValue>),
}

impl CapValue {
    /// Truthiness for conditions (false/0/empty/nil are false).
    pub fn truthy(&self) -> bool {
        match self {
            CapValue::Atom(atom) => !matches!(atom.as_str(), "" | "nil" | "false" | "0"),
            CapValue::Text(text) => !text.is_empty() && text != "0" && text != "false",
            CapValue::Int(v) => *v != 0,
            CapValue::Real(v) => *v != 0.0,
            CapValue::Keyword(_) => true,
            CapValue::List(items) => !items.is_empty(),
        }
    }

    fn as_f64(&self) -> Option<f64> {
        match self {
            CapValue::Int(v) => Some(*v as f64),
            CapValue::Real(v) => Some(*v),
            CapValue::Text(text) => text.parse::<f64>().ok(),
            CapValue::Atom(atom) => atom.parse::<f64>().ok(),
            _ => None,
        }
    }

    fn cmp_value(&self, other: &CapValue) -> Option<std::cmp::Ordering> {
        if let (Some(a), Some(b)) = (self.as_f64(), other.as_f64()) {
            return a.partial_cmp(&b).or(Some(std::cmp::Ordering::Equal));
        }
        let (a, b) = (self.as_text(), other.as_text());
        match (a, b) {
            (Some(a), Some(b)) => Some(a.cmp(&b)),
            _ => None,
        }
    }

    fn as_text(&self) -> Option<String> {
        match self {
            CapValue::Text(text) => Some(text.clone()),
            CapValue::Atom(atom) => Some(atom.clone()),
            CapValue::Keyword(keyword) => Some(keyword.clone()),
            CapValue::Int(v) => Some(v.to_string()),
            CapValue::Real(v) => Some(v.to_string()),
            CapValue::List(_) => None,
        }
    }
}

/// An argument node in a compiled `does` call.
#[derive(Debug, Clone, PartialEq)]
pub enum ArgExpr {
    /// `$slot` reference, resolved at run time.
    Var(String),
    /// Literal value.
    Literal(CapValue),
}

fn compile_arg(form: &Sexpr) -> Result<ArgExpr, JawncodeError> {
    Ok(match form {
        Sexpr::Var(name) => ArgExpr::Var(name.clone()),
        Sexpr::Str(text) => ArgExpr::Literal(CapValue::Text(text.clone())),
        Sexpr::Keyword(keyword) => ArgExpr::Literal(CapValue::Keyword(keyword.clone())),
        Sexpr::Atom(atom) => {
            if let Ok(int) = atom.parse::<i64>() {
                ArgExpr::Literal(CapValue::Int(int))
            } else if let Ok(real) = atom.parse::<f64>() {
                ArgExpr::Literal(CapValue::Real(real))
            } else {
                ArgExpr::Literal(CapValue::Atom(atom.clone()))
            }
        }
        Sexpr::List(_) => ArgExpr::Literal(CapValue::List(
            form.to_canonical().split_whitespace().map(|p| CapValue::Atom(p.trim_matches(|c| c == '(' || c == ')').to_string())).collect(),
        )),
        other => {
            return Err(JawncodeError::BadCapability(format!(
                "unsupported argument form {}",
                other.to_canonical()
            )))
        }
    })
}

/// One declared slot of a capability.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Slot {
    /// Slot name.
    pub name: String,
    /// Declared type word (`string`, `integer`, …).
    pub slot_type: String,
    /// Prose after the type.
    pub prose: String,
    /// Whether the slot is required.
    pub required: bool,
    /// Prose after `required`, when present.
    pub required_prose: String,
}

/// The compiled `does` action of a capability.
#[derive(Debug, Clone, PartialEq)]
pub enum Does {
    /// `(app "app" "action" (slot arg)…)` — a Manager route call.
    App {
        /// Target app name.
        app: String,
        /// Target action name.
        action: String,
        /// Named arguments in declaration order.
        args: Vec<(String, ArgExpr)>,
    },
    /// `(tool "name" (slot arg)…)` — a Guide/Coding verb call.
    Tool {
        /// Tool name.
        name: String,
        /// Named arguments in declaration order.
        args: Vec<(String, ArgExpr)>,
    },
    /// No `does` body: an atomic policy capability naming a route or a
    /// function instead (mirrors the Perl compiler's `no_body` rule).
    None,
}

/// One `(verify …)` scalar value: a quoted string, a number, or a bare
/// atom. `exists` is normalised to 0/1 by the compiler, as in Perl.
#[derive(Debug, Clone, PartialEq)]
pub enum VerifyValue {
    /// Quoted string value.
    Text(String),
    /// Integer value.
    Int(i64),
    /// Real value.
    Real(f64),
    /// Bare atom value.
    Atom(String),
}

/// One plain verify spec: clauses in canonical key order when rendered,
/// plus `(read_param name "value")` pairs.
#[derive(Debug, Clone, PartialEq, Default)]
pub struct VerifySpec {
    /// `(key value)` clauses (`do`, `field`, `equals`, `miss`, …).
    pub clauses: Vec<(String, VerifyValue)>,
    /// `(read_param name value)` argument pairs for the read-back call.
    pub read_params: Vec<(String, String)>,
}

/// A write read-back spec: either one plain spec, or one spec per value
/// of the parameter named by `(by …)`.
#[derive(Debug, Clone, PartialEq)]
pub enum Verify {
    /// A single read-back spec.
    Plain(VerifySpec),
    /// Per-parameter variants selected by `by`.
    Variants {
        /// The selector parameter name.
        by: String,
        /// `(value, spec)` pairs in declaration order.
        variants: Vec<(String, VerifySpec)>,
    },
}

/// One grounded `(example "text" (slot value)…)` clause.
#[derive(Debug, Clone, PartialEq)]
pub struct Example {
    /// The example utterance.
    pub text: String,
    /// The slot values the utterance should produce, in order.
    pub args: Vec<(String, CapValue)>,
}

/// The compiled capability contract (the shared IR row shape).
#[derive(Debug, Clone, PartialEq)]
pub struct CapabilityDef {
    /// Capability name (hyphens normalised to underscores, as in Perl).
    pub name: String,
    /// Voice words (one string per `(words …)` argument).
    pub words: Vec<String>,
    /// Description prose.
    pub desc: String,
    /// Provenance source (`jawncode` unless a policy clause declares one).
    pub source: String,
    /// Atomic target function (policy capabilities), when declared.
    pub function: Option<String>,
    /// Permission rung keyword (policy capabilities), when declared.
    pub permission: Option<String>,
    /// Machine kinds this capability applies to (empty = unrestricted).
    pub applies: Vec<String>,
    /// Speech marker (presence only; the live speech is a coderef/host fn).
    pub speech: Option<String>,
    /// Declared write read-back spec, when present.
    pub verify: Option<Verify>,
    /// Structured `when` conditions (all must hold), when declared.
    pub when: Option<Vec<Condition>>,
    /// Structured `every` schedule, when declared.
    pub schedule: Option<Schedule>,
    /// Grounded example utterances.
    pub examples: Vec<Example>,
    /// Effect keyword (`read`/`write`), when declared.
    pub effect: Option<String>,
    /// Voice group keyword.
    pub group: Option<String>,
    /// Manager route path, when declared.
    pub route: Option<String>,
    /// HTTP method, when declared.
    pub method: Option<String>,
    /// Surfaces (`voice`, `guide`, …).
    pub surfaces: Vec<String>,
    /// Cost keyword (`fast`, …).
    pub cost: Option<String>,
    /// Scope keyword (`local`, …).
    pub scope: Option<String>,
    /// Confirmation prose for write capabilities, when required.
    pub confirm: Option<String>,
    /// Returns prose.
    pub returns: String,
    /// Example utterances.
    pub answers: Vec<String>,
    /// Declared slots.
    pub slots: Vec<Slot>,
    /// The compiled action.
    pub does: Does,
}

impl CapabilityDef {
    /// Whether running this capability should ask for confirmation
    /// first (write effect or an explicit confirm clause).
    pub fn requires_confirmation(&self) -> bool {
        self.effect.as_deref() == Some("write") || self.confirm.is_some()
    }

    /// Canonical IR spelling: the define-capability form rebuilt in a
    /// fixed clause order with single-space separators — the string the
    /// Perl golden fixtures compare against.
    pub fn to_canonical(&self) -> String {
        let mut out = format!("(define-capability ({})", self.name);
        let quoted = |text: &str| format!("\"{}\"", text.replace('\\', "\\\\").replace('"', "\\\""));
        if !self.words.is_empty() {
            out.push_str(&format!(
                " (words{})",
                self.words.iter().map(|w| format!(" {}", quoted(w))).collect::<String>()
            ));
        }
        if !self.desc.is_empty() {
            out.push_str(&format!(" (desc {})", quoted(&self.desc)));
        }
        if let Some(effect) = &self.effect {
            out.push_str(&format!(" (effect :{})", effect));
        }
        if let Some(group) = &self.group {
            out.push_str(&format!(" (group :{})", group));
        }
        if let Some(route) = &self.route {
            out.push_str(&format!(" (route {})", quoted(route)));
        }
        if let Some(method) = &self.method {
            out.push_str(&format!(" (method {})", quoted(method)));
        }
        if let Some(function) = &self.function {
            out.push_str(&format!(" (function {})", quoted(function)));
        }
        if self.source != "jawncode" {
            out.push_str(&format!(" (source {})", quoted(&self.source)));
        }
        if !self.surfaces.is_empty() {
            out.push_str(&format!(
                " (surfaces{})",
                self.surfaces.iter().map(|s| format!(" :{}", s)).collect::<String>()
            ));
        }
        if !self.applies.is_empty() {
            out.push_str(&format!(
                " (applies{})",
                self.applies.iter().map(|a| format!(" :{}", a)).collect::<String>()
            ));
        }
        if !self.returns.is_empty() {
            out.push_str(&format!(" (returns {})", quoted(&self.returns)));
        }
        if !self.answers.is_empty() {
            out.push_str(&format!(
                " (answers{})",
                self.answers.iter().map(|a| format!(" {}", quoted(a))).collect::<String>()
            ));
        }
        if let Some(cost) = &self.cost {
            out.push_str(&format!(" (cost :{})", cost));
        }
        if let Some(scope) = &self.scope {
            out.push_str(&format!(" (scope :{})", scope));
        }
        if let Some(permission) = &self.permission {
            out.push_str(&format!(" (permission :{})", permission));
        }
        if let Some(confirm) = &self.confirm {
            out.push_str(&format!(" (confirm {})", quoted(confirm)));
        }
        if let Some(speech) = &self.speech {
            if speech.chars().all(|c| c.is_ascii_alphanumeric() || c == '_') && !speech.is_empty() {
                out.push_str(&format!(" (speech {})", speech));
            } else {
                out.push_str(&format!(" (speech {})", quoted(speech)));
            }
        }
        if !self.slots.is_empty() {
            out.push_str(" (slots");
            // Perl IR keeps slots keyed by name, so its canonical
            // spelling is name-sorted whatever the source order.
            let mut slots: Vec<&Slot> = self.slots.iter().collect();
            slots.sort_by(|a, b| a.name.cmp(&b.name));
            for slot in slots {
                out.push_str(&format!(" ({} {}", slot.name, slot.slot_type));
                if !slot.prose.is_empty() {
                    out.push_str(&format!(" {}", quoted(&slot.prose)));
                }
                if slot.required {
                    out.push_str(" required");
                    if !slot.required_prose.is_empty() {
                        out.push_str(&format!(" {}", quoted(&slot.required_prose)));
                    }
                }
                out.push(')');
            }
            out.push(')');
        }
        let arg_text = |args: &[(String, ArgExpr)]| -> String {
            let mut sorted: Vec<&(String, ArgExpr)> = args.iter().collect();
            sorted.sort_by(|a, b| a.0.cmp(&b.0));
            sorted
                .into_iter()
                .map(|(name, arg)| match arg {
                    ArgExpr::Var(var) => format!(" ({} ${})", name, var),
                    ArgExpr::Literal(CapValue::Text(text)) => {
                        format!(" ({} {})", name, quoted(text))
                    }
                    ArgExpr::Literal(CapValue::Int(v)) => format!(" ({} {})", name, v),
                    ArgExpr::Literal(CapValue::Real(v)) => format!(" ({} {})", name, v),
                    ArgExpr::Literal(CapValue::Keyword(k)) => format!(" ({} :{})", name, k),
                    ArgExpr::Literal(CapValue::Atom(a)) => format!(" ({} {})", name, a),
                    ArgExpr::Literal(CapValue::List(_)) => format!(" ({} ())", name),
                })
                .collect()
        };
        // Verify clauses render in the Perl emitter's canonical key order
        // (do app field target equals not_equals contains exists needs
        // skip_if miss), then read_params in declaration order.
        const VERIFY_KEYS: [&str; 11] = [
            "do", "app", "field", "target", "equals", "not_equals", "contains", "exists",
            "needs", "skip_if", "miss",
        ];
        fn verify_value_text(value: &VerifyValue, quoted: &dyn Fn(&str) -> String) -> String {
            match value {
                VerifyValue::Text(text) => quoted(text),
                VerifyValue::Int(v) => v.to_string(),
                VerifyValue::Real(v) => v.to_string(),
                VerifyValue::Atom(atom) => atom.clone(),
            }
        }
        fn verify_spec_text(spec: &VerifySpec, quoted: &dyn Fn(&str) -> String) -> String {
            let mut text = String::new();
            for key in VERIFY_KEYS {
                if let Some((_, value)) = spec.clauses.iter().find(|(k, _)| k == key) {
                    text.push_str(&format!(" ({} {})", key, verify_value_text(value, quoted)));
                }
            }
            let mut read_params: Vec<&(String, String)> = spec.read_params.iter().collect();
            read_params.sort_by(|a, b| a.0.cmp(&b.0));
            for (name, value) in read_params {
                text.push_str(&format!(" (read_param {} {})", name, quoted(value)));
            }
            text
        }
        if let Some(verify) = &self.verify {
            match verify {
                Verify::Plain(spec) => {
                    out.push_str(&format!(" (verify{})", verify_spec_text(spec, &quoted)));
                }
                Verify::Variants { by, variants } => {
                    let mut text = format!(" (verify (by {})", quoted(by));
                    let mut sorted: Vec<&(String, VerifySpec)> = variants.iter().collect();
                    sorted.sort_by(|a, b| a.0.cmp(&b.0));
                    for (value, spec) in sorted {
                        text.push_str(&format!(
                            " (variant {}{})",
                            quoted(value),
                            verify_spec_text(spec, &quoted)
                        ));
                    }
                    text.push(')');
                    out.push_str(&text);
                }
            }
        }
        if let Some(conditions) = &self.when {
            let mut text = String::from(" (when");
            for condition in conditions {
                text.push(' ');
                match condition {
                    Condition::Time { from, to } => text.push_str(&format!(
                        "(time {} {})",
                        quoted(&condition_minutes_text(*from)),
                        quoted(&condition_minutes_text(*to))
                    )),
                    Condition::Days { days } => {
                        text.push_str("(days");
                        for day in days {
                            text.push_str(&format!(" :{}", weekday_name(*day)));
                        }
                        text.push(')');
                    }
                    Condition::Date { date } => {
                        text.push_str(&format!("(date {})", quoted(date)));
                    }
                    Condition::Place { place } => {
                        text.push_str(&format!("(place :{})", place));
                    }
                    Condition::Setting { app, setting, on } => {
                        text.push_str(&format!(
                            "(setting {} {} :{})",
                            quoted(app),
                            quoted(setting),
                            if *on { "on" } else { "off" }
                        ));
                    }
                }
            }
            text.push(')');
            out.push_str(&text);
        }
        if let Some(schedule) = &self.schedule {
            let text = match schedule {
                Schedule::Daily { at } => {
                    format!(" (every (day {}))", quoted(&condition_minutes_text(*at)))
                }
                Schedule::Weekday { at } => {
                    format!(" (every (weekday {}))", quoted(&condition_minutes_text(*at)))
                }
                Schedule::Interval { ms } => {
                    if ms % 3_600_000 == 0 {
                        format!(" (every (hours {}))", ms / 3_600_000)
                    } else if ms % 60_000 == 0 {
                        format!(" (every (minutes {}))", ms / 60_000)
                    } else {
                        format!(" (every (ms {}))", ms)
                    }
                }
                Schedule::Once { at } => format!(" (every (at {}))", at),
            };
            out.push_str(&text);
        }
        match &self.does {
            Does::App { app, action, args } => {
                out.push_str(&format!(
                    " (does (app {} {}{}))",
                    quoted(app),
                    quoted(action),
                    arg_text(args)
                ));
            }
            Does::Tool { name, args } => {
                out.push_str(&format!(
                    " (does (tool {}{}))",
                    quoted(name),
                    arg_text(args)
                ));
            }
            Does::None => {}
        }
        for example in &self.examples {
            let mut text = format!(" (example {}", quoted(&example.text));
            let mut sorted: Vec<&(String, CapValue)> = example.args.iter().collect();
            sorted.sort_by(|a, b| a.0.cmp(&b.0));
            for (name, value) in sorted {
                text.push_str(&format!(" ({} {})", name, match value {
                    CapValue::Text(s) => quoted(s),
                    CapValue::Int(v) => v.to_string(),
                    CapValue::Real(v) => v.to_string(),
                    CapValue::Keyword(k) => format!(":{}", k),
                    CapValue::Atom(a) => a.clone(),
                    CapValue::List(_) => "()".to_string(),
                }));
            }
            text.push(')');
            out.push_str(&text);
        }
        out.push(')');
        out
    }
}

/// Native collection the capability registry rows live in. The name
/// matches the SQLite mirror (`jawncode_index` in `database/schema.sql`)
/// so the change feed and the service name one collection everywhere.
pub const INDEX_COLLECTION: &str = "jawncode_index";

/// Registry row schema version, matching `$JAWNCODE_INDEX_SCHEMA` in
/// `AgentTools.pm`. Bump it when a row field changes meaning; the
/// change-feed importer refuses rows from other versions.
pub const INDEX_SCHEMA_VERSION: u32 = 1;

/// One capability-registry row in its native JDoc shape: the fields the
/// Guide/voice lookup scores and filters on, plus the compiled IR the
/// service executes. This is the draft row shape for slice 13; storing
/// and searching these rows (FTS/vector) lands with the slice 5/6
/// service and FTS crates, which consume `to_jdoc` unchanged.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct CapabilityIndexRow {
    /// Capability name (the primary key, as in `jawncode_index`).
    pub name: String,
    /// Voice words as one space-joined text (the `words` column).
    pub words: String,
    /// Description prose (the `desc` column).
    pub desc: String,
    /// Owning app: the `does` app-prim's app, or empty for tool/atomic
    /// capabilities (mirrors `_agent_tool_definition_app`).
    pub app: String,
    /// Voice group (`grp`, `group` being reserved in SQL).
    pub grp: String,
    /// Surfaces the capability is offered on.
    pub surfaces: Vec<String>,
    /// SHA-256 hex of the capability's source form text (mirrors
    /// `sha256_hex($source)` in the Perl compact row). The caller owns
    /// the exact source text (emitter output or change-feed spec), so
    /// a source edit is visible as a hash change.
    pub source_hash: String,
    /// The compiled IR in canonical spelling (`to_canonical`).
    pub ir: String,
    /// Example utterance texts (their slot args ride inside `ir`).
    pub examples: Vec<String>,
}

fn json_escape_into(text: &str, out: &mut String) {
    out.push('"');
    for ch in text.chars() {
        match ch {
            '"' => out.push_str("\\\""),
            '\\' => out.push_str("\\\\"),
            '\n' => out.push_str("\\n"),
            '\r' => out.push_str("\\r"),
            '\t' => out.push_str("\\t"),
            c if (c as u32) < 0x20 => out.push_str(&format!("\\u{:04x}", c as u32)),
            c => out.push(c),
        }
    }
    out.push('"');
}

fn json_string_array_into(items: &[String], out: &mut String) {
    out.push('[');
    for (idx, item) in items.iter().enumerate() {
        if idx > 0 {
            out.push(',');
        }
        json_escape_into(item, out);
    }
    out.push(']');
}

impl CapabilityIndexRow {
    /// Encode one compiled capability as a registry row. `source_text`
    /// is that capability's source form text, hashed verbatim for
    /// `source_hash`; `ir` is the canonical compiled form.
    pub fn from_definition(def: &CapabilityDef, source_text: &str) -> Self {
        use sha2::Digest;
        let digest = sha2::Sha256::digest(source_text.as_bytes());
        CapabilityIndexRow {
            name: def.name.clone(),
            words: def.words.join(" "),
            desc: def.desc.clone(),
            app: match &def.does {
                Does::App { app, .. } => app.clone(),
                Does::Tool { .. } | Does::None => String::new(),
            },
            grp: def.group.clone().unwrap_or_default(),
            surfaces: def.surfaces.clone(),
            source_hash: digest.iter().map(|b| format!("{:02x}", b)).collect(),
            ir: def.to_canonical(),
            examples: def.examples.iter().map(|e| e.text.clone()).collect(),
        }
    }

    /// The row as a typed JDoc document (sorted keys, via
    /// `jawnql_types::Value::object_from`). This is the value the
    /// service stores; FTS/vector rows derive from the same fields
    /// (`name`, `words`, `desc`, `app`, `grp`, `surfaces` mirror the
    /// `jawncode_index_fts` columns).
    pub fn to_jdoc(&self) -> jawnql_types::Value {
        let texts = |items: &[String]| {
            jawnql_types::Value::Array(
                items.iter().map(|i| jawnql_types::Value::Text(i.clone())).collect(),
            )
        };
        jawnql_types::Value::object_from(vec![
            ("name".to_string(), jawnql_types::Value::Text(self.name.clone())),
            ("words".to_string(), jawnql_types::Value::Text(self.words.clone())),
            ("desc".to_string(), jawnql_types::Value::Text(self.desc.clone())),
            ("app".to_string(), jawnql_types::Value::Text(self.app.clone())),
            ("grp".to_string(), jawnql_types::Value::Text(self.grp.clone())),
            ("surfaces".to_string(), texts(&self.surfaces)),
            ("source_hash".to_string(), jawnql_types::Value::Text(self.source_hash.clone())),
            ("ir".to_string(), jawnql_types::Value::Text(self.ir.clone())),
            ("examples".to_string(), texts(&self.examples)),
        ])
    }

    /// The row as one deterministic JSONL line: keys sorted
    /// (`app`, `desc`, `examples`, `grp`, `ir`, `name`, `source_hash`,
    /// `surfaces`, `words`), no spaces. This is the fixture/wire
    /// spelling the golden tests compare; storage uses `to_jdoc`.
    pub fn to_json_line(&self) -> String {
        let mut out = String::from("{");
        let field = |key: &str, out: &mut String, first: &mut bool| {
            if !*first {
                out.push(',');
            }
            *first = false;
            json_escape_into(key, out);
            out.push(':');
        };
        let mut first = true;
        field("app", &mut out, &mut first);
        json_escape_into(&self.app, &mut out);
        field("desc", &mut out, &mut first);
        json_escape_into(&self.desc, &mut out);
        field("examples", &mut out, &mut first);
        json_string_array_into(&self.examples, &mut out);
        field("grp", &mut out, &mut first);
        json_escape_into(&self.grp, &mut out);
        field("ir", &mut out, &mut first);
        json_escape_into(&self.ir, &mut out);
        field("name", &mut out, &mut first);
        json_escape_into(&self.name, &mut out);
        field("source_hash", &mut out, &mut first);
        json_escape_into(&self.source_hash, &mut out);
        field("surfaces", &mut out, &mut first);
        json_string_array_into(&self.surfaces, &mut out);
        field("words", &mut out, &mut first);
        json_escape_into(&self.words, &mut out);
        out.push('}');
        out
    }
}

fn json_skip_ws(chars: &[char], at: &mut usize) {
    while matches!(chars.get(*at), Some(c) if c.is_whitespace()) {
        *at += 1;
    }
}

fn json_parse_string(chars: &[char], at: &mut usize) -> Result<String, JawncodeError> {
    if chars.get(*at) != Some(&'"') {
        return Err(JawncodeError::BadCapability(
            "expected a json string".to_string(),
        ));
    }
    *at += 1;
    let mut out = String::new();
    while let Some(&ch) = chars.get(*at) {
        *at += 1;
        match ch {
            '"' => return Ok(out),
            '\\' => {
                let esc = *chars.get(*at).ok_or_else(|| {
                    JawncodeError::BadCapability("truncated json escape".to_string())
                })?;
                *at += 1;
                match esc {
                    '"' => out.push('"'),
                    '\\' => out.push('\\'),
                    '/' => out.push('/'),
                    'n' => out.push('\n'),
                    'r' => out.push('\r'),
                    't' => out.push('\t'),
                    'b' => out.push('\u{0008}'),
                    'f' => out.push('\u{000c}'),
                    'u' => {
                        let mut code = 0u32;
                        for _ in 0..4 {
                            let hex = *chars.get(*at).ok_or_else(|| {
                                JawncodeError::BadCapability("truncated json unicode".to_string())
                            })?;
                            *at += 1;
                            code = code * 16
                                + hex.to_digit(16).ok_or_else(|| {
                                    JawncodeError::BadCapability(
                                        "bad json unicode escape".to_string(),
                                    )
                                })?;
                        }
                        out.push(char::from_u32(code).unwrap_or('\u{fffd}'));
                    }
                    other => {
                        return Err(JawncodeError::BadCapability(format!(
                            "unknown json escape \\{other}"
                        )))
                    }
                }
            }
            other => out.push(other),
        }
    }
    Err(JawncodeError::BadCapability(
        "unterminated json string".to_string(),
    ))
}

fn json_parse_string_array(chars: &[char], at: &mut usize) -> Result<Vec<String>, JawncodeError> {
    if chars.get(*at) != Some(&'[') {
        return Err(JawncodeError::BadCapability(
            "expected a json array".to_string(),
        ));
    }
    *at += 1;
    let mut out = Vec::new();
    json_skip_ws(chars, at);
    if chars.get(*at) == Some(&']') {
        *at += 1;
        return Ok(out);
    }
    loop {
        json_skip_ws(chars, at);
        out.push(json_parse_string(chars, at)?);
        json_skip_ws(chars, at);
        match chars.get(*at) {
            Some(&',') => *at += 1,
            Some(&']') => {
                *at += 1;
                return Ok(out);
            }
            _ => {
                return Err(JawncodeError::BadCapability(
                    "malformed json array".to_string(),
                ))
            }
        }
    }
}

impl CapabilityIndexRow {
    /// Parse one native `jawncode_index` row from its JSONL line (the
    /// inverse of [`CapabilityIndexRow::to_json_line`], the spelling the
    /// emitter and change feed share).
    pub fn from_json_line(line: &str) -> Result<Self, JawncodeError> {
        let chars: Vec<char> = line.trim().chars().collect();
        let mut at = 0usize;
        json_skip_ws(&chars, &mut at);
        if chars.get(at) != Some(&'{') {
            return Err(JawncodeError::BadCapability(
                "index row must be a json object".to_string(),
            ));
        }
        at += 1;
        let mut fields: BTreeMap<String, String> = BTreeMap::new();
        let mut arrays: BTreeMap<String, Vec<String>> = BTreeMap::new();
        loop {
            json_skip_ws(&chars, &mut at);
            match chars.get(at) {
                Some(&'}') => {
                    at += 1;
                    break;
                }
                Some(&',') => at += 1,
                Some(&'"') => {
                    let key = json_parse_string(&chars, &mut at)?;
                    json_skip_ws(&chars, &mut at);
                    if chars.get(at) != Some(&':') {
                        return Err(JawncodeError::BadCapability(format!(
                            "expected ':' after json key '{key}'"
                        )));
                    }
                    at += 1;
                    json_skip_ws(&chars, &mut at);
                    if chars.get(at) == Some(&'[') {
                        arrays.insert(key, json_parse_string_array(&chars, &mut at)?);
                    } else {
                        fields.insert(key, json_parse_string(&chars, &mut at)?);
                    }
                }
                _ => {
                    return Err(JawncodeError::BadCapability(
                        "malformed json index row".to_string(),
                    ))
                }
            }
        }
        json_skip_ws(&chars, &mut at);
        if at != chars.len() {
            return Err(JawncodeError::BadCapability(
                "trailing content after json index row".to_string(),
            ));
        }
        let take = |key: &str| -> Result<String, JawncodeError> {
            fields.get(key).cloned().ok_or_else(|| {
                JawncodeError::BadCapability(format!("index row missing '{key}'"))
            })
        };
        Ok(CapabilityIndexRow {
            name: take("name")?,
            words: take("words")?,
            desc: take("desc")?,
            app: take("app")?,
            grp: take("grp")?,
            surfaces: arrays.get("surfaces").cloned().unwrap_or_default(),
            source_hash: take("source_hash")?,
            ir: take("ir")?,
            examples: arrays.get("examples").cloned().unwrap_or_default(),
        })
    }
}

/// The FTS mirror fields of one registry row, mirroring the
/// `jawncode_index_fts` columns (`name, words, desc, app, grp,
/// surfaces`). `surfaces` is the compact JSON array text the SQLite
/// mirror stores. The slice 5 FTS crate consumes these unchanged.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct FtsFields {
    /// Capability name.
    pub name: String,
    /// Voice words text.
    pub words: String,
    /// Description text.
    pub desc: String,
    /// Owning app (empty for tool/atomic rows).
    pub app: String,
    /// Voice group.
    pub grp: String,
    /// Surfaces as compact JSON array text.
    pub surfaces: String,
}

impl CapabilityIndexRow {
    /// This row's FTS mirror fields.
    pub fn to_fts_fields(&self) -> FtsFields {
        let mut surfaces = String::new();
        json_string_array_into(&self.surfaces, &mut surfaces);
        FtsFields {
            name: self.name.clone(),
            words: self.words.clone(),
            desc: self.desc.clone(),
            app: self.app.clone(),
            grp: self.grp.clone(),
            surfaces,
        }
    }

    /// The searchable text of the row (`name words desc app grp`,
    /// space-joined): the input a future vector embedding derives
    /// from, and the text the FTS tokenizer folds.
    pub fn search_text(&self) -> String {
        [self.name.as_str(), self.words.as_str(), self.desc.as_str(), self.app.as_str(), self.grp.as_str()]
            .iter()
            .filter(|part| !part.is_empty())
            .copied()
            .collect::<Vec<&str>>()
            .join(" ")
    }
}

fn fold_text(text: &str) -> String {
    text.chars().flat_map(|c| c.to_lowercase()).collect()
}

fn fold_tokens(text: &str) -> Vec<String> {
    fold_text(text)
        .split(|c: char| !c.is_alphanumeric())
        .filter(|t| !t.is_empty())
        .map(|t| t.to_string())
        .collect()
}

fn contains_at_boundary(haystack: &str, needle: &str) -> bool {
    if needle.is_empty() {
        return false;
    }
    let mut start = 0;
    while let Some(rel) = haystack[start..].find(needle) {
        let i = start + rel;
        let before_ok = i == 0 || !haystack[..i].chars().last().map(|c| c.is_alphanumeric()).unwrap_or(false);
        let after_idx = i + needle.len();
        let after_ok = after_idx >= haystack.len()
            || !haystack[after_idx..].chars().next().map(|c| c.is_alphanumeric()).unwrap_or(false);
        if before_ok && after_ok {
            return true;
        }
        start = i + 1;
    }
    false
}

/// One row's folded score fields, computed once when the row is
/// upserted so search does not re-fold text or rebuild token sets on
/// every query. The fields fold exactly like `fold_text`/`fold_tokens`.
#[derive(Debug, Clone)]
struct FoldedRow {
    name: String,
    words: String,
    desc: String,
    app: String,
    group: String,
    name_tokens: BTreeSet<String>,
    word_tokens: BTreeSet<String>,
    desc_tokens: BTreeSet<String>,
}

impl FoldedRow {
    fn from_row(row: &CapabilityIndexRow) -> Self {
        FoldedRow {
            name: fold_text(&row.name),
            words: fold_text(&row.words),
            desc: fold_text(&row.desc),
            app: fold_text(&row.app),
            group: fold_text(&row.grp),
            name_tokens: fold_tokens(&row.name).into_iter().collect(),
            word_tokens: fold_tokens(&row.words).into_iter().collect(),
            desc_tokens: fold_tokens(&row.desc).into_iter().collect(),
        }
    }
}

/// One row's match score, mirroring `_jawncode_row_score` in
/// `AgentTools.pm`: exact name 12, name token 6, name substring 2,
/// words token 5 (else substring 2), desc token 3 (else substring 1),
/// app exact 4 (else word-boundary 2), group exact 2 (else boundary 1).
/// Every term contributes. Folding is lowercase + alphanumeric
/// tokenization; the unicode61 FTS mirror additionally folds
/// diacritics at the service layer.
fn registry_row_score(folded: &FoldedRow, terms: &[String]) -> i64 {
    let name = folded.name.as_str();
    let words = folded.words.as_str();
    let desc = folded.desc.as_str();
    let app = folded.app.as_str();
    let group = folded.group.as_str();
    let name_tokens = &folded.name_tokens;
    let word_tokens = &folded.word_tokens;
    let desc_tokens = &folded.desc_tokens;
    let mut score = 0i64;
    for term in terms {
        if term.is_empty() {
            continue;
        }
        let term_text = term.as_str();
        let mut hit = 0i64;
        if name == term_text {
            hit += 12;
        }
        if name_tokens.contains(term_text) {
            hit += 6;
        }
        if name != term_text && name.contains(term_text) {
            hit += 2;
        }
        if word_tokens.contains(term_text) {
            hit += 5;
        } else if words.contains(term_text) {
            hit += 2;
        }
        if desc_tokens.contains(term_text) {
            hit += 3;
        } else if desc.contains(term_text) {
            hit += 1;
        }
        if app == term_text {
            hit += 4;
        } else if contains_at_boundary(app, term_text) {
            hit += 2;
        }
        if group == term_text {
            hit += 2;
        } else if contains_at_boundary(group, term_text) {
            hit += 1;
        }
        score += hit;
    }
    score
}

/// One search result: the registry row, its compiled plan, and the
/// score that ranked it. This is the one-call lookup payload: the
/// service returns the best hit's row plus `plan` without a second
/// compile round trip.
#[derive(Debug, Clone, PartialEq)]
pub struct RegistryHit {
    /// Score against the query terms (0 for an empty query).
    pub score: i64,
    /// The matched registry row.
    pub row: CapabilityIndexRow,
    /// The compiled capability (the plan to execute).
    pub plan: CapabilityDef,
}

/// The in-process capability registry: compiled capabilities keyed by
/// name with their `jawncode_index` rows, kept current by upserts
/// (the change feed replaces a row by name). Search mirrors the Perl
/// `jawncode_index_search` contract (surface/app filters, score
/// descending then name, limit clamped 1..=50, default 20); storage
/// to JDoc/FTS happens through the row encoders when the slice 5/6
/// service and FTS crates expose their APIs.
#[derive(Debug, Default, Clone)]
pub struct CapabilityRegistry {
    entries: BTreeMap<String, (CapabilityIndexRow, CapabilityDef, FoldedRow)>,
}

impl CapabilityRegistry {
    /// An empty registry.
    pub fn new() -> Self {
        CapabilityRegistry { entries: BTreeMap::new() }
    }

    /// Build a registry from registry sources (see [`compile_registry`]),
    /// hashing each capability's containing source text.
    pub fn from_sources(sources: &[&str]) -> Result<Self, JawncodeError> {
        let mut registry = CapabilityRegistry::new();
        for source in sources {
            registry.add_source(source)?;
        }
        Ok(registry)
    }

    /// Compile one source and upsert every capability it defines.
    /// Returns how many were stored.
    pub fn add_source(&mut self, source_text: &str) -> Result<usize, JawncodeError> {
        let defs = compile_program(source_text)?;
        let count = defs.len();
        for def in defs {
            self.insert(&def, source_text);
        }
        Ok(count)
    }

    /// Upsert one compiled capability under its name, encoding its
    /// registry row from `source_text`.
    pub fn insert(&mut self, def: &CapabilityDef, source_text: &str) {
        let row = CapabilityIndexRow::from_definition(def, source_text);
        let folded = FoldedRow::from_row(&row);
        self.entries.insert(def.name.clone(), (row, def.clone(), folded));
    }

    /// Remove one capability by name; true when it was present.
    pub fn remove(&mut self, name: &str) -> bool {
        self.entries.remove(name).is_some()
    }

    /// The registry row for one name, when stored.
    pub fn get(&self, name: &str) -> Option<&CapabilityIndexRow> {
        self.entries.get(name).map(|(row, _, _)| row)
    }

    /// The registry hit (score 0) for one capability by name, with its
    /// compiled plan, without running a search. Used when retrieval picks the
    /// capability from the native FTS/vector index by name.
    pub fn hit(&self, name: &str) -> Option<RegistryHit> {
        self.entries.get(name).map(|(row, plan, _)| RegistryHit {
            score: 0,
            row: row.clone(),
            plan: plan.clone(),
        })
    }

    /// The compiled plan for one name, when stored.
    pub fn plan(&self, name: &str) -> Option<&CapabilityDef> {
        self.entries.get(name).map(|(_, def, _)| def)
    }

    /// How many capabilities are stored.
    pub fn len(&self) -> usize {
        self.entries.len()
    }

    /// Whether the registry is empty.
    pub fn is_empty(&self) -> bool {
        self.entries.is_empty()
    }

    /// All rows, in name order.
    pub fn rows(&self) -> Vec<&CapabilityIndexRow> {
        self.entries.values().map(|(row, _, _)| row).collect()
    }

    /// Search by explicit terms, mirroring `jawncode_index_search`:
    /// optional exact `surface` membership and `app` filters, score
    /// descending then name ascending, `limit` clamped to 1..=50
    /// (0 means the default 20). Rows scoring 0 are dropped when
    /// terms are given; an empty term list returns every row at
    /// score 0 in name order.
    pub fn search_terms(
        &self,
        terms: &[&str],
        surface: Option<&str>,
        app: Option<&str>,
        limit: usize,
    ) -> Vec<RegistryHit> {
        let folded: Vec<String> = terms
            .iter()
            .map(|t| fold_text(t).trim().to_string())
            .filter(|t| !t.is_empty())
            .collect();
        let limit = if limit == 0 { 20 } else { limit.clamp(1, 50) };
        let mut hits: Vec<RegistryHit> = Vec::new();
        for (row, def, cached) in self.entries.values() {
            if let Some(surface) = surface {
                if !row.surfaces.iter().any(|s| s == surface) {
                    continue;
                }
            }
            if let Some(app) = app {
                if row.app != app {
                    continue;
                }
            }
            let score = if folded.is_empty() { 0 } else { registry_row_score(cached, &folded) };
            if !folded.is_empty() && score <= 0 {
                continue;
            }
            hits.push(RegistryHit { score, row: row.clone(), plan: def.clone() });
        }
        hits.sort_by(|a, b| b.score.cmp(&a.score).then_with(|| a.row.name.cmp(&b.row.name)));
        hits.truncate(limit);
        hits
    }

    /// Search by query text: the text is folded and tokenized on
    /// non-alphanumeric boundaries, then ranked like `search_terms`.
    pub fn search(
        &self,
        query: &str,
        surface: Option<&str>,
        app: Option<&str>,
        limit: usize,
    ) -> Vec<RegistryHit> {
        let tokens = fold_tokens(query);
        let refs: Vec<&str> = tokens.iter().map(|t| t.as_str()).collect();
        self.search_terms(&refs, surface, app, limit)
    }

    /// The one-call lookup: the best capability for `query` on
    /// `surface`, with its compiled plan attached, when anything
    /// scores above zero.
    pub fn lookup_best(&self, query: &str, surface: Option<&str>) -> Option<RegistryHit> {
        self.search(query, surface, None, 1).into_iter().next()
    }

    /// Every row as a JSONL document (name order), the spelling the
    /// change-feed importer and the fixtures share.
    pub fn to_jsonl(&self) -> String {
        self.entries
            .values()
            .map(|(row, _, _)| row.to_json_line())
            .collect::<Vec<String>>()
            .join("\n")
    }

    /// Upsert one native row by name (the change-feed replace): the plan is
    /// rebuilt from the row's canonical `ir`, and the row itself (including
    /// its `source_hash`) is stored verbatim.
    pub fn apply_row(&mut self, row: CapabilityIndexRow) -> Result<(), JawncodeError> {
        let def = compile_program(&row.ir)?
            .into_iter()
            .find(|def| def.name == row.name)
            .ok_or_else(|| {
                JawncodeError::BadCapability(format!(
                    "row ir does not define capability '{}'",
                    row.name
                ))
            })?;
        let folded = FoldedRow::from_row(&row);
        self.entries.insert(row.name.clone(), (row, def, folded));
        Ok(())
    }

    /// Import a JSONL batch of native rows (the change feed / emitter
    /// importer), upserting each row by name; returns how many were applied.
    /// Blank lines are ignored.
    pub fn apply_jsonl(&mut self, text: &str) -> Result<usize, JawncodeError> {
        let mut applied = 0;
        for line in text.lines() {
            let line = line.trim();
            if line.is_empty() {
                continue;
            }
            let row = CapabilityIndexRow::from_json_line(line)?;
            self.apply_row(row)?;
            applied += 1;
        }
        Ok(applied)
    }
}

fn clause_string(items: &[Sexpr], idx: usize) -> Option<String> {
    match items.get(idx) {
        Some(Sexpr::Str(text)) => Some(text.clone()),
        Some(Sexpr::Atom(atom)) => Some(atom.clone()),
        _ => None,
    }
}

fn clause_keyword(items: &[Sexpr], idx: usize) -> Option<String> {
    match items.get(idx) {
        Some(Sexpr::Keyword(keyword)) => Some(keyword.clone()),
        Some(Sexpr::Atom(atom)) => Some(atom.clone()),
        _ => None,
    }
}

fn compile_args(items: &[Sexpr]) -> Result<Vec<(String, ArgExpr)>, JawncodeError> {
    let mut args = Vec::new();
    for item in items {
        match item {
            Sexpr::List(parts) if parts.len() == 2 => {
                let name = match &parts[0] {
                    Sexpr::Atom(atom) => atom.clone(),
                    _ => {
                        return Err(JawncodeError::BadCapability(
                            "does argument needs a slot name".to_string(),
                        ))
                    }
                };
                args.push((name, compile_arg(&parts[1])?));
            }
            _ => {
                return Err(JawncodeError::BadCapability(
                    "does arguments are (slot value) pairs".to_string(),
                ))
            }
        }
    }
    Ok(args)
}

fn compile_does(form: &Sexpr) -> Result<Does, JawncodeError> {
    let bad = |msg: &str| JawncodeError::BadCapability(msg.to_string());
    let Sexpr::List(items) = form else {
        return Err(bad("does clause must be a list"));
    };
    // (does (app "x" "y" …)) / (does (tool "x" …))
    let Some(Sexpr::List(call)) = items.get(1) else {
        return Err(bad("does needs one call form"));
    };
    match call.first() {
        Some(Sexpr::Atom(head)) if head == "app" => {
            let app = clause_string(call, 1).ok_or_else(|| bad("app call needs an app name"))?;
            let action =
                clause_string(call, 2).ok_or_else(|| bad("app call needs an action"))?;
            Ok(Does::App {
                app,
                action,
                args: compile_args(&call[3..])?,
            })
        }
        Some(Sexpr::Atom(head)) if head == "tool" => {
            let name = clause_string(call, 1).ok_or_else(|| bad("tool call needs a name"))?;
            Ok(Does::Tool {
                name,
                args: compile_args(&call[2..])?,
            })
        }
        _ => Err(bad("does call must be (app …) or (tool …)")),
    }
}

fn verify_scalar(form: &Sexpr) -> Result<VerifyValue, JawncodeError> {
    Ok(match form {
        Sexpr::Str(text) => VerifyValue::Text(text.clone()),
        Sexpr::Var(name) => VerifyValue::Text(format!("${}", name)),
        Sexpr::Keyword(keyword) => VerifyValue::Atom(keyword.clone()),
        Sexpr::Atom(atom) => {
            if let Ok(int) = atom.parse::<i64>() {
                VerifyValue::Int(int)
            } else if let Ok(real) = atom.parse::<f64>() {
                VerifyValue::Real(real)
            } else {
                VerifyValue::Atom(atom.clone())
            }
        }
        other => {
            return Err(JawncodeError::BadCapability(format!(
                "unsupported verify value {}",
                other.to_canonical()
            )))
        }
    })
}

fn compile_verify_spec(clauses: &[Sexpr]) -> Result<VerifySpec, JawncodeError> {
    let bad = |msg: &str| JawncodeError::BadCapability(msg.to_string());
    let mut spec = VerifySpec::default();
    for clause in clauses {
        let Sexpr::List(parts) = clause else {
            return Err(bad("verify clauses must be lists"));
        };
        let head = match parts.first() {
            Some(Sexpr::Atom(atom)) => atom.as_str(),
            _ => return Err(bad("verify clause needs a head atom")),
        };
        if head == "read_param" {
            let name = match parts.get(1) {
                Some(Sexpr::Atom(atom)) => atom.clone(),
                _ => return Err(bad("read_param needs a name")),
            };
            let value = clause_string(parts, 2).ok_or_else(|| bad("read_param needs a value"))?;
            spec.read_params.push((name, value));
            continue;
        }
        let mut value = verify_scalar(
            parts.get(1).ok_or_else(|| bad("verify clause needs a value"))?,
        )?;
        if head == "exists" {
            value = match &value {
                VerifyValue::Atom(atom) if atom == "true" || atom == "1" => VerifyValue::Int(1),
                VerifyValue::Atom(atom) if atom == "false" || atom == "0" => VerifyValue::Int(0),
                other => other.clone(),
            };
        }
        spec.clauses.push((head.to_string(), value));
    }
    Ok(spec)
}

fn compile_verify(clause: &Sexpr) -> Result<Verify, JawncodeError> {
    let bad = |msg: &str| JawncodeError::BadCapability(msg.to_string());
    let Sexpr::List(parts) = clause else {
        return Err(bad("verify clause must be a list"));
    };
    let mut by: Option<String> = None;
    let mut variants: Vec<(String, VerifySpec)> = Vec::new();
    let mut plain: Vec<Sexpr> = Vec::new();
    for item in &parts[1..] {
        match item.head_symbol() {
            Some("by") => {
                let Sexpr::List(sub) = item else { return Err(bad("bad verify by")) };
                by = Some(clause_string(sub, 1).ok_or_else(|| bad("verify by needs a name"))?);
            }
            Some("variant") => {
                let Sexpr::List(sub) = item else { return Err(bad("bad verify variant")) };
                let key = clause_string(sub, 1)
                    .ok_or_else(|| bad("verify variant needs a value"))?
                    .to_lowercase();
                variants.push((key, compile_verify_spec(&sub[2..])?));
            }
            _ => plain.push(item.clone()),
        }
    }
    if let Some(by) = by {
        if !plain.is_empty() {
            return Err(bad("verify mixes plain clauses and variants"));
        }
        return Ok(Verify::Variants { by, variants });
    }
    Ok(Verify::Plain(compile_verify_spec(&plain)?))
}

/// One structured `when` predicate. The vocabulary is closed, mirroring
/// `_cap_lang_condition` in `CapabilityLang.pm`: anything else is refused
/// at compile time, never widened at run time.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Condition {
    /// `(time "08:00" "10:00")` — half-open minute window; `from > to`
    /// wraps past midnight.
    Time {
        /// Window start, minutes since midnight.
        from: u32,
        /// Window end (exclusive), minutes since midnight.
        to: u32,
    },
    /// `(days :mon :tue)` — weekdays, Sunday = 0, sorted and deduped.
    Days {
        /// Weekday numbers 0 (Sun) .. 6 (Sat).
        days: Vec<u8>,
    },
    /// `(date "2026-12-07")` — one calendar day, kept as written.
    Date {
        /// `YYYY-MM-DD` (validated against the calendar at compile).
        date: String,
    },
    /// `(place :home)` — the caller's place, compared lower-cased.
    Place {
        /// `home` or `away`.
        place: String,
    },
    /// `(setting "music" "enabled" :on)` — an app setting's on/off state.
    Setting {
        /// Owning app name.
        app: String,
        /// Setting name within the app.
        setting: String,
        /// Expected state.
        on: bool,
    },
}

fn condition_minutes_text(minutes: u32) -> String {
    format!("{:02}:{:02}", minutes / 60, minutes % 60)
}

/// Weekday number (Sunday = 0) for a three-letter name, case-insensitive.
fn weekday_number(name: &str) -> Option<u8> {
    match name.to_ascii_lowercase().as_str() {
        "sun" => Some(0),
        "mon" => Some(1),
        "tue" => Some(2),
        "wed" => Some(3),
        "thu" => Some(4),
        "fri" => Some(5),
        "sat" => Some(6),
        _ => None,
    }
}

/// Weekday three-letter name for a weekday number (Sunday = 0).
fn weekday_name(day: u8) -> &'static str {
    match day {
        1 => "mon",
        2 => "tue",
        3 => "wed",
        4 => "thu",
        5 => "fri",
        6 => "sat",
        _ => "sun",
    }
}

/// A scalar node's text for condition/schedule operands: strings, atoms
/// and keywords carry their spelling; lists/vars do not (mirrors the
/// Perl reader's `_cap_lang_atom`).
fn operand_text(form: &Sexpr) -> Option<String> {
    match form {
        Sexpr::Str(text) => Some(text.clone()),
        Sexpr::Atom(atom) => Some(atom.clone()),
        Sexpr::Keyword(keyword) => Some(keyword.clone()),
        _ => None,
    }
}

/// `"HH:MM"` (1–2 digit hour) to minutes since midnight, or None.
/// Mirrors `_cap_lang_minutes`: hour ≤ 23, minutes 00–59 exact width 2.
fn parse_minutes_of_day(form: &Sexpr) -> Option<u32> {
    let text = operand_text(form)?;
    let (hour, minute) = text.split_once(':')?;
    if hour.is_empty() || hour.len() > 2 || !hour.bytes().all(|b| b.is_ascii_digit()) {
        return None;
    }
    if minute.len() != 2 || !minute.bytes().all(|b| b.is_ascii_digit()) {
        return None;
    }
    let hour: u32 = hour.parse().ok()?;
    let minute: u32 = minute.parse().ok()?;
    if hour > 23 || minute > 59 {
        return None;
    }
    Some(hour * 60 + minute)
}

/// Days from civil date (Howard Hinnant's algorithm), proleptic Gregorian.
fn days_from_civil(y: i64, m: u32, d: u32) -> i64 {
    let y = if m <= 2 { y - 1 } else { y };
    let era = if y >= 0 { y } else { y - 399 } / 400;
    let yoe = (y - era * 400) as i64;
    let mp = if m > 2 { (m - 3) as i64 } else { (m + 9) as i64 };
    let doy = (153 * mp + 2) / 5 + d as i64 - 1;
    let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy;
    era * 146097 + doe - 719468
}

/// Civil date `(year, month, day)` for a day count since 1970-01-01.
fn civil_from_days(z: i64) -> (i64, u32, u32) {
    let z = z + 719468;
    let era = if z >= 0 { z } else { z - 146096 } / 146097;
    let doe = (z - era * 146097) as i64;
    let yoe = (doe - doe / 1460 + doe / 36524 - doe / 146096) / 365;
    let y = yoe + era * 400;
    let doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
    let mp = (5 * doy + 2) / 153;
    let d = (doy - (153 * mp + 2) / 5 + 1) as u32;
    let m = if mp < 10 { mp + 3 } else { mp - 9 } as u32;
    (if m <= 2 { y + 1 } else { y }, m, d)
}

fn parse_date_parts(text: &str) -> Option<(i64, u32, u32)> {
    let mut parts = text.split('-');
    let y: i64 = parts.next()?.parse().ok()?;
    let m: u32 = parts.next()?.parse().ok()?;
    let d: u32 = parts.next()?.parse().ok()?;
    if parts.next().is_some() {
        return None;
    }
    Some((y, m, d))
}

/// A `YYYY-MM-DD` string that names a real calendar day (the Perl
/// round-trip through `timegm`/`gmtime`), as epoch ms at UTC midnight.
fn date_string_to_ms(text: &str) -> Option<i64> {
    if text.len() != 10 || text.as_bytes().get(4) != Some(&b'-') || text.as_bytes().get(7) != Some(&b'-') {
        return None;
    }
    let (y, m, d) = parse_date_parts(text)?;
    if !(1..=12).contains(&m) || !(1..=31).contains(&d) {
        return None;
    }
    let days = days_from_civil(y, m, d);
    if civil_from_days(days) != (y, m, d) {
        return None;
    }
    Some(days * 86_400_000)
}

/// `(at …)` operand to epoch ms: a 10+ digit number, or an ISO-8601 UTC
/// instant `YYYY-MM-DDTHH:MM(:SS)?Z?` naming a real moment. Mirrors
/// `_cap_lang_instant_ms`.
fn instant_to_ms(form: &Sexpr) -> Option<i64> {
    let text = operand_text(form)?;
    if text.len() >= 10 && text.bytes().all(|b| b.is_ascii_digit()) {
        return text.parse::<i64>().ok();
    }
    let body = text.strip_suffix('Z').unwrap_or(&text);
    let (date, time) = body.split_once('T')?;
    let midnight = date_string_to_ms(date)?;
    let mut fields = time.split(':');
    let hour: i64 = fields.next()?.parse().ok()?;
    let minute: i64 = fields.next()?.parse().ok()?;
    let second: i64 = match fields.next() {
        Some(s) => s.parse().ok()?,
        None => 0,
    };
    if fields.next().is_some() || !(0..=23).contains(&hour) || !(0..=59).contains(&minute) || !(0..=59).contains(&second) {
        return None;
    }
    // The time fields must be exactly two digits each, as in Perl.
    let widths: Vec<usize> = time.split(':').map(|p| p.len()).collect();
    if widths.iter().any(|w| *w != 2) {
        return None;
    }
    Some(midnight + (hour * 3600 + minute * 60 + second) * 1000)
}

fn compile_condition(form: &Sexpr) -> Result<Condition, JawncodeError> {
    let bad = |msg: &str| JawncodeError::BadCapability(msg.to_string());
    let Sexpr::List(parts) = form else {
        return Err(bad("bad_condition"));
    };
    let head = match parts.first() {
        Some(Sexpr::Atom(atom)) => atom.as_str(),
        _ => return Err(bad("bad_condition")),
    };
    let args = &parts[1..];
    match head {
        "time" => {
            if args.len() != 2 {
                return Err(bad("time_needs_two"));
            }
            let from = parse_minutes_of_day(&args[0]).ok_or_else(|| bad("bad_time"))?;
            let to = parse_minutes_of_day(&args[1]).ok_or_else(|| bad("bad_time"))?;
            if from == to {
                return Err(bad("empty_time_window"));
            }
            Ok(Condition::Time { from, to })
        }
        "days" => {
            if args.is_empty() {
                return Err(bad("days_needs_one"));
            }
            let mut days: Vec<u8> = Vec::new();
            for arg in args {
                let name = operand_text(arg).ok_or_else(|| bad("bad_weekday"))?;
                let day = weekday_number(&name).ok_or_else(|| bad("bad_weekday"))?;
                if !days.contains(&day) {
                    days.push(day);
                }
            }
            days.sort_unstable();
            Ok(Condition::Days { days })
        }
        "date" => {
            if args.len() != 1 {
                return Err(bad("date_needs_one"));
            }
            let text = operand_text(&args[0]).ok_or_else(|| bad("bad_date"))?;
            if date_string_to_ms(&text).is_none() {
                return Err(bad("bad_date"));
            }
            Ok(Condition::Date { date: text })
        }
        "place" => {
            if args.len() != 1 {
                return Err(bad("place_needs_one"));
            }
            let text = operand_text(&args[0]).ok_or_else(|| bad("bad_place"))?;
            let place = text.to_ascii_lowercase();
            if place != "home" && place != "away" {
                return Err(bad("bad_place"));
            }
            Ok(Condition::Place { place })
        }
        "setting" => {
            if args.len() != 3 {
                return Err(bad("setting_needs_three"));
            }
            let app = operand_text(&args[0]).ok_or_else(|| bad("bad_setting"))?;
            let setting = operand_text(&args[1]).ok_or_else(|| bad("bad_setting"))?;
            if app.is_empty() || setting.is_empty() {
                return Err(bad("bad_setting"));
            }
            let state = operand_text(&args[2]).ok_or_else(|| bad("bad_setting_state"))?;
            let state = state.to_ascii_lowercase();
            let on = match state.as_str() {
                "on" | "true" | "1" => true,
                "off" | "false" | "0" => false,
                _ => return Err(bad("bad_setting_state")),
            };
            Ok(Condition::Setting { app, setting, on })
        }
        other => Err(bad(&format!("unknown_condition:{}", other))),
    }
}

/// A compiled `every` schedule. Intervals carry milliseconds anchored
/// at the Unix epoch; a one-off carries its instant in epoch ms.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Schedule {
    /// `(every (day "09:00"))` — daily at a minute of day (UTC unless the
    /// context supplies `schedule_offset_secs`).
    Daily {
        /// Minute of day, 0..1440.
        at: u32,
    },
    /// `(every (weekday "10:00"))` — Monday..Friday at a minute of day.
    Weekday {
        /// Minute of day, 0..1440.
        at: u32,
    },
    /// `(every (minutes 30))` / `(every (hours 2))` — a repeating span.
    Interval {
        /// Span in milliseconds (> 0).
        ms: i64,
    },
    /// `(every (at "2026-12-07T09:20:00Z"))` — a one-off instant.
    Once {
        /// Epoch milliseconds.
        at: i64,
    },
}

fn compile_schedule(form: &Sexpr) -> Result<Schedule, JawncodeError> {
    let bad = |msg: &str| JawncodeError::BadCapability(msg.to_string());
    let Sexpr::List(parts) = form else {
        return Err(bad("bad_schedule"));
    };
    let head = match parts.first() {
        Some(Sexpr::Atom(atom)) => atom.as_str(),
        _ => return Err(bad("bad_schedule")),
    };
    let args = &parts[1..];
    match head {
        "day" | "weekday" => {
            if args.len() != 1 {
                return Err(bad("schedule_needs_time"));
            }
            let at = parse_minutes_of_day(&args[0]).ok_or_else(|| bad("bad_time"))?;
            Ok(if head == "day" { Schedule::Daily { at } } else { Schedule::Weekday { at } })
        }
        "minutes" | "hours" => {
            if args.len() != 1 {
                return Err(bad("interval_needs_count"));
            }
            let text = operand_text(&args[0]).ok_or_else(|| bad("bad_interval"))?;
            if text.is_empty() || !text.bytes().all(|b| b.is_ascii_digit()) {
                return Err(bad("bad_interval"));
            }
            let n: i64 = text.parse().map_err(|_| bad("bad_interval"))?;
            if n <= 0 {
                return Err(bad("bad_interval"));
            }
            let ms = if head == "minutes" { n * 60_000 } else { n * 3_600_000 };
            Ok(Schedule::Interval { ms })
        }
        // Canonical-only head: the interval spelling `to_canonical`
        // emits for spans neither whole minutes nor whole hours divide.
        "ms" => {
            if args.len() != 1 {
                return Err(bad("interval_needs_count"));
            }
            let text = operand_text(&args[0]).ok_or_else(|| bad("bad_interval"))?;
            let ms: i64 = text.parse().map_err(|_| bad("bad_interval"))?;
            if ms <= 0 {
                return Err(bad("bad_interval"));
            }
            Ok(Schedule::Interval { ms })
        }
        "at" => {
            if args.len() != 1 {
                return Err(bad("at_needs_instant"));
            }
            let at = instant_to_ms(&args[0]).ok_or_else(|| bad("bad_instant"))?;
            Ok(Schedule::Once { at })
        }
        other => Err(bad(&format!("unknown_schedule:{}", other))),
    }
}

/// Compile one `(define-capability …)` form.
pub fn compile_capability(form: &Sexpr) -> Result<CapabilityDef, JawncodeError> {
    let bad = |msg: &str| JawncodeError::BadCapability(msg.to_string());
    let Sexpr::List(items) = form else {
        return Err(bad("capability form must be a list"));
    };
    if items.first().map(|f| f.to_canonical()) != Some("define-capability".to_string()) {
        return Err(bad("form head must be define-capability"));
    }
    let name = match items.get(1) {
        Some(Sexpr::List(parts)) => match parts.first() {
            Some(Sexpr::Atom(atom)) => atom.replace('-', "_"),
            _ => return Err(bad("capability signature needs a name")),
        },
        _ => return Err(bad("capability signature must be a list")),
    };
    let mut def = CapabilityDef {
        name,
        words: Vec::new(),
        desc: String::new(),
        source: "jawncode".to_string(),
        function: None,
        permission: None,
        applies: Vec::new(),
        speech: None,
        verify: None,
        when: None,
        schedule: None,
        examples: Vec::new(),
        effect: None,
        group: None,
        route: None,
        method: None,
        surfaces: Vec::new(),
        cost: None,
        scope: None,
        confirm: None,
        returns: String::new(),
        answers: Vec::new(),
        slots: Vec::new(),
        does: Does::None,
    };
    let mut saw_does = false;
    for clause in &items[2..] {
        let Sexpr::List(parts) = clause else {
            return Err(bad("capability clauses must be lists"));
        };
        let head = match parts.first() {
            Some(Sexpr::Atom(atom)) => atom.as_str(),
            _ => return Err(bad("capability clause needs a head atom")),
        };
        match head {
            "words" => {
                def.words = parts[1..]
                    .iter()
                    .filter_map(|part| clause_string(&[part.clone()], 0))
                    .collect();
            }
            "desc" => def.desc = clause_string(parts, 1).unwrap_or_default(),
            "effect" => def.effect = clause_keyword(parts, 1),
            "group" => def.group = clause_keyword(parts, 1),
            "route" => def.route = clause_string(parts, 1),
            "method" => def.method = clause_string(parts, 1).map(|m| m.to_lowercase()),
            "function" => def.function = clause_string(parts, 1),
            "source" => {
                if let Some(source) = clause_string(parts, 1) {
                    def.source = source;
                }
            }
            "permission" => def.permission = clause_keyword(parts, 1),
            "applies" => {
                def.applies = parts[1..]
                    .iter()
                    .filter_map(|part| clause_keyword(&[part.clone()], 0))
                    .collect();
            }
            "surfaces" => {
                def.surfaces = parts[1..]
                    .iter()
                    .filter_map(|part| clause_keyword(&[part.clone()], 0))
                    .collect();
            }
            "cost" => def.cost = clause_keyword(parts, 1),
            "scope" => def.scope = clause_keyword(parts, 1),
            "confirm" => def.confirm = clause_string(parts, 1),
            "returns" => def.returns = clause_string(parts, 1).unwrap_or_default(),
            "answers" => {
                def.answers = parts[1..]
                    .iter()
                    .filter_map(|part| clause_string(&[part.clone()], 0))
                    .collect();
            }
            "speech" => {
                // Speech coderefs stay in code (the Perl row carries the
                // marker only); keep the marker text.
                def.speech = clause_string(parts, 1);
            }
            "verify" => def.verify = Some(compile_verify(clause)?),
            "when" => {
                if def.when.is_some() {
                    return Err(bad("duplicate_when"));
                }
                if parts.len() < 2 {
                    return Err(bad("empty_when"));
                }
                let mut conditions = Vec::new();
                for item in &parts[1..] {
                    conditions.push(compile_condition(item)?);
                }
                def.when = Some(conditions);
            }
            "every" => {
                if def.schedule.is_some() {
                    return Err(bad("duplicate_schedule"));
                }
                if parts.len() != 2 {
                    return Err(bad("every_needs_schedule"));
                }
                def.schedule = Some(compile_schedule(&parts[1])?);
            }
            "example" => {
                let text = clause_string(parts, 1).unwrap_or_default();
                let mut args = Vec::new();
                for item in &parts[2..] {
                    let Sexpr::List(pair) = item else {
                        return Err(bad("example arguments are (slot value) pairs"));
                    };
                    let slot = match pair.first() {
                        Some(Sexpr::Atom(atom)) => atom.clone(),
                        _ => return Err(bad("example argument needs a slot name")),
                    };
                    let value_form = pair.get(1).ok_or_else(|| bad("example argument needs a value"))?;
                    let value = match compile_arg(value_form)? {
                        ArgExpr::Literal(value) => value,
                        ArgExpr::Var(name) => CapValue::Text(format!("${}", name)),
                    };
                    args.push((slot, value));
                }
                def.examples.push(Example { text, args });
            }
            "slots" => {
                for slot_form in &parts[1..] {
                    let Sexpr::List(slot_parts) = slot_form else {
                        return Err(bad("slot must be a list"));
                    };
                    let slot_name = match slot_parts.first() {
                        Some(Sexpr::Atom(atom)) => atom.clone(),
                        _ => return Err(bad("slot needs a name")),
                    };
                    let slot_type = clause_string(slot_parts, 1).unwrap_or_default();
                    let mut prose = String::new();
                    let mut required = false;
                    let mut required_prose = String::new();
                    let mut idx = 2usize;
                    while idx < slot_parts.len() {
                        match &slot_parts[idx] {
                            Sexpr::Str(text) if !required => prose = text.clone(),
                            Sexpr::Atom(atom) if atom == "required" => {
                                required = true;
                                if let Some(Sexpr::Str(text)) = slot_parts.get(idx + 1) {
                                    required_prose = text.clone();
                                    idx += 1;
                                }
                            }
                            Sexpr::Str(text) => required_prose = text.clone(),
                            _ => {}
                        }
                        idx += 1;
                    }
                    def.slots.push(Slot {
                        name: slot_name,
                        slot_type,
                        prose,
                        required,
                        required_prose,
                    });
                }
            }
            "does" => {
                def.does = compile_does(clause)?;
                saw_does = true;
            }
            _ => {
                return Err(JawncodeError::BadCapability(format!(
                    "unknown capability clause {}",
                    head
                )))
            }
        }
    }
    // Perl defaults for clauses the emitter omits: group `records`,
    // surfaces guide/associate/script. An atomic capability (route or
    // function, no does) is allowed, mirroring Perl's `no_body` rule.
    if def.group.is_none() {
        def.group = Some("records".to_string());
    }
    if def.surfaces.is_empty() {
        def.surfaces = vec!["guide".to_string(), "associate".to_string(), "script".to_string()];
    }
    // Perl's default effect when the emitter omits the clause: the
    // least upper bound of the body's primitive defaults — `app` and
    // `tool` are writes without a kind callback, and an atomic policy
    // row (no body) is read. A declared effect stays authoritative;
    // the emitter's app-action compile supplies its per-action kind.
    if def.effect.is_none() {
        def.effect = Some(match &def.does {
            Does::None => "read".to_string(),
            Does::App { .. } | Does::Tool { .. } => "write".to_string(),
        });
    }
    if !saw_does && def.route.is_none() && def.function.is_none() {
        return Err(bad("capability has no does clause"));
    }
    Ok(def)
}

/// Compile a whole program: collect macros first (calls may precede
/// definitions), expand every form, then compile the capabilities.
pub fn compile_program(text: &str) -> Result<Vec<CapabilityDef>, JawncodeError> {
    let forms = parse_program(text)?;
    let (rest, macros) = collect_macros(forms)?;
    let mut defs = Vec::new();
    for form in &rest {
        let expanded = expand_macros(form, &macros)?;
        if expanded.head_symbol() == Some("define-capability") {
            defs.push(compile_capability(&expanded)?);
        }
    }
    Ok(defs)
}

/// Compile a whole registry from in-memory sources: each source is
/// compiled on its own (its macros do not leak into the next file,
/// matching the Perl emitter's per-file compile) and the capabilities
/// concatenate in source order. This is the library entry the
/// `jawnqld` service calls to build the capability registry;
/// storing, allowing and running stay with the caller.
pub fn compile_registry(sources: &[&str]) -> Result<Vec<CapabilityDef>, JawncodeError> {
    let mut all = Vec::new();
    for source in sources {
        all.extend(compile_program(source)?);
    }
    Ok(all)
}

/// Compile a whole registry and encode its `jawncode_index` rows in the
/// same pass. Each row's `source_hash` is the SHA-256 of the source
/// text the capability was compiled from (the registry import unit is
/// the file, as with the Perl emitter). Rows follow source order.
pub fn registry_index_rows(sources: &[&str]) -> Result<Vec<CapabilityIndexRow>, JawncodeError> {
    let mut rows = Vec::new();
    for source in sources {
        for def in compile_program(source)? {
            rows.push(CapabilityIndexRow::from_definition(&def, source));
        }
    }
    Ok(rows)
}

/// One argument value of a compiled program step call.
#[derive(Debug, Clone, PartialEq)]
pub enum ProgramArg {
    /// A literal typed value.
    Literal(CapValue),
    /// `$name` referencing an earlier top-level `let` result.
    Result(String),
}

/// The compiled steps of a `(program …)` definition.
#[derive(Debug, Clone, PartialEq)]
pub enum ProgramStep {
    /// A call to a declared capability, optionally bound by a top-level `let`.
    Call {
        /// Capability name (hyphens normalised to underscores).
        capability: String,
        /// Named arguments (sorted by slot name in the canonical spelling).
        args: BTreeMap<String, ProgramArg>,
        /// Capability effect at compile time (default `read`).
        effect: String,
        /// Capability group at compile time (default `records`).
        group: String,
        /// Whether the capability needs the fingerprint unlock.
        fingerprint: bool,
        /// `let` result binding name, when this call is a top-level `let`.
        bind: Option<String>,
    },
    /// Try the first plain call, else the second.
    Fallback {
        /// The two plain-call branches.
        steps: Vec<ProgramStep>,
    },
    /// Run a plain call; a failure does not stop the program.
    Optional {
        /// The wrapped call.
        step: Box<ProgramStep>,
    },
    /// Retry a plain call up to `attempts` total tries (1..=5).
    Retry {
        /// Total attempts.
        attempts: u32,
        /// The wrapped call.
        step: Box<ProgramStep>,
    },
}

/// The compiled program IR (mirrors the Perl `_cap_lang_compile_program`).
#[derive(Debug, Clone, PartialEq)]
pub struct ProgramDef {
    /// Program name (hyphens normalised to underscores).
    pub name: String,
    /// Steps in source order.
    pub steps: Vec<ProgramStep>,
    /// Least upper bound of the steps' effects (`read`/`effect`/`write`/`compute`).
    pub effect: String,
    /// Whether any step needs the fingerprint unlock.
    pub fingerprint: bool,
    /// Provenance source (`jawncode`).
    pub source: String,
    /// Structured `when` conditions (all must hold), when declared.
    pub when: Option<Vec<Condition>>,
    /// Structured `every` schedule, when declared.
    pub schedule: Option<Schedule>,
}

/// A whole compiled source: capabilities and programs in source order.
#[derive(Debug, Clone, PartialEq)]
pub struct CompiledSource {
    /// Compiled capabilities.
    pub capabilities: Vec<CapabilityDef>,
    /// Compiled programs.
    pub programs: Vec<ProgramDef>,
}

fn valid_program_name(name: &str) -> bool {
    let mut chars = name.chars();
    match chars.next() {
        Some(c) if c.is_ascii_lowercase() => {}
        _ => return false,
    }
    let rest: Vec<char> = chars.collect();
    !rest.is_empty()
        && rest.len() <= 40
        && rest
            .iter()
            .all(|c| c.is_ascii_lowercase() || c.is_ascii_digit() || *c == '_' || *c == '-')
}

fn valid_result_name(name: &str) -> bool {
    let mut chars = name.chars();
    match chars.next() {
        Some(c) if c.is_ascii_lowercase() => {}
        _ => return false,
    }
    let rest: Vec<char> = chars.collect();
    rest.len() <= 40
        && rest
            .iter()
            .all(|c| c.is_ascii_lowercase() || c.is_ascii_digit() || *c == '_')
}

fn program_literal(form: &Sexpr) -> Option<CapValue> {
    match form {
        Sexpr::Str(text) => Some(CapValue::Text(text.clone())),
        Sexpr::Keyword(keyword) => Some(CapValue::Keyword(keyword.clone())),
        Sexpr::Atom(atom) => {
            if let Ok(int) = atom.parse::<i64>() {
                Some(CapValue::Int(int))
            } else if let Ok(real) = atom.parse::<f64>() {
                Some(CapValue::Real(real))
            } else {
                Some(CapValue::Atom(atom.clone()))
            }
        }
        _ => None,
    }
}

fn capability_fingerprint(def: &CapabilityDef) -> bool {
    def.effect.as_deref() == Some("compute")
        || matches!(def.function.as_deref(), Some("compute") | Some("run_command"))
}

fn compile_program_call(
    node: &Sexpr,
    caps: &BTreeMap<String, &CapabilityDef>,
    bound: &BTreeSet<String>,
) -> Result<ProgramStep, JawncodeError> {
    let bad = |msg: String| JawncodeError::BadCapability(msg);
    let Sexpr::List(parts) = node else {
        return Err(bad("unknown_program_step".into()));
    };
    let raw_cap = match parts.get(1) {
        Some(Sexpr::Str(text)) => text.clone(),
        _ => String::new(),
    };
    let cap_name = raw_cap.replace('-', "_");
    let cap = caps
        .get(&cap_name)
        .ok_or_else(|| bad(format!("unknown_capability:{}", cap_name)))?;
    let mut args: BTreeMap<String, ProgramArg> = BTreeMap::new();
    for arg in &parts[2..] {
        let Sexpr::List(pair) = arg else { continue };
        if pair.len() < 2 {
            continue;
        }
        let slot = match &pair[0] {
            Sexpr::Atom(atom) => atom.clone(),
            _ => continue,
        };
        if let Sexpr::Var(result) = &pair[1] {
            if !bound.contains(result) {
                return Err(bad(format!("unknown_result:{}", result)));
            }
            if !slot.is_empty() {
                args.insert(slot, ProgramArg::Result(result.clone()));
            }
            continue;
        }
        let value = program_literal(&pair[1])
            .ok_or_else(|| bad(format!("program_arg_not_literal:{}", slot)))?;
        if !slot.is_empty() {
            args.insert(slot, ProgramArg::Literal(value));
        }
    }
    for slot in &cap.slots {
        if slot.required && !args.contains_key(&slot.name) {
            return Err(bad(format!("missing_arg:{}/{}", cap_name, slot.name)));
        }
    }
    for slot in args.keys() {
        if !cap.slots.iter().any(|s| &s.name == slot) {
            return Err(bad(format!("unknown_arg:{}/{}", cap_name, slot)));
        }
    }
    Ok(ProgramStep::Call {
        capability: cap_name,
        args,
        effect: cap.effect.clone().unwrap_or_else(|| "read".to_string()),
        group: cap.group.clone().unwrap_or_else(|| "records".to_string()),
        fingerprint: capability_fingerprint(cap),
        bind: None,
    })
}

fn compile_program_branch(
    node: &Sexpr,
    caps: &BTreeMap<String, &CapabilityDef>,
    bound: &BTreeSet<String>,
) -> Result<ProgramStep, JawncodeError> {
    let bad = |msg: &str| JawncodeError::BadCapability(msg.to_string());
    match node.head_symbol() {
        Some("call") => compile_program_call(node, caps, bound),
        Some("let") => Err(bad("let_inside_wrapper")),
        Some("fallback") | Some("optional") | Some("retry") => Err(bad("nested_wrapper")),
        Some(other) => Err(bad(&format!("unknown_program_step:{}", other))),
        None => Err(bad("unknown_program_step")),
    }
}

fn program_step_effect(step: &ProgramStep) -> (usize, bool) {
    match step {
        ProgramStep::Call { effect, fingerprint, .. } => {
            let rank = match effect.as_str() {
                "read" => 0,
                "effect" => 1,
                "write" => 2,
                "compute" => 3,
                _ => 0,
            };
            (rank, *fingerprint)
        }
        ProgramStep::Fallback { steps } => {
            let mut rank = 0usize;
            let mut fingerprint = false;
            for step in steps {
                let (r, f) = program_step_effect(step);
                if r > rank {
                    rank = r;
                }
                fingerprint |= f;
            }
            (rank, fingerprint)
        }
        ProgramStep::Optional { step } | ProgramStep::Retry { step, .. } => {
            program_step_effect(step)
        }
    }
}

fn cap_value_canonical(value: &CapValue) -> String {
    match value {
        CapValue::Keyword(keyword) => format!(":{}", keyword),
        CapValue::Text(text) => format!(
            "\"{}\"",
            text.replace('\\', "\\\\")
                .replace('"', "\\\"")
                .replace('\n', "\\n")
        ),
        CapValue::Int(int) => int.to_string(),
        CapValue::Real(real) => {
            if *real == 0.0 {
                "0".to_string()
            } else if real.fract() == 0.0 && real.abs() < 1e15 {
                format!("{}", *real as i64)
            } else {
                format!("{}", real)
            }
        }
        CapValue::Atom(atom) => atom.clone(),
        CapValue::List(items) => format!(
            "({})",
            items
                .iter()
                .map(cap_value_canonical)
                .collect::<Vec<_>>()
                .join(" ")
        ),
    }
}

fn program_arg_canonical(arg: &ProgramArg) -> String {
    match arg {
        ProgramArg::Result(name) => format!("${}", name),
        ProgramArg::Literal(value) => cap_value_canonical(value),
    }
}

fn condition_canonical(condition: &Condition) -> String {
    match condition {
        Condition::Time { from, to } => format!(
            "(time \"{}\" \"{}\")",
            condition_minutes_text(*from),
            condition_minutes_text(*to)
        ),
        Condition::Days { days } => format!(
            "(days{})",
            days.iter()
                .map(|day| format!(" :{}", weekday_name(*day)))
                .collect::<String>()
        ),
        Condition::Date { date } => format!("(date \"{}\")", date),
        Condition::Place { place } => format!("(place :{})", place),
        Condition::Setting { app, setting, on } => format!(
            "(setting \"{}\" \"{}\" :{})",
            app,
            setting,
            if *on { "on" } else { "off" }
        ),
    }
}

fn schedule_canonical(schedule: &Schedule) -> String {
    match schedule {
        Schedule::Daily { at } => format!("(day \"{}\")", condition_minutes_text(*at)),
        Schedule::Weekday { at } => format!("(weekday \"{}\")", condition_minutes_text(*at)),
        Schedule::Interval { ms } => {
            if ms % 3_600_000 == 0 {
                format!("(hours {})", ms / 3_600_000)
            } else if ms % 60_000 == 0 {
                format!("(minutes {})", ms / 60_000)
            } else {
                format!("(ms {})", ms)
            }
        }
        Schedule::Once { at } => format!("(at {})", at),
    }
}

impl ProgramDef {
    /// Canonical one-line IR spelling shared with the Perl golden renderer.
    pub fn to_canonical(&self) -> String {
        let mut out = format!("(program {}", self.name);
        out.push_str(&format!(" (effect :{})", self.effect));
        out.push_str(&format!(" (fingerprint {})", if self.fingerprint { 1 } else { 0 }));
        out.push_str(" (steps");
        for step in &self.steps {
            out.push(' ');
            out.push_str(&self.step_canonical(step));
        }
        out.push(')');
        if let Some(conditions) = &self.when {
            out.push_str(" (when");
            for condition in conditions {
                out.push(' ');
                out.push_str(&condition_canonical(condition));
            }
            out.push(')');
        }
        if let Some(schedule) = &self.schedule {
            out.push_str(" (every ");
            out.push_str(&schedule_canonical(schedule));
            out.push(')');
        }
        out.push(')');
        out
    }

    fn step_canonical(&self, step: &ProgramStep) -> String {
        match step {
            ProgramStep::Call { capability, args, bind, .. } => {
                let mut call = format!(
                    "(call \"{}\"",
                    capability.replace('\\', "\\\\").replace('"', "\\\"")
                );
                for (slot, arg) in args {
                    call.push_str(&format!(" ({} {})", slot, program_arg_canonical(arg)));
                }
                call.push(')');
                match bind {
                    Some(name) => format!("(let {} {})", name, call),
                    None => call,
                }
            }
            ProgramStep::Fallback { steps } => format!(
                "(fallback {})",
                steps
                    .iter()
                    .map(|step| self.step_canonical(step))
                    .collect::<Vec<_>>()
                    .join(" ")
            ),
            ProgramStep::Optional { step } => {
                format!("(optional {})", self.step_canonical(step))
            }
            ProgramStep::Retry { attempts, step } => {
                format!("(retry {} {})", attempts, self.step_canonical(step))
            }
        }
    }
}

/// Compile one `(program …)` form against the capabilities compiled from the
/// same source (mirrors `_cap_lang_compile_program` in CapabilityLang.pm).
pub fn compile_program_form(
    form: &Sexpr,
    caps: &BTreeMap<String, &CapabilityDef>,
) -> Result<ProgramDef, JawncodeError> {
    let bad = |msg: String| JawncodeError::BadCapability(msg);
    let Sexpr::List(items) = form else {
        return Err(bad("bad_program_name".into()));
    };
    let raw_name = match items.get(1) {
        Some(Sexpr::Atom(atom)) => atom.clone(),
        _ => return Err(bad("bad_program_name".into())),
    };
    if !valid_program_name(&raw_name) {
        return Err(bad(format!("bad_program_name:{}", raw_name)));
    }
    let name = raw_name.replace('-', "_");
    let mut steps: Vec<ProgramStep> = Vec::new();
    let mut bound: BTreeSet<String> = BTreeSet::new();
    let mut when: Option<Vec<Condition>> = None;
    let mut schedule: Option<Schedule> = None;
    for item in &items[2..] {
        let Sexpr::List(parts) = item else {
            return Err(bad("unknown_program_step".into()));
        };
        let head = match parts.first() {
            Some(Sexpr::Atom(atom)) => atom.as_str(),
            _ => return Err(bad("unknown_program_step".into())),
        };
        match head {
            "when" => {
                if when.is_some() {
                    return Err(bad("duplicate_when".into()));
                }
                let args = &parts[1..];
                if args.is_empty() {
                    return Err(bad("empty_when".into()));
                }
                let mut conditions = Vec::new();
                for condition in args {
                    conditions.push(compile_condition(condition)?);
                }
                if !conditions.is_empty() {
                    when = Some(conditions);
                }
            }
            "every" => {
                if schedule.is_some() {
                    return Err(bad("duplicate_schedule".into()));
                }
                let args = &parts[1..];
                if args.len() != 1 {
                    return Err(bad("every_needs_schedule".into()));
                }
                schedule = Some(compile_schedule(&args[0])?);
            }
            "let" => {
                let args = &parts[1..];
                let result_name = match args.first() {
                    Some(Sexpr::Atom(atom)) => atom.clone(),
                    _ => String::new(),
                };
                if !valid_result_name(&result_name) {
                    return Err(bad(format!("bad_result_name:{}", result_name)));
                }
                let body = args
                    .get(1)
                    .ok_or_else(|| bad("unknown_program_step".to_string()))?;
                match body.head_symbol() {
                    Some("call") => {
                        let mut step = compile_program_call(body, caps, &bound)?;
                        if let ProgramStep::Call { bind, .. } = &mut step {
                            *bind = Some(result_name.clone());
                        }
                        steps.push(step);
                    }
                    Some("fallback") | Some("optional") | Some("retry") => {
                        return Err(bad("nested_wrapper".into()));
                    }
                    Some(other) => {
                        return Err(bad(format!("unknown_program_step:{}", other)));
                    }
                    None => return Err(bad("unknown_program_step".into())),
                }
                bound.insert(result_name);
            }
            "fallback" => {
                let branches = &parts[1..];
                if branches.len() != 2 {
                    return Err(bad("fallback_needs_two".into()));
                }
                let mut inner = Vec::new();
                for branch in branches {
                    inner.push(compile_program_branch(branch, caps, &bound)?);
                }
                steps.push(ProgramStep::Fallback { steps: inner });
            }
            "optional" | "retry" => {
                let args = &parts[1..];
                let (attempts, body) = if head == "retry" {
                    let count = match args.first() {
                        Some(Sexpr::Atom(atom)) => {
                            atom.parse::<i64>().ok().filter(|n| (1..=5).contains(n)).map(|n| n as u32)
                        }
                        _ => None,
                    };
                    let attempts = count.ok_or_else(|| bad("bad_retry_count".to_string()))?;
                    let body = args
                        .get(1)
                        .ok_or_else(|| bad("unknown_program_step".to_string()))?;
                    (Some(attempts), body)
                } else {
                    let body = args
                        .first()
                        .ok_or_else(|| bad("unknown_program_step".to_string()))?;
                    (None, body)
                };
                let inner = compile_program_branch(body, caps, &bound)?;
                if let Some(attempts) = attempts {
                    steps.push(ProgramStep::Retry {
                        attempts,
                        step: Box::new(inner),
                    });
                } else {
                    steps.push(ProgramStep::Optional {
                        step: Box::new(inner),
                    });
                }
            }
            "call" => steps.push(compile_program_call(item, caps, &bound)?),
            other => return Err(bad(format!("unknown_program_step:{}", other))),
        }
    }
    if steps.is_empty() {
        return Err(bad("no_steps".into()));
    }
    let mut rank = 0usize;
    let mut fingerprint = false;
    for step in &steps {
        let (r, f) = program_step_effect(step);
        if r > rank {
            rank = r;
        }
        fingerprint |= f;
    }
    const EFFECT_ORDER: [&str; 4] = ["read", "effect", "write", "compute"];
    Ok(ProgramDef {
        name,
        steps,
        effect: EFFECT_ORDER[rank].to_string(),
        fingerprint,
        source: "jawncode".to_string(),
        when,
        schedule,
    })
}

/// Compile one source into its capabilities and programs in source order.
/// A program may call a capability declared later in the same source (the
/// capabilities are compiled first, as Perl does).
pub fn compile_source(text: &str) -> Result<CompiledSource, JawncodeError> {
    let forms = parse_program(text)?;
    let (rest, macros) = collect_macros(forms)?;
    let mut capabilities: Vec<CapabilityDef> = Vec::new();
    let mut program_forms: Vec<Sexpr> = Vec::new();
    for form in &rest {
        let expanded = expand_macros(form, &macros)?;
        match expanded.head_symbol() {
            Some("define-capability") => capabilities.push(compile_capability(&expanded)?),
            Some("program") => program_forms.push(expanded),
            _ => {}
        }
    }
    let by_name: BTreeMap<String, &CapabilityDef> = capabilities
        .iter()
        .map(|cap| (cap.name.clone(), cap))
        .collect();
    let mut programs = Vec::new();
    let mut seen: BTreeSet<String> = BTreeSet::new();
    for form in &program_forms {
        let program = compile_program_form(form, &by_name)?;
        if !seen.insert(program.name.clone()) {
            return Err(JawncodeError::BadCapability(format!(
                "duplicate_program:{}",
                program.name
            )));
        }
        programs.push(program);
    }
    Ok(CompiledSource { capabilities, programs })
}

/// Compile one source and return only its programs.
pub fn compile_programs(text: &str) -> Result<Vec<ProgramDef>, JawncodeError> {
    Ok(compile_source(text)?.programs)
}

/// One app-setting value as the caller reports it. `Text` keeps the
/// Perl truthiness rule (see `setting_on`): empty/`"0"` and the
/// `0|no|off|false|disabled` spellings read off, anything else on.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum SettingValue {
    /// Already a boolean.
    Bool(bool),
    /// A raw reported string, read with the Perl rule.
    Text(String),
}

fn setting_value_on(value: &SettingValue) -> bool {
    match value {
        SettingValue::Bool(on) => *on,
        SettingValue::Text(text) => {
            if text.is_empty() || text == "0" {
                return false;
            }
            !matches!(
                text.to_ascii_lowercase().as_str(),
                "0" | "no" | "off" | "false" | "disabled"
            )
        }
    }
}

/// Caller-supplied VM context: every function here is pure and reads
/// only this (mirrors the Perl VM's context hash). Times are epoch
/// milliseconds; `minute` (0..1440), `weekday` (Sunday = 0) and `date`
/// override the UTC reading of `now_ms`, which is how a caller applies
/// the house zone; `schedule_offset_secs` (local minus UTC) makes a
/// daily/weekday `at` a local wall time.
#[derive(Debug, Clone, Default, PartialEq)]
pub struct VmContext {
    /// Current instant, epoch ms. Without it the clock-derived
    /// conditions (time/days/date) are false.
    pub now_ms: Option<i64>,
    /// Minute of day override (ignored unless < 1440).
    pub minute: Option<u32>,
    /// Weekday override, Sunday = 0.
    pub weekday: Option<u32>,
    /// Date override, `YYYY-MM-DD`.
    pub date: Option<String>,
    /// Caller's current place (`home`/`away`), compared lower-cased.
    pub place: Option<String>,
    /// App settings by `"app/setting"` key.
    pub app_state: BTreeMap<String, SettingValue>,
    /// When this record last ran, epoch ms (due check).
    pub last_run_ms: Option<i64>,
    /// Seconds local minus UTC for daily/weekday schedules.
    pub schedule_offset_secs: i64,
}

struct VmClock {
    minute: Option<u32>,
    weekday: Option<u32>,
    date: Option<String>,
}

fn vm_clock(ctx: &VmContext) -> VmClock {
    let Some(now) = ctx.now_ms else {
        // Perl: no `now`, no clock at all (overrides do not apply).
        return VmClock { minute: None, weekday: None, date: None };
    };
    let sec = now / 1000;
    let minute = match ctx.minute {
        Some(m) if m < 1440 => Some(m),
        _ => Some((sec.rem_euclid(86_400) / 60) as u32),
    };
    let day = sec.div_euclid(86_400);
    let weekday = ctx.weekday.or(Some((day.rem_euclid(7) + 4) as u32 % 7));
    let date = ctx.date.clone().or_else(|| {
        let (y, m, d) = civil_from_days(day);
        Some(if y >= 0 {
            format!("{y:04}-{m:02}-{d:02}")
        } else {
            format!("-{:04}-{m:02}-{d:02}", -y)
        })
    });
    VmClock { minute, weekday, date }
}

fn vm_setting_on(ctx: &VmContext, app: &str, setting: &str) -> bool {
    if app.is_empty() || setting.is_empty() {
        return false;
    }
    match ctx.app_state.get(&format!("{}/{}", app, setting)) {
        Some(value) => setting_value_on(value),
        None => false,
    }
}

fn vm_condition_one(condition: &Condition, ctx: &VmContext, clock: &VmClock) -> bool {
    match condition {
        Condition::Time { from, to } => {
            let Some(m) = clock.minute else { return false };
            if from <= to {
                m >= *from && m < *to
            } else {
                m >= *from || m < *to
            }
        }
        Condition::Days { days } => match clock.weekday {
            Some(wd) => days.iter().any(|d| *d as u32 == wd),
            None => false,
        },
        Condition::Date { date } => match &clock.date {
            Some(today) => today == date,
            None => false,
        },
        Condition::Place { place } => match &ctx.place {
            Some(p) => p.to_ascii_lowercase() == *place,
            None => false,
        },
        Condition::Setting { app, setting, on } => {
            vm_setting_on(ctx, app, setting) == *on
        }
    }
}

/// True when every `when` condition holds. An absent `when` is
/// unconditional; an empty one holds vacuously (the compiler refuses
/// to produce it, but a hand-built record is not fatal — mirroring
/// `jawncode_vm_condition_ok`).
pub fn vm_condition_ok(when: Option<&[Condition]>, ctx: &VmContext) -> bool {
    let Some(conditions) = when else { return true };
    let clock = vm_clock(ctx);
    conditions.iter().all(|c| vm_condition_one(c, ctx, &clock))
}

fn vm_weekday_of_day(day: i64) -> u32 {
    (day.rem_euclid(7) + 4) as u32 % 7
}

/// The next instant strictly after `now` (epoch ms), or None for a
/// completed one-off / unknown shape. An interval is anchored at the
/// Unix epoch, so it is stateless. Mirrors `jawncode_vm_schedule_next`.
pub fn schedule_next(schedule: &Schedule, now_ms: i64, ctx: &VmContext) -> Option<i64> {
    let off = ctx.schedule_offset_secs;
    match schedule {
        Schedule::Daily { at } | Schedule::Weekday { at } => {
            if *at >= 1440 {
                return None;
            }
            let is_weekday = matches!(schedule, Schedule::Weekday { .. });
            let today = (now_ms / 1000 + off) / 86_400;
            let span: i64 = if is_weekday { 7 } else { 1 };
            for i in 0..=span {
                let day = today + i;
                if is_weekday {
                    let wd = vm_weekday_of_day(day);
                    if wd == 0 || wd == 6 {
                        continue;
                    }
                }
                let cand = (day * 86_400 + *at as i64 * 60 - off) * 1000;
                if cand > now_ms {
                    return Some(cand);
                }
            }
            None
        }
        Schedule::Interval { ms } => {
            if *ms <= 0 {
                return None;
            }
            Some((now_ms / ms + 1) * ms)
        }
        Schedule::Once { at } => {
            if *at > now_ms { Some(*at) } else { None }
        }
    }
}

/// The occurrence due now: today's time once it has passed. A weekday
/// schedule has no occurrence on a weekend. Mirrors `_vm_latest`.
fn latest_occurrence(schedule: &Schedule, now_ms: i64, ctx: &VmContext) -> Option<i64> {
    let off = ctx.schedule_offset_secs;
    match schedule {
        Schedule::Daily { at } | Schedule::Weekday { at } => {
            if *at >= 1440 {
                return None;
            }
            let today = (now_ms / 1000 + off) / 86_400;
            if matches!(schedule, Schedule::Weekday { .. }) {
                let wd = vm_weekday_of_day(today);
                if wd == 0 || wd == 6 {
                    return None;
                }
            }
            let cand = (today * 86_400 + *at as i64 * 60 - off) * 1000;
            if cand <= now_ms { Some(cand) } else { None }
        }
        Schedule::Interval { ms } => {
            if *ms <= 0 {
                return None;
            }
            Some((now_ms / ms) * ms)
        }
        Schedule::Once { at } => {
            if *at <= now_ms { Some(*at) } else { None }
        }
    }
}

/// Due: the condition holds, the capability has a schedule, its current
/// occurrence has arrived, and that occurrence has not already run.
/// Mirrors `jawncode_vm_due`.
pub fn vm_due(def: &CapabilityDef, ctx: &VmContext) -> bool {
    let Some(schedule) = &def.schedule else { return false };
    if !vm_condition_ok(def.when.as_deref(), ctx) {
        return false;
    }
    let Some(now) = ctx.now_ms else { return false };
    let Some(latest) = latest_occurrence(schedule, now, ctx) else { return false };
    if let Some(last) = ctx.last_run_ms {
        if last >= latest {
            return false;
        }
    }
    true
}

fn schedule_kind_rank(schedule: &Schedule) -> u8 {
    match schedule {
        Schedule::Once { .. } => 0,
        Schedule::Daily { .. } | Schedule::Weekday { .. } => 1,
        Schedule::Interval { .. } => 2,
    }
}

/// The due capability names, newest and most-specific first: latest
/// occurrence descending, then more condition predicates, then schedule
/// kind (once, daily/weekday, interval), then name. Deterministic.
/// Mirrors `jawncode_vm_plan`.
pub fn vm_plan(defs: &[&CapabilityDef], ctx: &VmContext) -> Vec<String> {
    struct Row {
        name: String,
        latest: i64,
        conds: usize,
        rank: u8,
    }
    let mut rows: Vec<Row> = Vec::new();
    for def in defs {
        if def.name.is_empty() || !vm_due(def, ctx) {
            continue;
        }
        let latest = def
            .schedule
            .as_ref()
            .and_then(|s| ctx.now_ms.and_then(|now| latest_occurrence(s, now, ctx)))
            .unwrap_or(0);
        rows.push(Row {
            name: def.name.clone(),
            latest,
            conds: def.when.as_ref().map(|w| w.len()).unwrap_or(0),
            rank: def.schedule.as_ref().map(schedule_kind_rank).unwrap_or(3),
        });
    }
    rows.sort_by(|a, b| {
        b.latest
            .cmp(&a.latest)
            .then_with(|| b.conds.cmp(&a.conds))
            .then_with(|| a.rank.cmp(&b.rank))
            .then_with(|| a.name.cmp(&b.name))
    });
    rows.into_iter().map(|r| r.name).collect()
}

/// Tick cadence setting app name (JawncodeTick.pm `$TICK_APP`).
pub const TICK_SETTING_APP: &str = "__president";

/// `jawncode_tick_enabled`'s reading of the setting value: `1`,
/// `on`, `yes`, `true` or `enabled` (case-insensitive) is on; an
/// absent, empty or other value is off.
pub fn tick_enabled(value: Option<&str>) -> bool {
    let Some(v) = value.filter(|v| !v.is_empty()) else { return false };
    matches!(v.to_ascii_lowercase().as_str(), "1" | "on" | "yes" | "true" | "enabled")
}

/// `jawncode_tick_cadence`: the accepted cadence keywords, else `off`.
pub fn tick_cadence(value: Option<&str>) -> &'static str {
    match value {
        Some("1m") => "1m",
        Some("5m") => "5m",
        Some("15m") => "15m",
        Some("30m") => "30m",
        Some("60m") => "60m",
        _ => "off",
    }
}

/// `jawncode_tick_interval`: the cadence's interval in milliseconds;
/// 0 for `off` or an unknown cadence.
pub fn tick_interval(cadence: &str) -> i64 {
    match cadence {
        "1m" => 60_000,
        "5m" => 5 * 60_000,
        "15m" => 15 * 60_000,
        "30m" => 30 * 60_000,
        "60m" => 60 * 60_000,
        _ => 0,
    }
}

/// `jawncode_tick_next`: the next tick instant in epoch milliseconds.
/// 0 when the tick is off or has never run (a 0 last run counts as
/// never, as in Perl).
pub fn tick_next(enabled: bool, cadence: &str, last_run_ms: Option<i64>) -> i64 {
    if !enabled {
        return 0;
    }
    let interval = tick_interval(cadence);
    if interval == 0 {
        return 0;
    }
    match last_run_ms.filter(|last| *last != 0) {
        Some(last) => last + interval,
        None => 0,
    }
}

/// `jawncode_tick_due`: true when the tick is enabled, the cadence is
/// on, and either it has never run or `now_ms` has reached the last
/// run plus the interval.
pub fn tick_due(enabled: bool, cadence: &str, last_run_ms: Option<i64>, now_ms: i64) -> bool {
    if !enabled {
        return false;
    }
    let interval = tick_interval(cadence);
    if interval == 0 {
        return false;
    }
    match last_run_ms.filter(|last| *last != 0) {
        None => true,
        Some(last) => now_ms >= last + interval,
    }
}

/// The closed step vocabulary the VM executes.
#[derive(Debug, Clone, PartialEq)]
pub enum Step {
    /// A compiled capability call (app or tool).
    Call(Does),
    /// Run steps in order; the last value wins.
    Seq(Vec<Step>),
    /// Run only when the condition holds.
    When {
        /// Fact condition (kept as a form for the VM).
        cond: Sexpr,
        /// Step to run when true.
        then: Box<Step>,
    },
    /// Run, swallowing failure into Null.
    Optional(Box<Step>),
    /// Run primary; on failure run the fallback.
    Fallback(Box<Step>, Box<Step>),
    /// Retry up to `times` total attempts.
    Retry {
        /// Total attempts (≥1).
        times: u32,
        /// Step to attempt.
        step: Box<Step>,
    },
}

/// Compile a step form: seq/when/optional/fallback/retry wrap a
/// `does`-shaped call (macro-expanded calls included).
pub fn compile_step(form: &Sexpr, macros: &BTreeMap<String, MacroDef>) -> Result<Step, JawncodeError> {
    let expanded = expand_macros(form, macros)?;
    compile_expanded_step(&expanded)
}

fn compile_expanded_step(form: &Sexpr) -> Result<Step, JawncodeError> {
    let bad = |msg: &str| JawncodeError::BadCapability(msg.to_string());
    let Sexpr::List(items) = form else {
        return Err(bad("step must be a list"));
    };
    match form.head_symbol() {
        Some("seq") => {
            let mut steps = Vec::new();
            for item in &items[1..] {
                steps.push(compile_expanded_step(item)?);
            }
            Ok(Step::Seq(steps))
        }
        Some("when") => {
            if items.len() != 3 {
                return Err(bad("when takes a condition and one step"));
            }
            Ok(Step::When {
                cond: items[1].clone(),
                then: Box::new(compile_expanded_step(&items[2])?),
            })
        }
        Some("optional") => {
            if items.len() != 2 {
                return Err(bad("optional takes one step"));
            }
            Ok(Step::Optional(Box::new(compile_expanded_step(&items[1])?)))
        }
        Some("fallback") => {
            if items.len() != 3 {
                return Err(bad("fallback takes two steps"));
            }
            Ok(Step::Fallback(
                Box::new(compile_expanded_step(&items[1])?),
                Box::new(compile_expanded_step(&items[2])?),
            ))
        }
        Some("retry") => {
            if items.len() != 3 {
                return Err(bad("retry takes a count and one step"));
            }
            let times = match &items[1] {
                Sexpr::Atom(atom) => atom
                    .parse::<u32>()
                    .map_err(|_| bad("retry count must be a positive integer"))?,
                _ => return Err(bad("retry count must be a positive integer")),
            };
            if times == 0 {
                return Err(bad("retry count must be at least 1"));
            }
            Ok(Step::Retry {
                times,
                step: Box::new(compile_expanded_step(&items[2])?),
            })
        }
        Some("app") | Some("tool") => {
            // Reuse the does compiler(){app/tool …} by wrapping.
            let wrapped = Sexpr::List(vec![
                Sexpr::Atom("does".to_string()),
                form.clone(),
            ]);
            Ok(Step::Call(compile_does(&wrapped)?))
        }
        other => Err(bad(&format!("unknown step head {:?}", other))),
    }
}

/// The host boundary: the only way a step reaches the house.
pub trait CapabilityHost {
    /// Run an app action with resolved arguments.
    fn app(
        &mut self,
        app: &str,
        action: &str,
        args: &[(String, CapValue)],
    ) -> Result<CapValue, JawncodeError>;
    /// Run a guide/coding tool with resolved arguments.
    fn tool(
        &mut self,
        name: &str,
        args: &[(String, CapValue)],
    ) -> Result<CapValue, JawncodeError>;
}

/// The closed primitive gate: only listed (app, action) pairs and tool
/// names may run. Anything else is JC_NOT_ALLOWED before the host sees it.
#[derive(Debug, Clone, Default)]
pub struct AllowList {
    apps: BTreeSet<(String, String)>,
    tools: BTreeSet<String>,
}

impl AllowList {
    /// An empty (deny-all) allow-list.
    pub fn new() -> Self {
        AllowList::default()
    }

    /// Allow one app action.
    pub fn allow_app(&mut self, app: &str, action: &str) {
        self.apps.insert((app.to_string(), action.to_string()));
    }

    /// Allow one tool.
    pub fn allow_tool(&mut self, name: &str) {
        self.tools.insert(name.to_string());
    }

    /// Whether an (app, action) pair may run.
    pub fn allows_app(&self, app: &str, action: &str) -> bool {
        self.apps.contains(&(app.to_string(), action.to_string()))
    }

    /// Whether a tool may run.
    pub fn allows_tool(&self, name: &str) -> bool {
        self.tools.contains(name)
    }
}

/// Evaluate a condition form over a fact map. Atoms name facts;
/// `(and …)`/`(or …)`/`(not x)` combine; `(eq|ne|lt|le|gt|ge a b)`
/// compare; any other list head is a bad condition. Missing facts are
/// false, never an error (schedules poll facts that may not exist yet).
pub fn eval_condition(
    form: &Sexpr,
    facts: &BTreeMap<String, CapValue>,
) -> Result<bool, JawncodeError> {
    match form {
        Sexpr::Atom(name) => Ok(facts.get(name).map(|v| v.truthy()).unwrap_or(false)),
        Sexpr::List(items) => {
            let head = match items.first() {
                Some(Sexpr::Atom(atom)) => atom.as_str(),
                _ => return Err(JawncodeError::BadCondition("condition needs a head".into())),
            };
            match head {
                "and" => {
                    for item in &items[1..] {
                        if !eval_condition(item, facts)? {
                            return Ok(false);
                        }
                    }
                    Ok(true)
                }
                "or" => {
                    for item in &items[1..] {
                        if eval_condition(item, facts)? {
                            return Ok(true);
                        }
                    }
                    Ok(false)
                }
                "not" => {
                    if items.len() != 2 {
                        return Err(JawncodeError::BadCondition("not takes one operand".into()));
                    }
                    Ok(!eval_condition(&items[1], facts)?)
                }
                "eq" | "ne" | "lt" | "le" | "gt" | "ge" => {
                    if items.len() != 3 {
                        return Err(JawncodeError::BadCondition(format!(
                            "{} takes two operands",
                            head
                        )));
                    }
                    let a = condition_value(&items[1], facts)?;
                    let b = condition_value(&items[2], facts)?;
                    let ordering = a.cmp_value(&b);
                    Ok(match head {
                        "eq" => a == b,
                        "ne" => a != b,
                        "lt" => ordering == Some(std::cmp::Ordering::Less),
                        "le" => matches!(
                            ordering,
                            Some(std::cmp::Ordering::Less | std::cmp::Ordering::Equal)
                        ),
                        "gt" => ordering == Some(std::cmp::Ordering::Greater),
                        _ => matches!(
                            ordering,
                            Some(std::cmp::Ordering::Greater | std::cmp::Ordering::Equal)
                        ),
                    })
                }
                _ => Err(JawncodeError::BadCondition(format!(
                    "unknown condition head {}",
                    head
                ))),
            }
        }
        _ => Err(JawncodeError::BadCondition(
            "condition must be a fact name or a list form".to_string(),
        )),
    }
}

fn condition_value(
    form: &Sexpr,
    facts: &BTreeMap<String, CapValue>,
) -> Result<CapValue, JawncodeError> {
    match form {
        Sexpr::Atom(name) => {
            if let Ok(int) = name.parse::<i64>() {
                Ok(CapValue::Int(int))
            } else if let Ok(real) = name.parse::<f64>() {
                Ok(CapValue::Real(real))
            } else {
                Ok(facts
                    .get(name)
                    .cloned()
                    .unwrap_or(CapValue::Atom("nil".to_string())))
            }
        }
        Sexpr::Str(text) => Ok(CapValue::Text(text.clone())),
        Sexpr::Keyword(k) => Ok(CapValue::Keyword(k.clone())),
        Sexpr::Var(name) => Ok(facts
            .get(name)
            .cloned()
            .ok_or_else(|| JawncodeError::MissingSlot(name.clone()))?),
        other => Err(JawncodeError::BadCondition(format!(
            "bad condition operand {}",
            other.to_canonical()
        ))),
    }
}

/// The closed VM: executes [`Step`]s and capability `does` calls through
/// a host, gated by an [`AllowList`].
pub struct Vm<H: CapabilityHost> {
    host: H,
    allow: AllowList,
}

impl<H: CapabilityHost> Vm<H> {
    /// A VM over `host` gated by `allow`.
    pub fn new(host: H, allow: AllowList) -> Self {
        Vm { host, allow }
    }

    /// The host (for test inspection / metrics reads).
    pub fn host(&self) -> &H {
        &self.host
    }

    fn resolve(arg: &ArgExpr, slots: &BTreeMap<String, CapValue>) -> Result<CapValue, JawncodeError> {
        match arg {
            ArgExpr::Var(name) => slots
                .get(name)
                .cloned()
                .ok_or_else(|| JawncodeError::MissingSlot(name.clone())),
            ArgExpr::Literal(value) => Ok(value.clone()),
        }
    }

    /// Run one compiled `does` call with slot values.
    pub fn run_does(
        &mut self,
        does: &Does,
        slots: &BTreeMap<String, CapValue>,
    ) -> Result<CapValue, JawncodeError> {
        let mut resolved: Vec<(String, CapValue)> = Vec::new();
        let (args, is_app) = match does {
            Does::App { app, action, args } => {
                if !self.allow.allows_app(app, action) {
                    return Err(JawncodeError::NotAllowed(format!("app {}.{}", app, action)));
                }
                (args, Some((app.clone(), action.clone())))
            }
            Does::Tool { name, args } => {
                if !self.allow.allows_tool(name) {
                    return Err(JawncodeError::NotAllowed(format!("tool {}", name)));
                }
                (args, None)
            }
            Does::None => {
                return Err(JawncodeError::BadCapability(
                    "atomic capability has no does body to run".to_string(),
                ))
            }
        };
        for (name, arg) in args {
            resolved.push((name.clone(), Self::resolve(arg, slots)?));
        }
        match (does, is_app) {
            (Does::App { app, action, .. }, _) => self.host.app(app, action, &resolved),
            (Does::Tool { name, .. }, _) => self.host.tool(name, &resolved),
            (Does::None, _) => unreachable!("Does::None refused above"),
        }
    }

    /// Run a compiled capability end to end.
    pub fn run_capability(
        &mut self,
        def: &CapabilityDef,
        slots: &BTreeMap<String, CapValue>,
    ) -> Result<CapValue, JawncodeError> {
        self.run_does(&def.does, slots)
    }

    /// Execute a step tree. `when` conditions read `facts`; slot
    /// references in calls read `slots`.
    pub fn run_step(
        &mut self,
        step: &Step,
        facts: &BTreeMap<String, CapValue>,
        slots: &BTreeMap<String, CapValue>,
    ) -> Result<CapValue, JawncodeError> {
        match step {
            Step::Call(does) => self.run_does(does, slots),
            Step::Seq(steps) => {
                let mut last = CapValue::Atom("nil".to_string());
                for step in steps {
                    last = self.run_step(step, facts, slots)?;
                }
                Ok(last)
            }
            Step::When { cond, then } => {
                if eval_condition(cond, facts)? {
                    self.run_step(then, facts, slots)
                } else {
                    Ok(CapValue::Atom("nil".to_string()))
                }
            }
            Step::Optional(inner) => match self.run_step(inner, facts, slots) {
                Ok(value) => Ok(value),
                Err(_) => Ok(CapValue::Atom("nil".to_string())),
            },
            Step::Fallback(primary, fallback) => {
                match self.run_step(primary, facts, slots) {
                    Ok(value) => Ok(value),
                    Err(_) => self.run_step(fallback, facts, slots),
                }
            }
            Step::Retry { times, step } => {
                let mut last_err: Option<JawncodeError> = None;
                for _ in 0..*times {
                    match self.run_step(step, facts, slots) {
                        Ok(value) => return Ok(value),
                        Err(error) => last_err = Some(error),
                    }
                }
                Err(last_err.unwrap_or_else(|| JawncodeError::Host("retry exhausted".into())))
            }
        }
    }

    /// Run one compiled [`ProgramDef`] against `caps` (the capabilities it was
    /// compiled with). The program's structured `when` is checked against
    /// `ctx` first; a failed condition returns `Atom("nil")` without calling
    /// the host. Each step goes through the same closed [`AllowList`] gate as
    /// [`Vm::run_step`]: a `ProgramStep::Call` resolves its literal/`$result`
    /// arguments, runs the capability's `does` through `run_does`, and binds
    /// its value when it is a top-level `let`; `fallback`/`optional`/`retry`
    /// wrap plain calls.
    pub fn run_program(
        &mut self,
        program: &ProgramDef,
        caps: &BTreeMap<String, &CapabilityDef>,
        ctx: &VmContext,
    ) -> Result<CapValue, JawncodeError> {
        if !vm_condition_ok(program.when.as_deref(), ctx) {
            return Ok(CapValue::Atom("nil".to_string()));
        }
        let mut bound: BTreeMap<String, CapValue> = BTreeMap::new();
        self.run_program_steps(&program.steps, caps, &mut bound)
    }

    fn run_program_steps(
        &mut self,
        steps: &[ProgramStep],
        caps: &BTreeMap<String, &CapabilityDef>,
        bound: &mut BTreeMap<String, CapValue>,
    ) -> Result<CapValue, JawncodeError> {
        let mut last = CapValue::Atom("nil".to_string());
        for step in steps {
            last = self.run_program_step(step, caps, bound)?;
        }
        Ok(last)
    }

    fn run_program_step(
        &mut self,
        step: &ProgramStep,
        caps: &BTreeMap<String, &CapabilityDef>,
        bound: &mut BTreeMap<String, CapValue>,
    ) -> Result<CapValue, JawncodeError> {
        match step {
            ProgramStep::Call { capability, args, bind, .. } => {
                let cap = caps.get(capability).ok_or_else(|| {
                    JawncodeError::BadCapability(format!("unknown_capability:{}", capability))
                })?;
                let mut slots: BTreeMap<String, CapValue> = BTreeMap::new();
                for (slot, arg) in args {
                    let value = match arg {
                        ProgramArg::Literal(value) => value.clone(),
                        ProgramArg::Result(name) => bound.get(name).cloned().ok_or_else(|| {
                            JawncodeError::MissingSlot(name.clone())
                        })?,
                    };
                    slots.insert(slot.clone(), value);
                }
                let value = self.run_does(&cap.does, &slots)?;
                if let Some(name) = bind {
                    bound.insert(name.clone(), value.clone());
                }
                Ok(value)
            }
            ProgramStep::Fallback { steps } => {
                let mut last_err: Option<JawncodeError> = None;
                for branch in steps {
                    match self.run_program_step(branch, caps, bound) {
                        Ok(value) => return Ok(value),
                        Err(error) => last_err = Some(error),
                    }
                }
                Err(last_err
                    .unwrap_or_else(|| JawncodeError::Host("fallback had no branch".into())))
            }
            ProgramStep::Optional { step } => match self.run_program_step(step, caps, bound) {
                Ok(value) => Ok(value),
                Err(_) => Ok(CapValue::Atom("nil".to_string())),
            },
            ProgramStep::Retry { attempts, step } => {
                let mut last_err: Option<JawncodeError> = None;
                for _ in 0..*attempts {
                    match self.run_program_step(step, caps, bound) {
                        Ok(value) => return Ok(value),
                        Err(error) => last_err = Some(error),
                    }
                }
                Err(last_err.unwrap_or_else(|| JawncodeError::Host("retry exhausted".into())))
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    const SAMPLE: &str = r#"
; a comment line
(define-capability (email_count)
  (words "count the threads in one mail folder")
  (desc "count the threads in one mail folder")
  (effect :read)
  (group :comms)
  (route "/manager/mail/email/list")
  (method "get")
  (surfaces :voice :guide :associate :script)
  (returns "the count, spoken")
  (answers "can you count the threads in one mail folder?")
  (cost :fast)
  (scope :local)
  (speech builtin)
  (slots
    (folder string "inbox, starred, drafts, sent, outbox, archive, trash or contacts" required "which folder")
  )
  (does (app "email" "count" (folder $folder)))
)
"#;

    #[test]
    fn crate_id_and_version_are_set() {
        assert_eq!(CRATE_NAME, "jawnql-jawncode");
        assert!(!VERSION.is_empty());
        assert_eq!(jawnql_types::CRATE_NAME, "jawnql-types");
    }

    #[test]
    fn reader_handles_comments_strings_keywords_vars_and_quasiquote() {
        let forms = parse_program(
            "; lead comment\n(a \"x \\\"y\\\"\" :read $slot 42 -3 `(t ,arg)) ; trailing",
        )
        .unwrap();
        assert_eq!(forms.len(), 1);
        assert_eq!(
            forms[0].to_canonical(),
            "(a \"x \\\"y\\\"\" :read $slot 42 -3 `(t ,arg))"
        );
        assert!(parse_program("(unterminated").is_err());
        assert!(parse_program("\"unterminated").is_err());
        assert_eq!(parse_program("").unwrap().len(), 0);
    }

    #[test]
    fn real_macros_file_parses_and_expands() {
        let source = include_str!("../../../../perl/gb/macros.jawncode");
        let forms = parse_program(source).unwrap();
        let (rest, macros) = collect_macros(forms).unwrap();
        assert!(rest.is_empty(), "the macros file is all definitions");
        for expected in ["nudge-volume", "set-volume", "mute-here", "find-things", "open-window"] {
            assert!(macros.contains_key(expected), "macro {expected} collected");
        }
        assert_eq!(macros["nudge-volume"].params, vec!["by".to_string()]);
        assert!(macros["nudge-volume"].description.contains("volume"));

        let call = parse_program("(nudge-volume -10)").unwrap();
        let expanded = expand_macros(&call[0], &macros).unwrap();
        assert_eq!(
            expanded.to_canonical(),
            "(app \"sound\" \"set_target\" (delta -10))"
        );
        let call = parse_program("(find-things \"garden\")").unwrap();
        let expanded = expand_macros(&call[0], &macros).unwrap();
        assert_eq!(expanded.to_canonical(), "(tool \"find\" (query \"garden\"))");
    }

    #[test]
    fn duplicate_macro_is_refused_and_macros_compose() {
        let source = "(defmacro (twice x) \"d\" `(inner ,x))\n\
                      (defmacro (inner x) \"d\" `(tool \"t\" (v ,x)))";
        let forms = parse_program(source).unwrap();
        let (_, macros) = collect_macros(forms).unwrap();
        let call = parse_program("(twice \"z\")").unwrap();
        // `twice` expands to (inner "z"), which is itself a macro call.
        let expanded = expand_macros(&call[0], &macros).unwrap();
        assert_eq!(expanded.to_canonical(), "(tool \"t\" (v \"z\"))");

        let dup = parse_program("(defmacro (m) \"d\" `(tool \"t\")) (defmacro (m) \"d\" `(tool \"u\"))")
            .unwrap();
        assert_eq!(
            collect_macros(dup).unwrap_err().code(),
            "JC_DUPLICATE_MACRO"
        );
    }

    #[test]
    fn compile_capability_extracts_the_contract() {
        let defs = compile_program(SAMPLE).unwrap();
        assert_eq!(defs.len(), 1);
        let def = &defs[0];
        assert_eq!(def.name, "email_count");
        assert_eq!(def.effect.as_deref(), Some("read"));
        assert_eq!(def.group.as_deref(), Some("comms"));
        assert_eq!(def.route.as_deref(), Some("/manager/mail/email/list"));
        assert_eq!(def.method.as_deref(), Some("get"));
        assert_eq!(def.surfaces, vec!["voice", "guide", "associate", "script"]);
        assert_eq!(def.cost.as_deref(), Some("fast"));
        assert_eq!(def.scope.as_deref(), Some("local"));
        assert!(!def.requires_confirmation());
        assert_eq!(def.slots.len(), 1);
        assert_eq!(def.slots[0].name, "folder");
        assert_eq!(def.slots[0].slot_type, "string");
        assert!(def.slots[0].required);
        assert_eq!(def.slots[0].required_prose, "which folder");
        match &def.does {
            Does::App { app, action, args } => {
                assert_eq!((app.as_str(), action.as_str()), ("email", "count"));
                assert_eq!(args, &vec![("folder".to_string(), ArgExpr::Var("folder".to_string()))]);
            }
            _ => panic!("expected an app does"),
        }
    }

    #[test]
    fn canonical_ir_is_stable_and_round_trips() {
        let defs = compile_program(SAMPLE).unwrap();
        let canonical = defs[0].to_canonical();
        assert!(canonical.starts_with("(define-capability (email_count)"));
        assert!(canonical.contains("(effect :read)"));
        assert!(canonical.contains("(does (app \"email\" \"count\" (folder $folder)))"));
        // Recompiling the canonical form yields itself.
        let recompiled = compile_program(&canonical).unwrap();
        assert_eq!(recompiled[0].to_canonical(), canonical);
    }

    #[test]
    fn golden_fixture_matches_shared_canonical() {
        // Slice 13 golden parity: the shared corpus the Perl compiler
        // also renders (t/jawnql-jawncode.t). One canonical line per
        // capability, in source order.
        let source = include_str!("../../../../t/fixtures/jawnql-jawncode-golden.jawncode");
        let expected = include_str!("../../../../t/fixtures/jawnql-jawncode-golden.canonical");
        let lines: Vec<&str> = expected.lines().filter(|l| !l.trim().is_empty()).collect();
        let defs = compile_program(source).unwrap();
        assert_eq!(defs.len(), lines.len(), "one compiled capability per golden line");
        for (def, line) in defs.iter().zip(lines.iter()) {
            assert_eq!(def.to_canonical(), *line);
            // The canonical form itself recompiles to itself, including
            // the atomic policy capability with no does body.
            let recompiled = compile_program(&def.to_canonical()).unwrap();
            assert_eq!(recompiled[0].to_canonical(), *line);
        }
        let remote = defs.iter().find(|d| d.name == "remote_control").unwrap();
        assert_eq!(remote.source, "remote_control");
        assert_eq!(remote.function.as_deref(), Some("remote_command_send"));
        assert_eq!(remote.does, Does::None);
        let self_test = defs.iter().find(|d| d.name == "run_self_test").unwrap();
        assert_eq!(self_test.words.len(), 2);
    }

    #[test]
    fn emitted_registry_matches_shared_canonical() {
        // Slice 13 golden parity over the real emitted capability
        // registry: the four checked-in perl/gb/*.jawncode files compile
        // through compile_registry to the same canonical IR that
        // CapabilityLang.pm renders (t/jawnql-jawncode.t), pinned line
        // for line by t/fixtures/jawnql-jawncode-emitted.canonical. The
        // registry rows encode that same IR with one sha256 per file.
        let sources: [&str; 4] = [
            include_str!("../../../../perl/gb/app_actions.jawncode"),
            include_str!("../../../../perl/gb/guide_tools.jawncode"),
            include_str!("../../../../perl/gb/coding_tools.jawncode"),
            include_str!("../../../../perl/gb/capability_policy.jawncode"),
        ];
        let expected = include_str!("../../../../t/fixtures/jawnql-jawncode-emitted.canonical");
        let lines: Vec<&str> = expected.lines().filter(|l| !l.trim().is_empty()).collect();
        let defs = compile_registry(&sources).unwrap();
        assert_eq!(defs.len(), lines.len(), "one canonical line per emitted capability");
        let mut bad = Vec::new();
        for (i, (def, line)) in defs.iter().zip(lines.iter()).enumerate() {
            let got = def.to_canonical();
            if got != *line {
                let pos = got
                    .chars()
                    .zip(line.chars())
                    .position(|(a, b)| a != b)
                    .unwrap_or_else(|| got.chars().count().min(line.chars().count()));
                let window = |s: &str| -> String {
                    s.chars().skip(pos.saturating_sub(40)).take(200).collect()
                };
                bad.push(format!(
                    "line {} ({}): at char {} want {:?} got {:?}",
                    i + 1,
                    def.name,
                    pos,
                    window(line),
                    window(&got)
                ));
                if bad.len() >= 3 {
                    break;
                }
            }
        }
        assert!(bad.is_empty(), "emitted canonical mismatches: {:?}", bad);
        for def in defs.iter().step_by(37) {
            let canonical = def.to_canonical();
            let recompiled = compile_program(&canonical).unwrap();
            assert_eq!(recompiled[0].to_canonical(), canonical, "{} round-trips", def.name);
        }
        let rows = registry_index_rows(&sources).unwrap();
        assert_eq!(rows.len(), defs.len());
        for (row, def) in rows.iter().zip(defs.iter()) {
            assert_eq!(row.name, def.name);
            assert_eq!(row.ir, def.to_canonical(), "{} row IR matches compile", def.name);
            assert_eq!(row.source_hash.len(), 64, "sha256 hex");
        }
        let per_file_hashes: BTreeSet<&str> = rows.iter().map(|r| r.source_hash.as_str()).collect();
        assert_eq!(per_file_hashes.len(), sources.len(), "one source hash per file");
    }

    #[test]
    fn index_fixture_matches_shared_jsonl() {
        // Slice 13 registry rows: each chunk of the shared fixture is
        // compiled alone and encoded with the trimmed chunk as its
        // source text; the JSONL lines must match the fixture exactly.
        let source = include_str!("../../../../t/fixtures/jawnql-jawncode-index.jawncode");
        let expected = include_str!("../../../../t/fixtures/jawnql-jawncode-index.jsonl");
        let lines: Vec<&str> = expected.lines().filter(|l| !l.trim().is_empty()).collect();
        let chunks: Vec<&str> = source.split("\n;; ===\n").collect();
        assert_eq!(chunks.len(), lines.len(), "one chunk per expected row");
        assert_eq!(INDEX_COLLECTION, "jawncode_index");
        assert_eq!(INDEX_SCHEMA_VERSION, 1);
        for (chunk, line) in chunks.iter().zip(lines.iter()) {
            let text = chunk.trim();
            let defs = compile_program(text).unwrap();
            assert_eq!(defs.len(), 1, "each fixture chunk is one capability");
            let row = CapabilityIndexRow::from_definition(&defs[0], text);
            assert_eq!(row.to_json_line(), *line);
            assert_eq!(row.source_hash.len(), 64, "sha256 hex");
            // The typed JDoc carries the same fields/values.
            let doc = row.to_jdoc();
            assert_eq!(doc.get_key("name"), Some(&jawnql_types::Value::Text(row.name.clone())));
            assert_eq!(doc.get_key("app"), Some(&jawnql_types::Value::Text(row.app.clone())));
            assert_eq!(doc.get_key("grp"), Some(&jawnql_types::Value::Text(row.grp.clone())));
            assert_eq!(doc.get_key("ir"), Some(&jawnql_types::Value::Text(row.ir.clone())));
            assert_eq!(
                doc.get_key("source_hash"),
                Some(&jawnql_types::Value::Text(row.source_hash.clone()))
            );
        }
    }

    #[test]
    fn index_row_derivations_match_perl_compact_row() {
        // app comes from the does app-prim only; a tool row's app is
        // empty, an atomic policy row keeps its group, and editing the
        // source text changes the hash (the change-feed signal).
        let app_src = "(define-capability (demo_count) (words \"count\") (desc \"count\") (does (app \"mailbox\" \"count\")))";
        let defs = compile_program(app_src).unwrap();
        let row = CapabilityIndexRow::from_definition(&defs[0], app_src);
        assert_eq!(row.app, "mailbox");
        assert_eq!(row.grp, "records");
        let edited = CapabilityIndexRow::from_definition(&defs[0], "(define-capability (demo_count))");
        assert_ne!(row.source_hash, edited.source_hash);
        let tool_src = "(define-capability (demo_find) (words \"find\") (desc \"find\") (does (tool \"find\")))";
        let defs = compile_program(tool_src).unwrap();
        let row = CapabilityIndexRow::from_definition(&defs[0], tool_src);
        assert_eq!(row.app, "");
        assert!(row.to_json_line().starts_with("{\"app\":\"\""));
    }

    fn vm_fixture_defs() -> Vec<CapabilityDef> {
        let source = include_str!("../../../../t/fixtures/jawnql-jawncode-vm.jawncode");
        compile_program(source).unwrap()
    }

    #[test]
    fn vm_fixture_matches_shared_canonical() {
        let expected = include_str!("../../../../t/fixtures/jawnql-jawncode-vm.canonical");
        let lines: Vec<&str> = expected.lines().filter(|l| !l.trim().is_empty()).collect();
        let defs = vm_fixture_defs();
        assert_eq!(defs.len(), lines.len());
        for (def, line) in defs.iter().zip(lines.iter()) {
            assert_eq!(def.to_canonical(), *line);
            let recompiled = compile_program(&def.to_canonical()).unwrap();
            assert_eq!(recompiled[0].to_canonical(), *line, "canonical round-trips");
        }
        let morning = defs.iter().find(|d| d.name == "morning_light").unwrap();
        assert_eq!(morning.when.as_ref().unwrap().len(), 3);
        assert_eq!(morning.schedule, Some(Schedule::Daily { at: 540 }));
        let plain = defs.iter().find(|d| d.name == "plain_cap").unwrap();
        assert!(plain.when.is_none() && plain.schedule.is_none());
    }

    fn case_fields(line: &str) -> BTreeMap<String, String> {
        line.split_whitespace()
            .skip(1)
            .filter_map(|token| token.split_once('=').map(|(k, v)| (k.to_string(), v.to_string())))
            .collect()
    }

    fn case_context(fields: &BTreeMap<String, String>) -> VmContext {
        let get = |k: &str| fields.get(k).filter(|v| v.as_str() != "-");
        let mut ctx = VmContext {
            now_ms: get("now").and_then(|v| v.parse().ok()),
            minute: get("minute").and_then(|v| v.parse().ok()),
            weekday: get("weekday").and_then(|v| v.parse().ok()),
            date: get("date").cloned(),
            place: get("place").cloned(),
            last_run_ms: get("last").and_then(|v| v.parse().ok()),
            schedule_offset_secs: fields.get("offset").and_then(|v| v.parse().ok()).unwrap_or(0),
            ..Default::default()
        };
        if let Some(settings) = get("setting") {
            for pair in settings.split(',') {
                if let Some((k, v)) = pair.split_once('=') {
                    ctx.app_state.insert(k.to_string(), SettingValue::Text(v.to_string()));
                }
            }
        }
        ctx
    }

    #[test]
    fn tick_cases_match_shared_expectations() {
        // Tick cadence parity with JawncodeTick.pm's pure scheduler
        // helpers (enabled/cadence/interval/next/due); expectations are
        // generated from the Perl subs in t/jawnql-jawncode.t.
        let cases = include_str!("../../../../t/fixtures/jawnql-jawncode-tick-cases.txt");
        let decode = |token: &str| -> Option<String> {
            match token {
                "-" => None,
                "empty" => Some(String::new()),
                other => Some(other.to_string()),
            }
        };
        let mut ran = 0;
        for line in cases.lines() {
            let line = line.trim();
            if line.is_empty() || line.starts_with('#') || line.starts_with(';') {
                continue;
            }
            ran += 1;
            let kind = line.split_whitespace().next().unwrap_or("");
            let fields: BTreeMap<String, String> = line
                .split_whitespace()
                .skip(1)
                .filter_map(|t| t.split_once('=').map(|(k, v)| (k.to_string(), v.to_string())))
                .collect();
            let field = |k: &str| fields.get(k).map(String::as_str);
            match kind {
                "enabled" => {
                    let got = tick_enabled(decode(field("value").unwrap_or("-")).as_deref());
                    let want = field("expect").unwrap().parse::<i32>().unwrap();
                    assert_eq!(got as i32, want, "{line}");
                }
                "cadence" => {
                    let got = tick_cadence(decode(field("value").unwrap_or("-")).as_deref());
                    assert_eq!(got, field("expect").unwrap(), "{line}");
                }
                "interval" => {
                    let got = tick_interval(field("cadence").unwrap_or(""));
                    let want = field("expect").unwrap().parse::<i64>().unwrap();
                    assert_eq!(got, want, "{line}");
                }
                "next" => {
                    let enabled = tick_enabled(decode(field("enabled").unwrap_or("-")).as_deref());
                    let cadence = tick_cadence(decode(field("cadence").unwrap_or("-")).as_deref());
                    let last = field("last").and_then(|v| v.parse::<i64>().ok());
                    let want = field("expect").unwrap().parse::<i64>().unwrap();
                    assert_eq!(tick_next(enabled, cadence, last), want, "{line}");
                }
                "due" => {
                    let enabled = tick_enabled(decode(field("enabled").unwrap_or("-")).as_deref());
                    let cadence = tick_cadence(decode(field("cadence").unwrap_or("-")).as_deref());
                    let last = field("last").and_then(|v| v.parse::<i64>().ok());
                    let now = field("now").unwrap().parse::<i64>().unwrap();
                    let want = field("expect").unwrap().parse::<i32>().unwrap();
                    assert_eq!(tick_due(enabled, cadence, last, now) as i32, want, "{line}");
                }
                other => panic!("unknown tick case kind {other}"),
            }
        }
        assert!(ran >= 20, "the shared tick cases actually ran ({ran})");
    }

    #[test]
    fn vm_cases_match_shared_expectations() {
        // Expectations were generated by the Perl VM (JawncodeVm.pm)
        // over the same corpus; see jawnql-jawncode-vm-cases.txt.
        let cases = include_str!("../../../../t/fixtures/jawnql-jawncode-vm-cases.txt");
        let defs = vm_fixture_defs();
        let by_name: BTreeMap<&str, &CapabilityDef> =
            defs.iter().map(|d| (d.name.as_str(), d)).collect();
        let mut ran = 0;
        for line in cases.lines() {
            let line = line.trim();
            if line.is_empty() || line.starts_with('#') {
                continue;
            }
            ran += 1;
            let kind = line.split_whitespace().next().unwrap();
            let fields = case_fields(line);
            let ctx = case_context(&fields);
            let expect = fields.get("expect").unwrap();
            match kind {
                "sched" => {
                    let def = by_name[fields["cap"].as_str()];
                    let got = schedule_next(def.schedule.as_ref().unwrap(), ctx.now_ms.unwrap(), &ctx);
                    let want: Option<i64> = if expect == "-" { None } else { expect.parse().ok() };
                    assert_eq!(got, want, "sched line: {line}");
                }
                "cond" => {
                    let def = by_name[fields["cap"].as_str()];
                    assert_eq!(
                        vm_condition_ok(def.when.as_deref(), &ctx),
                        expect == "1",
                        "cond line: {line}"
                    );
                }
                "due" => {
                    let def = by_name[fields["cap"].as_str()];
                    assert_eq!(vm_due(def, &ctx), expect == "1", "due line: {line}");
                }
                "plan" => {
                    let refs: Vec<&CapabilityDef> = defs.iter().collect();
                    let got = vm_plan(&refs, &ctx).join(",");
                    let want = if expect == "-" { "" } else { expect.as_str() };
                    assert_eq!(got, want, "plan line: {line}");
                }
                other => panic!("unknown case kind {other}"),
            }
        }
        assert!(ran >= 30, "the shared cases actually ran ({ran})");
    }

    #[test]
    fn vm_malformed_clauses_are_refused() {
        let wrap = |clause: &str| {
            format!(
                "(define-capability (xx) (words \"xx\") (does (tool \"xx\")) {clause})"
            )
        };
        for (clause, want) in [
            ("(when)", "empty_when"),
            ("(when (bogus))", "unknown_condition:bogus"),
            ("(when (time \"25:00\" \"10:00\"))", "bad_time"),
            ("(when (time \"09:00\" \"09:00\"))", "empty_time_window"),
            ("(when (days :funday))", "bad_weekday"),
            ("(when (place :work))", "bad_place"),
            ("(when (date \"2026-02-30\"))", "bad_date"),
            ("(when (setting \"a\" \"b\" :maybe))", "bad_setting_state"),
            ("(every)", "every_needs_schedule"),
            ("(every (fortnight 2))", "unknown_schedule:fortnight"),
            ("(every (minutes 0))", "bad_interval"),
            ("(every (day \"24:00\"))", "bad_time"),
            ("(every (at \"2026-02-30T09:00:00Z\"))", "bad_instant"),
        ] {
            let err = compile_program(&wrap(clause)).unwrap_err();
            assert!(err.to_string().contains(want), "{clause} names {want}: {err}");
        }
    }

    #[test]
    fn whole_registry_compiles_and_encodes() {
        // The real emitted registries, compiled through the library
        // entry point the service will call.
        let sources: [&str; 4] = [
            include_str!("../../../../perl/gb/app_actions.jawncode"),
            include_str!("../../../../perl/gb/guide_tools.jawncode"),
            include_str!("../../../../perl/gb/coding_tools.jawncode"),
            include_str!("../../../../perl/gb/capability_policy.jawncode"),
        ];
        let defs = compile_registry(&sources).unwrap();
        assert!(defs.len() > 100, "registry compiled {} capabilities", defs.len());
        // Names are unique within each registry file; across files a
        // handful legitimately repeat on different surfaces (say, page, …).
        for source in &sources {
            let one = compile_program(source).unwrap();
            let names: BTreeSet<&str> = one.iter().map(|d| d.name.as_str()).collect();
            assert_eq!(names.len(), one.len(), "names unique within a registry file");
        }
        let rows = registry_index_rows(&sources).unwrap();
        assert_eq!(rows.len(), defs.len());
        for row in &rows {
            assert!(row.ir.starts_with("(define-capability"));
            assert_eq!(row.source_hash.len(), 64);
        }
    }

    #[test]
    fn whole_registry_lookup_best_returns_plan() {
        // The one-call lookup over the real emitted registry: the
        // returned plan is the compiled IR of the returned row, and
        // a nonsense query misses. The timing print is the slice-13
        // lookup number the scorecard prose records; the service
        // bench cell stays pending the slice 5/6 wiring.
        let sources: [&str; 4] = [
            include_str!("../../../../perl/gb/app_actions.jawncode"),
            include_str!("../../../../perl/gb/guide_tools.jawncode"),
            include_str!("../../../../perl/gb/coding_tools.jawncode"),
            include_str!("../../../../perl/gb/capability_policy.jawncode"),
        ];
        let registry = CapabilityRegistry::from_sources(&sources).unwrap();
        assert!(registry.len() > 100, "registry holds {} capabilities", registry.len());
        let first = registry.rows()[0].name.clone();
        let hit = registry.lookup_best(&first, None).expect("exact name lookup hits");
        assert_eq!(hit.plan.name, hit.row.name);
        assert_eq!(hit.plan.to_canonical(), hit.row.ir);
        assert!(registry.lookup_best("qqzxvkjw", None).is_none());
        let reps = 50;
        let start = std::time::Instant::now();
        for _ in 0..reps {
            assert!(registry.lookup_best(&first, None).is_some());
        }
        let per_us = start.elapsed().as_micros() / reps;
        eprintln!(
            "jawnql-jawncode lookup_best over {} rows: {} us/lookup (debug)",
            registry.len(),
            per_us
        );
        assert!(per_us < 100_000, "lookup_best stays interactive: {per_us} us/lookup");
    }

    fn registry_fixture() -> CapabilityRegistry {
        let source = include_str!("../../../../t/fixtures/jawnql-jawncode-registry.jawncode");
        CapabilityRegistry::from_sources(&[source]).unwrap()
    }

    #[test]
    fn registry_cases_match_shared_expectations() {
        let cases = include_str!("../../../../t/fixtures/jawnql-jawncode-registry.txt");
        let registry = registry_fixture();
        assert_eq!(registry.len(), 5);
        let mut ran = 0;
        for line in cases.lines() {
            let line = line.trim();
            if line.is_empty() || line.starts_with('#') {
                continue;
            }
            ran += 1;
            let mut fields: BTreeMap<String, String> = BTreeMap::new();
            for token in line.split_whitespace().skip(1) {
                if let Some((k, v)) = token.split_once('=') {
                    fields.insert(k.to_string(), v.to_string());
                }
            }
            // The fts expect value contains spaces (words/desc text):
            // it runs to the end of the line.
            if line.starts_with("fts ") {
                if let Some(pos) = line.find(" expect=") {
                    fields.insert("expect".to_string(), line[pos + 8..].to_string());
                }
            }
            let opt = |k: &str| fields.get(k).filter(|v| v.as_str() != "-").map(|v| v.as_str());
            let query = opt("q").map(|q| q.replace('_', " ")).unwrap_or_default();
            match line.split_whitespace().next().unwrap() {
                "search" => {
                    let hits = registry.search(&query, opt("surface"), opt("app"), 0);
                    let got: Vec<String> =
                        hits.iter().map(|h| format!("{}:{}", h.row.name, h.score)).collect();
                    let want = fields["expect"].clone();
                    let want = if want == "-" { Vec::new() } else { want.split(',').map(|s| s.to_string()).collect() };
                    assert_eq!(got, want, "search line: {line}");
                }
                "lookup" => {
                    let hit = registry.lookup_best(&query, opt("surface"));
                    let want = &fields["expect"];
                    if want == "-" {
                        assert!(hit.is_none(), "lookup line: {line}");
                    } else {
                        let hit = hit.unwrap_or_else(|| panic!("lookup line: {line}"));
                        assert_eq!(hit.row.name, *want, "lookup line: {line}");
                        assert_eq!(hit.plan.name, *want, "lookup plan name: {line}");
                        assert_eq!(hit.plan.to_canonical(), hit.row.ir, "lookup plan ir: {line}");
                        assert!(hit.score > 0, "lookup scored: {line}");
                    }
                }
                "fts" => {
                    let row = registry.get(&fields["cap"]).unwrap();
                    let fts = row.to_fts_fields();
                    let got = format!(
                        "{}|{}|{}|{}|{}|{}",
                        fts.name, fts.words, fts.desc, fts.app, fts.grp, fts.surfaces
                    );
                    assert_eq!(got, fields["expect"], "fts line: {line}");
                    assert!(row.search_text().contains(&row.words) || row.words.is_empty());
                }
                other => panic!("unknown registry case kind {other}"),
            }
        }
        assert!(ran >= 10, "the shared registry cases actually ran ({ran})");
    }

    #[test]
    fn registry_upsert_replace_remove_and_jsonl() {
        let mut registry = CapabilityRegistry::new();
        assert!(registry.is_empty());
        let src = "(define-capability (demo_one) (words \"one\") (desc \"first\") (does (tool \"demo_one\")))";
        assert_eq!(registry.add_source(src).unwrap(), 1);
        assert_eq!(registry.get("demo_one").unwrap().desc, "first");
        let edited = "(define-capability (demo_one) (words \"one\") (desc \"second\") (does (tool \"demo_one\")))";
        registry.add_source(edited).unwrap();
        assert_eq!(registry.len(), 1, "upsert by name replaces");
        assert_eq!(registry.get("demo_one").unwrap().desc, "second");
        assert_ne!(
            registry.get("demo_one").unwrap().source_hash,
            CapabilityIndexRow::from_definition(
                &compile_program(src).unwrap()[0],
                src
            )
            .source_hash
        );
        let jsonl = registry.to_jsonl();
        assert_eq!(jsonl.lines().count(), 1);
        assert!(jsonl.starts_with("{\"app\":\"\""));
        assert!(registry.remove("demo_one"));
        assert!(!registry.remove("demo_one"));
        assert!(registry.lookup_best("one", None).is_none());
    }

    #[test]
    fn jsonl_native_row_importer_round_trips_and_replaces_by_name() {
        // Round-trip the emitter/change-feed spelling: a row encoded by
        // to_json_line parses back to the same line, then apply_jsonl upserts it.
        let src = "(define-capability (demo_one) (words \"one\") (desc \"first\") (does (tool \"demo_one\")))";
        let mut source_registry = CapabilityRegistry::new();
        source_registry.add_source(src).unwrap();
        let row = source_registry.get("demo_one").unwrap();
        let line = row.to_json_line();
        assert_eq!(
            CapabilityIndexRow::from_json_line(&line).unwrap().to_json_line(),
            line
        );
        assert!(CapabilityIndexRow::from_json_line("not json").is_err());
        assert!(CapabilityIndexRow::from_json_line("{\"name\":\"x\"}").is_err());

        let mut imported = CapabilityRegistry::new();
        assert_eq!(imported.apply_jsonl(&line).unwrap(), 1);
        assert_eq!(imported.get("demo_one").unwrap().to_json_line(), line);
        assert!(imported.plan("demo_one").is_some(), "the plan is rebuilt from the row ir");
        assert!(imported.lookup_best("one", None).is_some());

        // An edited native row replaces the capability by name in place.
        let edited_src = "(define-capability (demo_one) (words \"one\") (desc \"second\") (does (tool \"demo_one\")))";
        let mut edited_registry = CapabilityRegistry::new();
        edited_registry.add_source(edited_src).unwrap();
        let edited_line = edited_registry.get("demo_one").unwrap().to_json_line();
        assert_eq!(imported.apply_jsonl(&edited_line).unwrap(), 1);
        assert_eq!(imported.len(), 1, "apply_jsonl replaces by name");
        assert_eq!(imported.get("demo_one").unwrap().desc, "second");

        // Blank lines are ignored and a trailing newline is tolerated.
        assert_eq!(
            imported
                .apply_jsonl(&format!("{edited_line}\n\n"))
                .unwrap(),
            1
        );
    }

    fn reference_row_score(row: &CapabilityIndexRow, terms: &[String]) -> i64 {
        let name = fold_text(&row.name);
        let words = fold_text(&row.words);
        let desc = fold_text(&row.desc);
        let app = fold_text(&row.app);
        let group = fold_text(&row.grp);
        let name_tokens: BTreeSet<String> = fold_tokens(&row.name).into_iter().collect();
        let word_tokens: BTreeSet<String> = fold_tokens(&row.words).into_iter().collect();
        let desc_tokens: BTreeSet<String> = fold_tokens(&row.desc).into_iter().collect();
        let mut score = 0i64;
        for term in terms {
            if term.is_empty() {
                continue;
            }
            let mut hit = 0i64;
            if name == *term {
                hit += 12;
            }
            if name_tokens.contains(term) {
                hit += 6;
            }
            if name != *term && name.contains(term.as_str()) {
                hit += 2;
            }
            if word_tokens.contains(term) {
                hit += 5;
            } else if words.contains(term.as_str()) {
                hit += 2;
            }
            if desc_tokens.contains(term) {
                hit += 3;
            } else if desc.contains(term.as_str()) {
                hit += 1;
            }
            if app == *term {
                hit += 4;
            } else if contains_at_boundary(&app, term) {
                hit += 2;
            }
            if group == *term {
                hit += 2;
            } else if contains_at_boundary(&group, term) {
                hit += 1;
            }
            score += hit;
        }
        score
    }

    #[test]
    fn folded_scorer_cache_matches_refolding_and_survives_upsert() {
        let registry = registry_fixture();
        let terms = ["mailbox", "count", "mail", "thread", "music", "play", "demo", "zzz"];
        for row in registry.rows() {
            let folded = FoldedRow::from_row(row);
            for term in terms {
                let term = vec![term.to_string()];
                assert_eq!(
                    registry_row_score(&folded, &term),
                    reference_row_score(row, &term),
                    "cached folded score matches refolding for {} / {}",
                    row.name,
                    term[0]
                );
            }
        }
        let queries = ["count threads", "play a music track", "morning lights", "zzz", ""];
        let snapshot = |reg: &CapabilityRegistry| -> Vec<String> {
            queries
                .iter()
                .map(|query| {
                    reg.search(query, None, None, 0)
                        .iter()
                        .map(|hit| format!("{}:{}", hit.row.name, hit.score))
                        .collect::<Vec<String>>()
                        .join(",")
                })
                .collect()
        };
        let before = snapshot(&registry);
        assert_eq!(before, snapshot(&registry), "repeated cached searches are identical");
        assert_eq!(before, snapshot(&registry), "repeated cached lookups are identical");
        let mut updated = registry.clone();
        let edited = "(define-capability (mailbox_count_threads) (words \"alpha mailbox\") (desc \"alpha desc\") (does (app \"mailbox\" \"count_threads\")))";
        updated.add_source(edited).unwrap();
        assert!(updated.lookup_best("folder", None).is_none(), "replaced row's old words are gone");
        let hit = updated.lookup_best("alpha", None).expect("upserted row is searchable");
        assert_eq!(hit.row.name, "mailbox_count_threads");
        assert_eq!(hit.plan.name, "mailbox_count_threads");
        let first = updated.lookup_best("alpha", None);
        let second = updated.lookup_best("alpha", None);
        assert_eq!(first, second, "repeated lookups after upsert are identical");
    }

    #[derive(Default)]
    struct RecordingHost {
        calls: Vec<String>,
        failures_left: u32,
    }

    impl CapabilityHost for RecordingHost {
        fn app(
            &mut self,
            app: &str,
            action: &str,
            args: &[(String, CapValue)],
        ) -> Result<CapValue, JawncodeError> {
            if self.failures_left > 0 {
                self.failures_left -= 1;
                return Err(JawncodeError::Host("flaky".to_string()));
            }
            let rendered: Vec<String> = args
                .iter()
                .map(|(name, value)| format!("{}={:?}", name, value))
                .collect();
            self.calls.push(format!("app {}.{}({})", app, action, rendered.join(",")));
            Ok(CapValue::Int(7))
        }

        fn tool(
            &mut self,
            name: &str,
            args: &[(String, CapValue)],
        ) -> Result<CapValue, JawncodeError> {
            let rendered: Vec<String> = args
                .iter()
                .map(|(name, value)| format!("{}={:?}", name, value))
                .collect();
            self.calls.push(format!("tool {}({})", name, rendered.join(",")));
            Ok(CapValue::Text("done".to_string()))
        }
    }

    fn allow_email() -> AllowList {
        let mut allow = AllowList::new();
        allow.allow_app("email", "count");
        allow.allow_app("sound", "set_target");
        allow.allow_tool("find");
        allow
    }

    #[test]
    fn vm_runs_capability_through_allow_list() {
        let defs = compile_program(SAMPLE).unwrap();
        let mut vm = Vm::new(RecordingHost::default(), allow_email());
        let mut slots = BTreeMap::new();
        slots.insert("folder".to_string(), CapValue::Text("inbox".to_string()));
        let value = vm.run_capability(&defs[0], &slots).unwrap();
        assert_eq!(value, CapValue::Int(7));
        assert_eq!(vm.host().calls, vec!["app email.count(folder=Text(\"inbox\"))"]);

        // Missing slot and disallowed call both refuse before the host.
        let empty = BTreeMap::new();
        assert_eq!(
            vm.run_capability(&defs[0], &empty).unwrap_err().code(),
            "JC_MISSING_SLOT"
        );
        let mut denied = Vm::new(RecordingHost::default(), AllowList::new());
        assert_eq!(
            denied.run_capability(&defs[0], &slots).unwrap_err().code(),
            "JC_NOT_ALLOWED"
        );
        assert!(denied.host().calls.is_empty());
    }

    #[test]
    fn vm_step_combinators_and_conditions() {
        let macros = BTreeMap::new();
        let mut vm = Vm::new(RecordingHost::default(), allow_email());
        let facts: BTreeMap<String, CapValue> = [
            ("morning".to_string(), CapValue::Atom("true".to_string())),
            ("level".to_string(), CapValue::Int(30)),
        ]
        .into_iter()
        .collect();
        let slots: BTreeMap<String, CapValue> = BTreeMap::new();

        let program = parse_program(
            "(seq (when morning (app \"sound\" \"set_target\" (volume 40))) \
                   (when (lt level 10) (app \"sound\" \"set_target\" (volume 99))) \
                   (optional (tool \"find\" (query \"x\"))))",
        )
        .unwrap();
        let step = compile_step(&program[0], &macros).unwrap();
        let value = vm.run_step(&step, &facts, &slots).unwrap();
        assert_eq!(value, CapValue::Text("done".to_string()));
        assert_eq!(
            vm.host().calls,
            vec![
                "app sound.set_target(volume=Int(40))",
                "tool find(query=Text(\"x\"))",
            ],
            "the false when() branch never reaches the host"
        );

        // Fallback + retry against a flaky host.
        let mut flaky = Vm::new(
            RecordingHost {
                calls: Vec::new(),
                failures_left: 2,
            },
            allow_email(),
        );
        let retry_step = compile_step(
            &parse_program("(retry 3 (app \"sound\" \"set_target\" (volume 1)))").unwrap()[0],
            &macros,
        )
        .unwrap();
        assert_eq!(
            flaky.run_step(&retry_step, &facts, &slots).unwrap(),
            CapValue::Int(7)
        );
        let fallback_step = compile_step(
            &parse_program("(fallback (app \"sound\" \"set_target\" (volume 1)) (tool \"find\" (query \"fb\")))")
                .unwrap()[0],
            &macros,
        )
        .unwrap();
        let mut dead = Vm::new(
            RecordingHost {
                calls: Vec::new(),
                failures_left: 100,
            },
            allow_email(),
        );
        // Host app always fails here; the tool fallback also hits the
        // flaky app path only for app calls, tool succeeds.
        assert_eq!(
            dead.run_step(&fallback_step, &facts, &slots).unwrap(),
            CapValue::Text("done".to_string())
        );
    }

    #[test]
    fn condition_forms_evaluate_over_facts() {
        let facts: BTreeMap<String, CapValue> = [
            ("awake".to_string(), CapValue::Atom("true".to_string())),
            ("hour".to_string(), CapValue::Int(9)),
            ("place".to_string(), CapValue::Text("kitchen".to_string())),
        ]
        .into_iter()
        .collect();
        let eval = |source: &str| {
            let form = parse_program(source).unwrap();
            eval_condition(&form[0], &facts).unwrap()
        };
        assert!(eval("awake"));
        assert!(!eval("asleep"));
        assert!(eval("(and awake (lt hour 12))"));
        assert!(!eval("(and awake (gt hour 12))"));
        assert!(eval("(or asleep (eq place \"kitchen\"))"));
        assert!(eval("(not asleep)"));
        assert!(eval("(ge hour 9)"));
        assert!(matches!(
            eval_condition(&parse_program("(bogus hour)").unwrap()[0], &facts),
            Err(JawncodeError::BadCondition(_))
        ));
    }

    #[test]
    fn write_capability_requires_confirmation() {
        let source = "(define-capability (market_add_item) (words \"add\") (effect :write) (group :records) (does (app \"market\" \"add\" (name $name))))";
        let defs = compile_program(source).unwrap();
        assert!(defs[0].requires_confirmation());
        assert_eq!(
            defs[0].does,
            Does::App {
                app: "market".to_string(),
                action: "add".to_string(),
                args: vec![("name".to_string(), ArgExpr::Var("name".to_string()))],
            }
        );
    }

    #[test]
    fn program_fixture_matches_shared_canonical() {
        let source = include_str!("../../../../t/fixtures/jawnql-jawncode-programs.jawncode");
        let expected = include_str!("../../../../t/fixtures/jawnql-jawncode-programs.canonical");
        let compiled = compile_source(source).unwrap();
        assert_eq!(compiled.capabilities.len(), 8, "fixture compiles its capabilities");
        let programs = compile_programs(source).unwrap();
        let actual: Vec<String> = programs.iter().map(|p| p.to_canonical()).collect();
        let expected_lines: Vec<&str> = expected.lines().filter(|l| !l.trim().is_empty()).collect();
        assert_eq!(actual, expected_lines, "Rust program canonical IR matches the shared fixture");
    }

    #[test]
    fn program_compile_derives_effect_fingerprint_and_steps() {
        let source = include_str!("../../../../t/fixtures/jawnql-jawncode-programs.jawncode");
        let programs = compile_programs(source).unwrap();
        assert_eq!(programs.len(), 2);
        let evening = &programs[0];
        assert_eq!(evening.name, "evening");
        assert_eq!(evening.effect, "write");
        assert!(!evening.fingerprint);
        assert_eq!(evening.steps.len(), 6);
        match &evening.steps[0] {
            ProgramStep::Call { capability, args, bind, effect, group, .. } => {
                assert_eq!(capability, "inbox_count");
                assert_eq!(bind.as_deref(), Some("projects"));
                assert_eq!(effect, "read");
                assert_eq!(group, "comms");
                assert_eq!(
                    args.get("folder"),
                    Some(&ProgramArg::Literal(CapValue::Text("inbox".into())))
                );
            }
            other => panic!("expected a bound call, got {:?}", other),
        }
        match &evening.steps[2] {
            ProgramStep::Optional { step } => match &**step {
                ProgramStep::Call { capability, .. } => assert_eq!(capability, "nudge"),
                other => panic!("expected the nudge call, got {:?}", other),
            },
            other => panic!("expected optional, got {:?}", other),
        }
        match &evening.steps[3] {
            ProgramStep::Fallback { steps } => assert_eq!(steps.len(), 2),
            other => panic!("expected fallback, got {:?}", other),
        }
        match &evening.steps[4] {
            ProgramStep::Retry { attempts, .. } => assert_eq!(*attempts, 2),
            other => panic!("expected retry, got {:?}", other),
        }
        match &evening.steps[5] {
            ProgramStep::Call { args, .. } => {
                assert_eq!(args.get("project"), Some(&ProgramArg::Result("projects".into())));
            }
            other => panic!("expected the result-referencing call, got {:?}", other),
        }
        assert!(evening.when.is_some());
        assert!(evening.schedule.is_some());
        let morning = &programs[1];
        assert_eq!(morning.effect, "compute");
        assert!(morning.fingerprint);
    }

    #[test]
    fn program_compile_refuses_bad_forms_with_perl_codes() {
        let caps = "(define-capability (cap_a) (effect :read) (slots (id integer \"id\" required \"id\")) (does (app \"a\" \"b\" (id $id)))) (define-capability (cap_b) (effect :read) (does (app \"a\" \"c\")))";
        let err = |body: &str| {
            let source = format!("{} (program pp {} )", caps, body);
            compile_programs(&source).unwrap_err()
        };
        assert!(format!("{}", err("(call \"nope\")")).contains("unknown_capability:nope"));
        assert!(format!("{}", err("(call \"cap_a\")")).contains("missing_arg:cap_a/id"));
        assert!(format!("{}", err("(call \"cap_b\" (id 1))")).contains("unknown_arg:cap_b/id"));
        assert!(format!("{}", err("(call \"cap_b\" (nope 1))")).contains("unknown_arg:cap_b/nope"));
        assert!(format!("{}", err("(call \"cap_a\" (id $missing))")).contains("unknown_result:missing"));
        assert!(format!("{}", err("(fallback (call \"cap_b\"))")).contains("fallback_needs_two"));
        assert!(format!("{}", err("(retry 9 (call \"cap_b\"))")).contains("bad_retry_count"));
        assert!(format!(
            "{}",
            err("(optional (fallback (call \"cap_b\") (call \"cap_b\")))")
        )
        .contains("nested_wrapper"));
        assert!(format!("{}", err("(let x (optional (call \"cap_b\")))")).contains("nested_wrapper"));
        assert!(format!("{}", err("(when)")).contains("empty_when"));
        assert!(format!("{}", err("(bogus 1)")).contains("unknown_program_step:bogus"));
        assert!(format!("{}", err("")).contains("no_steps"));
    }

    #[test]
    fn program_compile_allows_capability_declared_after_program_and_refuses_duplicates() {
        let source = "(program early (call \"late_cap\" (id 1))) (define-capability (late_cap) (effect :read) (slots (id integer \"id\")) (does (app \"a\" \"b\" (id $id))))";
        let programs = compile_programs(source).unwrap();
        assert_eq!(programs.len(), 1);
        assert_eq!(programs[0].name, "early");
        let dup = "(define-capability (c) (effect :read) (does (app \"a\" \"b\"))) (program twice (call \"c\")) (program twice (call \"c\"))";
        let err = compile_programs(dup).unwrap_err();
        assert!(format!("{}", err).contains("duplicate_program:twice"));
    }

    #[test]
    fn program_vm_runs_steps_with_bind_fallback_optional_and_retry() {
        let source = include_str!("../../../../t/fixtures/jawnql-jawncode-programs.jawncode");
        let compiled = compile_source(source).unwrap();
        let by_name: BTreeMap<String, &CapabilityDef> = compiled
            .capabilities
            .iter()
            .map(|cap| (cap.name.clone(), cap))
            .collect();
        struct ProgramHost {
            calls: Vec<(String, Vec<(String, CapValue)>)>,
        }
        impl CapabilityHost for ProgramHost {
            fn app(
                &mut self,
                app: &str,
                action: &str,
                args: &[(String, CapValue)],
            ) -> Result<CapValue, JawncodeError> {
                let key = format!("{}/{}", app, action);
                self.calls.push((key.clone(), args.to_vec()));
                match key.as_str() {
                    "clock/nudge" => Err(JawncodeError::Host("nudge failed".into())),
                    "fetch/a" => Err(JawncodeError::Host("source a down".into())),
                    "sync/now" => {
                        // First attempt fails, second succeeds (the retry wrapper).
                        let sync_calls =
                            self.calls.iter().filter(|(k, _)| k == "sync/now").count();
                        if sync_calls == 1 {
                            Err(JawncodeError::Host("sync busy".into()))
                        } else {
                            Ok(CapValue::Text("synced".into()))
                        }
                    }
                    "email/count" => Ok(CapValue::Text("proj-1".into())),
                    _ => Ok(CapValue::Text(key)),
                }
            }
            fn tool(
                &mut self,
                name: &str,
                args: &[(String, CapValue)],
            ) -> Result<CapValue, JawncodeError> {
                let key = format!("tool/{}", name);
                self.calls.push((key.clone(), args.to_vec()));
                Ok(CapValue::Text("measured".into()))
            }
        }
        let mut allow = AllowList::new();
        allow.allow_app("email", "count");
        allow.allow_app("clock", "nudge");
        allow.allow_app("fetch", "a");
        allow.allow_app("fetch", "b");
        allow.allow_app("sync", "now");
        allow.allow_app("ledger", "total");
        allow.allow_tool("measure");
        let mut vm = Vm::new(ProgramHost { calls: Vec::new() }, allow);
        let mut ctx = VmContext::default();
        ctx.now_ms = Some(20 * 3_600_000);
        ctx.app_state.insert("music/enabled".to_string(), SettingValue::Bool(true));
        let value = vm.run_program(&compiled.programs[0], &by_name, &ctx).unwrap();
        assert_eq!(value, CapValue::Text("ledger/total".to_string()));
        let keys: Vec<String> = vm.host().calls.iter().map(|(k, _)| k.clone()).collect();
        assert_eq!(
            keys,
            vec![
                "email/count",
                "tool/measure",
                "clock/nudge",
                "fetch/a",
                "fetch/b",
                "sync/now",
                "sync/now",
                "ledger/total"
            ],
            "program steps run in order through the host with the wrappers"
        );
        let ledger_args = &vm.host().calls.last().unwrap().1;
        assert_eq!(
            ledger_args
                .iter()
                .find(|(k, _)| k == "project")
                .map(|(_, v)| v.clone()),
            Some(CapValue::Text("proj-1".to_string())),
            "the let result binds into the later call's slot"
        );
        let mut off = Vm::new(ProgramHost { calls: Vec::new() }, AllowList::new());
        let nil = off
            .run_program(&compiled.programs[0], &by_name, &VmContext::default())
            .unwrap();
        assert_eq!(nil, CapValue::Atom("nil".to_string()));
        assert!(off.host().calls.is_empty(), "an off when runs no step");
    }
}
