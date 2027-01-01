//! The `jawnjs` interpreter, object model and host ABI (A4.6).
//!
//! A dependency-free, single-threaded runtime for the house JavaScript subset.
//! It mirrors the `jawn-web` `JsRuntime` seam shape (`eval`,
//! `define_host_function`, `call_global`, `drain_jobs`, capabilities) with no C
//! shim; the adapter that implements `jawn_web::JsRuntime` for this type is the
//! A4.7 integration step and is deliberately not wired into the default
//! `jawn-web` build yet.

use std::collections::{BTreeMap, HashSet, VecDeque};
use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};
use std::sync::{Arc, Mutex};
use std::time::{Instant, SystemTime, UNIX_EPOCH};

use crate::ast::*;
use crate::lexer::{tokenize, Kw, Tok};
use crate::parser::parse;
use crate::regex::Regex;
use crate::JsError;

#[path = "runtime_suspend.rs"]
mod suspend;
#[path = "threads.rs"]
mod threads;
pub use threads::{EnvId, SharedRuntime, ThreadContext, ThreadHandle, ThreadPolicy};

/// A continuation resumed by an awaited promise reaction or a generator
/// `next`/`return`/`throw` call (job 00000236).
pub(crate) type SuspendCont =
    Box<dyn FnOnce(&mut Runtime, Result<Value, Signal>) -> SuspendFlow + Send>;

/// The outcome of one resumable execution slice.
pub(crate) enum SuspendFlow {
    Done(Result<Value, Signal>),
    Await(ObjId, SuspendCont),
    Yield(Value, SuspendCont),
}

/// The suspended state of a generator object.
pub struct GeneratorState {
    pub(crate) resume: Option<SuspendCont>,
    pub(crate) started: bool,
    pub(crate) done: bool,
    pub(crate) is_async: bool,
}

/// One suspended continuation's GC roots (job 00000643): the marker token
/// the owning `SuspendedRootGuard` unregisters by, plus the frame envs and
/// captured values to trace while the continuation is pending.
type SuspendedRootEntry = (Arc<Mutex<()>>, Vec<Arc<Mutex<Env>>>, Vec<Value>);

/// Unregisters a suspended continuation's roots when dropped — on resume
/// (the wrapped closure drops it before calling through) and on drop
/// without resuming (a generator closed or collected while suspended, so
/// its frame cannot leak roots forever).
struct SuspendedRootGuard {
    registry: Arc<Mutex<Vec<SuspendedRootEntry>>>,
    marker: Arc<Mutex<()>>,
}

impl Drop for SuspendedRootGuard {
    fn drop(&mut self) {
        let ptr = Arc::as_ptr(&self.marker) as usize;
        if let Ok(mut roots) = self.registry.lock() {
            roots.retain(|(token, _, _)| Arc::as_ptr(token) as usize != ptr);
        }
    }
}

/// A JavaScript value crossing the host ABI.
#[derive(Clone, Debug, PartialEq)]
pub enum Value {
    Undefined,
    Null,
    Bool(bool),
    Num(f64),
    Str(String),
    /// A BigInt value (job 00000074).
    BigInt(i128),
    /// A Symbol value: unique id plus display description (job 00000074).
    Symbol(u64, String),
    Obj(ObjId),
}

/// An opaque reference to a runtime-owned object.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub struct ObjId(pub usize);

/// A console method level (A4.10.0).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum ConsoleLevel {
    Log,
    Info,
    Warn,
    Error,
    Debug,
}

impl ConsoleLevel {
    pub fn as_str(self) -> &'static str {
        match self {
            ConsoleLevel::Log => "log",
            ConsoleLevel::Info => "info",
            ConsoleLevel::Warn => "warn",
            ConsoleLevel::Error => "error",
            ConsoleLevel::Debug => "debug",
        }
    }
}

/// One console line with its level, as a REPL drains it (A4.10.0).
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct ConsoleLine {
    pub level: ConsoleLevel,
    pub text: String,
}

/// Lexical environment record.
pub struct Env {
    vars: BTreeMap<String, Value>,
    parent: Option<Arc<Mutex<Env>>>,
    /// True for a function call, module or global scope where `var` binds;
    /// false for a `catch` block scope (a `var` there belongs to the enclosing
    /// function, job 00000270).
    var_scope: bool,
    /// Live imported bindings: local name -> (namespace object, export name).
    imports: BTreeMap<String, (ObjId, String)>,
    /// Local variables that back exported bindings: local name -> targets.
    export_targets: BTreeMap<String, Vec<(ObjId, String)>>,
}

/// A user or native function.
#[derive(Clone)]
pub enum Func {
    User(UserFn),
    Native(NativeFn),
}

/// A closure defined by page script.
///
/// The AST is shared through `Arc`: `Runtime::call_value` clones the `Func` on
/// every call, and a deep body clone there made each JS call copy the whole
/// function AST (the Guide companion's per-frame paint loop spent nearly a core
/// in `Stmt::clone`; job 00000411). Function definitions still clone the AST
/// once when they are created; calls only bump refcounts.
#[derive(Clone)]
pub struct UserFn {
    params: Arc<Vec<Param>>,
    body: Arc<Vec<Stmt>>,
    env: Arc<Mutex<Env>>,
    arrow: bool,
    is_async: bool,
    generator: bool,
    /// Whether the body (or a nested arrow it creates) names `arguments`.
    /// A function that never reads `arguments` does not allocate the
    /// per-call arguments Array object (job 00001049: ordinary function calls
    /// in live Manager/Music loops allocated ~2M transient heap objects).
    uses_arguments: bool,
}

fn member_prop_uses_arguments(prop: &MemberProp) -> bool {
    matches!(prop, MemberProp::Computed(inner) if expr_uses_arguments(inner))
}

fn object_entry_uses_arguments(entry: &ObjectEntry) -> bool {
    match entry {
        ObjectEntry::Property(_, value)
        | ObjectEntry::Getter(_, value)
        | ObjectEntry::Setter(_, value) => expr_uses_arguments(value),
        ObjectEntry::ComputedProperty(key, value)
        | ObjectEntry::ComputedMethod(key, value)
        | ObjectEntry::ComputedGetter(key, value)
        | ObjectEntry::ComputedSetter(key, value) => {
            expr_uses_arguments(key) || expr_uses_arguments(value)
        }
        ObjectEntry::Spread(inner) => expr_uses_arguments(inner),
    }
}

fn pattern_uses_arguments(pattern: &Pattern) -> bool {
    match pattern {
        Pattern::Default(inner, value) => {
            pattern_uses_arguments(inner) || expr_uses_arguments(value)
        }
        Pattern::Rest(inner) => pattern_uses_arguments(inner),
        Pattern::Array(items) => items.iter().any(pattern_uses_arguments),
        Pattern::Object(items) => items.iter().any(|(_, p)| pattern_uses_arguments(p)),
        _ => false,
    }
}

fn param_uses_arguments(param: &Param) -> bool {
    match param {
        Param::Default(_, value) | Param::Pattern(_, Some(value)) => expr_uses_arguments(value),
        Param::Pattern(pattern, None) => pattern_uses_arguments(pattern),
        _ => false,
    }
}

fn for_init_uses_arguments(init: &ForInit) -> bool {
    match init {
        ForInit::Var(_, decls) => decls
            .iter()
            .any(|(_, value)| value.as_ref().is_some_and(expr_uses_arguments)),
        ForInit::Expr(expr) => expr_uses_arguments(expr),
    }
}

fn expr_uses_arguments(expr: &Expr) -> bool {
    match expr {
        Expr::Lit(_) | Expr::Regex { .. } | Expr::This | Expr::Super => false,
        Expr::Template(parts) => parts.iter().any(|part| match part {
            TemplatePart::Expr(inner) => expr_uses_arguments(inner),
            TemplatePart::Str(_) => false,
        }),
        Expr::Ident(name) => name == "arguments",
        Expr::Array(items) | Expr::Sequence(items) => items.iter().any(expr_uses_arguments),
        Expr::Object(entries) => entries.iter().any(object_entry_uses_arguments),
        Expr::Spread(inner)
        | Expr::Await(inner)
        | Expr::YieldStar(inner)
        | Expr::DynamicImport(inner)
        | Expr::Unary { expr: inner, .. }
        | Expr::Update { target: inner, .. } => expr_uses_arguments(inner),
        Expr::Yield(Some(inner)) => expr_uses_arguments(inner),
        Expr::Yield(None) => false,
        Expr::Function { params, body, .. } => {
            params.iter().any(param_uses_arguments) || body_uses_arguments(body)
        }
        Expr::Arrow { params, body, .. } => {
            params.iter().any(param_uses_arguments)
                || match body {
                    ArrowBody::Expr(inner) => expr_uses_arguments(inner),
                    ArrowBody::Block(stmts) => body_uses_arguments(stmts),
                }
        }
        Expr::Class { super_class, methods, fields, .. } => {
            super_class.as_deref().is_some_and(expr_uses_arguments)
                || methods.iter().any(|method| {
                    method.computed.as_ref().is_some_and(expr_uses_arguments)
                        || method.params.iter().any(param_uses_arguments)
                        || body_uses_arguments(&method.body)
                })
                || fields.iter().any(|field| {
                    field.computed.as_ref().is_some_and(expr_uses_arguments)
                        || field.init.as_ref().is_some_and(expr_uses_arguments)
                })
        }
        Expr::Call { callee, args, .. } | Expr::OptionalCall { callee, args } => {
            expr_uses_arguments(callee) || args.iter().any(expr_uses_arguments)
        }
        Expr::Member { object, prop } | Expr::OptionalMember { object, prop } => {
            expr_uses_arguments(object) || member_prop_uses_arguments(prop)
        }
        Expr::Binary { left, right, .. } | Expr::Logical { left, right, .. } => {
            expr_uses_arguments(left) || expr_uses_arguments(right)
        }
        Expr::Assign { target, value, .. } => {
            expr_uses_arguments(target) || expr_uses_arguments(value)
        }
        Expr::Conditional { test, then, els } => {
            expr_uses_arguments(test) || expr_uses_arguments(then) || expr_uses_arguments(els)
        }
    }
}

fn body_uses_arguments(stmts: &[Stmt]) -> bool {
    stmts.iter().any(stmt_uses_arguments)
}

fn stmt_uses_arguments(stmt: &Stmt) -> bool {
    match stmt {
        Stmt::Empty | Stmt::Break | Stmt::Continue | Stmt::Import { .. }
        | Stmt::ExportNamed { .. } | Stmt::ExportAll { .. } => false,
        Stmt::Block(stmts) => body_uses_arguments(stmts),
        Stmt::Var(_, decls) => decls
            .iter()
            .any(|(_, value)| value.as_ref().is_some_and(expr_uses_arguments)),
        Stmt::Function { params, body, .. } => {
            params.iter().any(param_uses_arguments) || body_uses_arguments(body)
        }
        Stmt::Class { super_class, methods, fields, .. } => {
            super_class.as_ref().is_some_and(expr_uses_arguments)
                || methods.iter().any(|method| {
                    method.computed.as_ref().is_some_and(expr_uses_arguments)
                        || method.params.iter().any(param_uses_arguments)
                        || body_uses_arguments(&method.body)
                })
                || fields.iter().any(|field| {
                    field.computed.as_ref().is_some_and(expr_uses_arguments)
                        || field.init.as_ref().is_some_and(expr_uses_arguments)
                })
        }
        Stmt::ExportDecl { decl, .. } => stmt_uses_arguments(decl),
        Stmt::ExportDefaultExpr(expr) => expr_uses_arguments(expr),
        Stmt::ExportDefaultDecl(decl) => stmt_uses_arguments(decl),
        Stmt::Expr(expr) | Stmt::Throw(expr) => expr_uses_arguments(expr),
        Stmt::Return(value) => value.as_ref().is_some_and(expr_uses_arguments),
        Stmt::If { test, then, els } => {
            expr_uses_arguments(test)
                || stmt_uses_arguments(then)
                || els.as_deref().is_some_and(stmt_uses_arguments)
        }
        Stmt::While { test, body } | Stmt::DoWhile { body, test } => {
            expr_uses_arguments(test) || stmt_uses_arguments(body)
        }
        Stmt::For { init, test, update, body } => {
            init.as_ref().is_some_and(for_init_uses_arguments)
                || test.as_ref().is_some_and(expr_uses_arguments)
                || update.as_ref().is_some_and(expr_uses_arguments)
                || stmt_uses_arguments(body)
        }
        Stmt::Switch { test, cases } => {
            expr_uses_arguments(test)
                || cases.iter().any(|case| {
                    case.test.as_ref().is_some_and(expr_uses_arguments)
                        || body_uses_arguments(&case.body)
                })
        }
        Stmt::ForEach { target, iterable, body, .. } => {
            pattern_uses_arguments(target)
                || expr_uses_arguments(iterable)
                || stmt_uses_arguments(body)
        }
        Stmt::Destructure { pattern, init, .. } => {
            pattern_uses_arguments(pattern) || expr_uses_arguments(init)
        }
        Stmt::Label(_, inner) => stmt_uses_arguments(inner),
        Stmt::Try { body, catch, finally } => {
            body_uses_arguments(body)
                || catch.as_ref().is_some_and(|(_, stmts)| body_uses_arguments(stmts))
                || finally.as_ref().is_some_and(|stmts| body_uses_arguments(stmts))
        }
    }
}

/// A native built-in or host callback. Receives the runtime, arguments, the
/// `this` receiver and whether this is a `new` call.
pub type NativeFn = Arc<
    dyn Fn(&mut Runtime, &[Value], Value, bool) -> Result<Value, Signal> + Send + Sync,
>;

/// A typed array element format.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum TypedKind {
    Uint8,
    Int32,
    Float64,
}

impl TypedKind {
    fn size(self) -> usize {
        match self {
            TypedKind::Uint8 => 1,
            TypedKind::Int32 => 4,
            TypedKind::Float64 => 8,
        }
    }
}

/// The kind and storage of a heap object.
pub enum ObjKind {
    Object,
    Array(Vec<Value>),
    Function { f: Func, name: Option<String> },
    Error,
    Promise(PromiseState),
    RegExp(Regex),
    Map(Vec<(Value, Value)>),
    Set(Vec<Value>),
    WeakMap(Vec<(ObjId, Value)>),
    WeakSet(Vec<ObjId>),
    Generator(GeneratorState),
    Date(i64),
    ArrayBuffer(Vec<u8>),
    TypedArray {
        kind: TypedKind,
        buffer: ObjId,
        byte_offset: usize,
        length: usize,
    },
    DataView {
        buffer: ObjId,
        byte_offset: usize,
        byte_length: usize,
    },
    Free,
    Global,
}

/// Promise settlement and reactions.
#[derive(Clone)]
pub enum PromiseState {
    Pending {
        reactions: Vec<Reaction>,
    },
    Fulfilled(Value),
    Rejected(Value),
}

/// One reaction attached by `then`/`catch`/`finally`.
#[derive(Clone)]
pub struct Reaction {
    pub on_fulfilled: Value,
    pub on_rejected: Value,
    pub derived: Option<ObjId>,
}

/// One queued promise microtask.
#[derive(Clone)]
struct PromiseJob {
    callback: Value,
    argument: Value,
    derived: Option<ObjId>,
    fulfilled: bool,
}

/// An accessor property descriptor (getter/setter function ids).
#[derive(Clone, Copy, Debug, Default)]
pub struct Accessor {
    pub get: Option<ObjId>,
    pub set: Option<ObjId>,
}

/// A heap object: kind plus own string-keyed properties.
pub struct ObjectData {
    pub kind: ObjKind,
    pub props: BTreeMap<String, Value>,
    /// Accessor (getter/setter) properties, separate from data `props`.
    pub accessors: BTreeMap<String, Accessor>,
    /// Prototype object for property/method lookup (`new`/`Object.create`).
    pub prototype: Option<ObjId>,
    /// Whether a promise has had a reaction attached (A4.2 rejection tracking).
    pub promise_handled: bool,
    /// Object.freeze / Object.seal integrity flags (job 00000073).
    pub frozen: bool,
    pub sealed: bool,
    /// Private class-branded fields/methods and brand membership (job 00000237).
    pub private_props: BTreeMap<String, Value>,
    pub private_accessors: BTreeMap<String, Accessor>,
    pub private_brands: Vec<u64>,
    /// Heap ids captured inside a native closure (resolve/reject handlers,
    /// bound functions, generator methods, promise combinator handlers). The
    /// collector traces these when it marks the closure, so a closure is an
    /// ordinary object instead of being rooted forever (job 00000513 fix 5).
    pub native_captures: Vec<ObjId>,
    /// A native closure holding opaque Rust-side state the collector cannot
    /// see; it stays a conservative root.
    pub native_root: bool,
}

/// Internal control flow: JS throws, function returns, loop signals and fatal
/// budget/host errors.
pub enum Signal {
    Throw(Value),
    Return(Value),
    Break,
    Continue,
    Fatal(String),
}

impl Signal {
    fn fatal(message: impl Into<String>) -> Signal {
        Signal::Fatal(message.into())
    }
}

const DEFAULT_MAX_STEPS: u64 = 50_000_000;
const DEFAULT_MAX_HEAP_OBJECTS: usize = 500_000;
const DEFAULT_MAX_CALL_DEPTH: usize = 256;
const MAX_JOBS_PER_DRAIN: usize = 100_000;
const DEFAULT_MAX_CONSOLE_LINES: usize = 1000;
const DEFAULT_MAX_CONSOLE_LINE_BYTES: usize = 8192;
pub const INSPECT_MAX_DEPTH: usize = 3;
pub const INSPECT_MAX_ITEMS: usize = 100;
pub const INSPECT_MAX_CHARS: usize = 8192;
/// Module graph limits mirrored from `jawn-web`'s modules policy (job 00000053).
pub const MAX_MODULE_DEPTH: usize = 16;
pub const MODULE_REGISTRY_LIMIT: usize = 64;

/// Resolves and loads module sources for `Runtime::eval_module` (job 00000053).
pub trait ModuleLoader: Send {
    /// Return `(canonical id, source)` for `specifier` from `referrer`.
    fn load(&mut self, specifier: &str, referrer: Option<&str>) -> Result<(String, String), JsError>;
}

enum ExportSource {
    Local(String),
    Import(ObjId, String),
}

impl Clone for ExportSource {
    fn clone(&self) -> ExportSource {
        match self {
            ExportSource::Local(name) => ExportSource::Local(name.clone()),
            ExportSource::Import(namespace, name) => {
                ExportSource::Import(*namespace, name.clone())
            }
        }
    }
}

struct ModuleRecord {
    env: Arc<Mutex<Env>>,
    namespace: ObjId,
    exports: Vec<(String, ExportSource)>,
}

#[derive(Default)]
struct PrivateBrand {
    props: BTreeMap<String, Value>,
    accessors: BTreeMap<String, Accessor>,
}

fn private_key(brand: u64, name: &str) -> String {
    format!("\u{1}{}:{}", brand, name)
}

fn parse_private_key(key: &str) -> Option<(u64, &str)> {
    let result = key.strip_prefix('\u{1}')?;
    let result = result.split_once(':')?;
    Some((result.0.parse().ok()?, result.1))
}


/// The `jawnjs` runtime.
pub struct Runtime {
    heap: Vec<Mutex<ObjectData>>,
    global_env: Arc<Mutex<Env>>,
    global_obj: ObjId,
    /// Shared `Function.prototype` (carries `call`/`apply`) linked as the
    /// internal prototype of every function object.
    function_proto: ObjId,
    /// Shared `Promise.prototype` linked as the prototype of promise objects.
    promise_proto: ObjId,
    object_proto: ObjId,
    array_proto: ObjId,
    date_proto: ObjId,
    clock_ms: Option<u64>,
    error_proto: ObjId,
    error_protos: BTreeMap<String, ObjId>,
    jobs: VecDeque<PromiseJob>,
    /// Promises rejected since the last `drain_jobs`; unhandled-rejection
    /// collection walks only these instead of scanning the whole heap (job 00000411).
    rejected_promises: Vec<ObjId>,
    free_list: Vec<usize>,
    gc_collections: u64,
    gc_reclaimed: usize,
    steps: u64,
    max_steps: u64,
    max_heap_objects: usize,
    max_heap_bytes: usize,
    max_time_ms: u64,
    started_at: Instant,
    call_depth: usize,
    /// Function object ids currently on the call stack, for error stacks.
    call_stack: Vec<ObjId>,
    max_call_depth: usize,
    rng_state: u64,
    symbol_counter: u64,
    symbol_registry: BTreeMap<String, u64>,
    console_lines: Vec<String>,
    console_levels: Vec<ConsoleLevel>,
    console_dropped: usize,
    max_console_lines: usize,
    max_console_line_bytes: usize,
    console_admitted: bool,
    console_buffer: String,
    eval_interrupt: Arc<AtomicBool>,
    unhandled_rejections: Vec<String>,
    module_loader: Option<Arc<Mutex<Box<dyn ModuleLoader + Send>>>>,
    modules: BTreeMap<String, ModuleRecord>,
    module_stack: Vec<String>,
    private_brands: BTreeMap<u64, PrivateBrand>,
    next_private_brand: u64,
    /// Cooperative interrupt flag for a thread execution context (`terminate`).
    interrupt: Option<Arc<AtomicBool>>,
    /// GC request flag observed at each tick safepoint.
    gc_requested: Option<Arc<AtomicBool>>,
    /// Number of ticks that observed a pending GC request.
    safepoint_hits: Option<Arc<AtomicUsize>>,
    /// Roots held by suspended continuations (jobs 00000636 (c), 00000643):
    /// a pending await/yield continuation holds its frame env and captured
    /// locals only in opaque Rust state, so the collector traces these
    /// until it resumes — or its continuation is dropped (a generator
    /// closed or collected without resuming), which the guard in
    /// `SuspendedRootGuard` handles. Shared behind Arc/Mutex so the guard
    /// inside the continuation can unregister on drop.
    suspended_roots: Arc<Mutex<Vec<SuspendedRootEntry>>>,
    /// Live thread controls whose queued tasks hold Values (job 00000636
    /// (b)); installed by `SharedRuntime` so queued work is traced.
    thread_controls: Option<Arc<Mutex<Vec<Arc<threads::ThreadControl>>>>>,
}

impl Default for Runtime {
    fn default() -> Runtime {
        Runtime::new()
    }
}

impl Runtime {
    /// Create a runtime with the house globals installed.
    pub fn new() -> Runtime {
        let global_env = Arc::new(Mutex::new(Env {
            vars: BTreeMap::new(),
            parent: None,
            var_scope: true,
            imports: BTreeMap::new(),
            export_targets: BTreeMap::new(),
        }));
        let mut rt = Runtime {
            heap: Vec::new(),
            global_env,
            global_obj: ObjId(0),
            function_proto: ObjId(usize::MAX),
            promise_proto: ObjId(usize::MAX),
            object_proto: ObjId(usize::MAX),
            array_proto: ObjId(usize::MAX),
            date_proto: ObjId(usize::MAX),
            clock_ms: None,
            error_proto: ObjId(0),
            error_protos: BTreeMap::new(),
            jobs: VecDeque::new(),
            rejected_promises: Vec::new(),
            free_list: Vec::new(),
            gc_collections: 0,
            gc_reclaimed: 0,
            steps: 0,
            max_steps: DEFAULT_MAX_STEPS,
            max_heap_objects: DEFAULT_MAX_HEAP_OBJECTS,
            max_heap_bytes: 0,
            max_time_ms: 0,
            started_at: Instant::now(),
            call_depth: 0,
            call_stack: Vec::new(),
            max_call_depth: DEFAULT_MAX_CALL_DEPTH,
            rng_state: 0x9E37_79B9_7F4A_7C15,
            symbol_counter: 1,
            symbol_registry: BTreeMap::new(),
            console_lines: Vec::new(),
            console_levels: Vec::new(),
            console_dropped: 0,
            max_console_lines: DEFAULT_MAX_CONSOLE_LINES,
            max_console_line_bytes: DEFAULT_MAX_CONSOLE_LINE_BYTES,
            console_admitted: false,
            console_buffer: String::new(),
            eval_interrupt: Arc::new(AtomicBool::new(false)),
            unhandled_rejections: Vec::new(),
            module_loader: None,
            modules: BTreeMap::new(),
            module_stack: Vec::new(),
            private_brands: BTreeMap::new(),
            next_private_brand: 0,
            interrupt: None,
            gc_requested: None,
            safepoint_hits: None,
            suspended_roots: Arc::new(Mutex::new(Vec::new())),
            thread_controls: None,
        };
        let global = rt.alloc(ObjKind::Global);
        rt.global_obj = global;
        rt.global_env
            .lock().unwrap_or_else(|p| p.into_inner())
            .vars
            .insert("this".to_string(), Value::Obj(global));
        rt.set_prop(global, "globalThis", Value::Obj(global));
        rt.set_prop(global, "undefined", Value::Undefined);
        rt.set_prop(global, "NaN", Value::Num(f64::NAN));
        rt.set_prop(global, "Infinity", Value::Num(f64::INFINITY));

        // Object.prototype carries the house ES5 object methods and sits at
        // the root of the object/array/function/error prototype chains.
        let object_proto = rt.alloc(ObjKind::Object);
        rt.object_proto = object_proto;

        // Function.prototype carries `call`/`apply`; every function object
        // links to it as its internal prototype (see `alloc`).
        let function_proto = rt.alloc(ObjKind::Object);
        rt.function_proto = function_proto;
        let promise_proto = rt.alloc(ObjKind::Object);
        rt.promise_proto = promise_proto;
        let has_own_property = rt.native_function(Some("hasOwnProperty"), object_has_own_property);
        let is_prototype_of = rt.native_function(Some("isPrototypeOf"), object_is_prototype_of);
        let property_is_enumerable = rt.native_function(Some("propertyIsEnumerable"), object_property_is_enumerable);
        let object_to_string = rt.native_function(Some("toString"), object_proto_to_string);
        let object_value_of = rt.native_function(Some("valueOf"), object_proto_value_of);
        rt.set_prop(object_proto, "hasOwnProperty", Value::Obj(has_own_property));
        rt.set_prop(object_proto, "isPrototypeOf", Value::Obj(is_prototype_of));
        rt.set_prop(object_proto, "propertyIsEnumerable", Value::Obj(property_is_enumerable));
        rt.set_prop(object_proto, "toString", Value::Obj(object_to_string));
        rt.set_prop(object_proto, "valueOf", Value::Obj(object_value_of));
        let function_call = rt.native_function(Some("call"), function_call_native);
        let function_apply = rt.native_function(Some("apply"), function_apply_native);
        let function_bind = rt.native_function(Some("bind"), function_bind_native);
        let function_to_string = rt.native_function(Some("toString"), function_proto_to_string);
        rt.set_prop(function_proto, "call", Value::Obj(function_call));
        rt.set_prop(function_proto, "apply", Value::Obj(function_apply));
        rt.set_prop(function_proto, "bind", Value::Obj(function_bind));
        rt.set_prop(function_proto, "toString", Value::Obj(function_to_string));
        let function_ctor = rt.native_function(Some("Function"), function_constructor);
        rt.set_prop(function_ctor, "prototype", Value::Obj(function_proto));
        rt.set_prop(function_proto, "constructor", Value::Obj(function_ctor));

        let object_ctor = rt.native_function(Some("Object"), object_constructor);
        rt.set_prop(object_proto, "constructor", Value::Obj(object_ctor));
        let define_property = rt.native_function(Some("defineProperty"), object_define_property);
        let define_properties = rt.native_function(Some("defineProperties"), object_define_properties);
        let create = rt.native_function(Some("create"), object_create);
        let keys = rt.native_function(Some("keys"), object_keys);
        let own_names = rt.native_function(Some("getOwnPropertyNames"), object_get_own_names);
        let descriptor = rt.native_function(Some("getOwnPropertyDescriptor"), object_get_own_descriptor);
        let freeze = rt.native_function(Some("freeze"), object_freeze);
        let is_frozen = rt.native_function(Some("isFrozen"), object_is_frozen);
        let seal = rt.native_function(Some("seal"), object_seal);
        let is_sealed = rt.native_function(Some("isSealed"), object_is_sealed);
        let prevent_extensions = rt.native_function(Some("preventExtensions"), object_prevent_extensions);
        let is_extensible = rt.native_function(Some("isExtensible"), object_is_extensible);
        let assign = rt.native_function(Some("assign"), object_assign);
        let values = rt.native_function(Some("values"), object_values);
        let entries = rt.native_function(Some("entries"), object_entries);
        let from_entries = rt.native_function(Some("fromEntries"), object_from_entries);
        let object_has_own = rt.native_function(Some("hasOwn"), object_has_own);
        let object_group_by = rt.native_function(Some("groupBy"), object_group_by);
        let object_is = rt.native_function(Some("is"), object_is);
        let get_proto = rt.native_function(Some("getPrototypeOf"), object_get_prototype_of);
        let set_proto = rt.native_function(Some("setPrototypeOf"), object_set_prototype_of);
        rt.set_prop(object_ctor, "defineProperty", Value::Obj(define_property));
        rt.set_prop(object_ctor, "defineProperties", Value::Obj(define_properties));
        rt.set_prop(object_ctor, "create", Value::Obj(create));
        rt.set_prop(object_ctor, "keys", Value::Obj(keys));
        rt.set_prop(object_ctor, "getOwnPropertyNames", Value::Obj(own_names));
        rt.set_prop(object_ctor, "getOwnPropertyDescriptor", Value::Obj(descriptor));
        rt.set_prop(object_ctor, "freeze", Value::Obj(freeze));
        rt.set_prop(object_ctor, "isFrozen", Value::Obj(is_frozen));
        rt.set_prop(object_ctor, "seal", Value::Obj(seal));
        rt.set_prop(object_ctor, "isSealed", Value::Obj(is_sealed));
        rt.set_prop(object_ctor, "preventExtensions", Value::Obj(prevent_extensions));
        rt.set_prop(object_ctor, "isExtensible", Value::Obj(is_extensible));
        rt.set_prop(object_ctor, "assign", Value::Obj(assign));
        rt.set_prop(object_ctor, "values", Value::Obj(values));
        rt.set_prop(object_ctor, "entries", Value::Obj(entries));
        rt.set_prop(object_ctor, "fromEntries", Value::Obj(from_entries));
        rt.set_prop(object_ctor, "hasOwn", Value::Obj(object_has_own));
        rt.set_prop(object_ctor, "groupBy", Value::Obj(object_group_by));
        rt.set_prop(object_ctor, "is", Value::Obj(object_is));
        rt.set_prop(object_ctor, "getPrototypeOf", Value::Obj(get_proto));
        rt.set_prop(object_ctor, "setPrototypeOf", Value::Obj(set_proto));
        rt.set_prop(object_ctor, "prototype", Value::Obj(object_proto));
        let array_ctor = rt.native_function(Some("Array"), array_constructor);
        let array_is_array = rt.native_function(Some("isArray"), array_is_array);
        let array_from = rt.native_function(Some("from"), array_from);
        let array_of = rt.native_function(Some("of"), array_of);
        rt.set_prop(array_ctor, "isArray", Value::Obj(array_is_array));
        rt.set_prop(array_ctor, "from", Value::Obj(array_from));
        rt.set_prop(array_ctor, "of", Value::Obj(array_of));
        let array_proto = rt.alloc(ObjKind::Object);
        rt.array_proto = array_proto;
        let array_join = rt.native_function(Some("join"), array_proto_join);
        let array_push = rt.native_function(Some("push"), array_proto_push);
        let array_slice = rt.native_function(Some("slice"), array_proto_slice);
        let array_sort = rt.native_function(Some("sort"), array_proto_sort);
        let array_splice = rt.native_function(Some("splice"), array_proto_splice);
        let array_indexof = rt.native_function(Some("indexOf"), array_proto_indexof);
        rt.set_prop(array_proto, "join", Value::Obj(array_join));
        rt.set_prop(array_proto, "push", Value::Obj(array_push));
        rt.set_prop(array_proto, "slice", Value::Obj(array_slice));
        rt.set_prop(array_proto, "sort", Value::Obj(array_sort));
        rt.set_prop(array_proto, "splice", Value::Obj(array_splice));
        rt.set_prop(array_proto, "indexOf", Value::Obj(array_indexof));
        let array_last_indexof = rt.native_function(Some("lastIndexOf"), array_proto_lastindexof);
        rt.set_prop(array_proto, "lastIndexOf", Value::Obj(array_last_indexof));
        let array_flat = rt.native_function(Some("flat"), array_proto_flat);
        rt.set_prop(array_proto, "flat", Value::Obj(array_flat));
        let array_flat_map = rt.native_function(Some("flatMap"), array_proto_flat_map);
        rt.set_prop(array_proto, "flatMap", Value::Obj(array_flat_map));
        let array_find_last = rt.native_function(Some("findLast"), array_proto_find_last);
        rt.set_prop(array_proto, "findLast", Value::Obj(array_find_last));
        let array_find_last_index = rt.native_function(Some("findLastIndex"), array_proto_find_last_index);
        rt.set_prop(array_proto, "findLastIndex", Value::Obj(array_find_last_index));
        let array_to_reversed = rt.native_function(Some("toReversed"), array_proto_to_reversed);
        rt.set_prop(array_proto, "toReversed", Value::Obj(array_to_reversed));
        let array_values = rt.native_function(Some("values"), array_proto_values);
        rt.set_prop(array_proto, "values", Value::Obj(array_values));
        rt.set_prop(array_ctor, "prototype", Value::Obj(array_proto));
        rt.set_prop(array_proto, "constructor", Value::Obj(array_ctor));
        let error_proto = rt.alloc(ObjKind::Object);
        rt.error_proto = error_proto;
        rt.set_prop(error_proto, "name", Value::Str("Error".to_string()));
        rt.set_prop(error_proto, "message", Value::Str(String::new()));
        rt.error_protos.insert("Error".to_string(), error_proto);
        let error_ctor = rt.native_function(Some("Error"), error_constructor);
        rt.set_prop(error_ctor, "prototype", Value::Obj(error_proto));
        rt.set_prop(error_proto, "constructor", Value::Obj(error_ctor));
        for name in [
            "TypeError",
            "RangeError",
            "SyntaxError",
            "ReferenceError",
            "URIError",
            "EvalError",
        ] {
            let proto = rt.alloc(ObjKind::Object);
            rt.heap[proto.0].lock().unwrap_or_else(|p| p.into_inner()).prototype = Some(error_proto);
            rt.set_prop(proto, "name", Value::Str(name.to_string()));
            rt.set_prop(proto, "message", Value::Str(String::new()));
            rt.error_protos.insert(name.to_string(), proto);
            let ctor: NativeFn = Arc::new(move |rt, args, _this, _new| {
                let message = args.first().map(to_string_value).unwrap_or_default();
                Ok(rt.error_value(name, &message))
            });
            let ctor_id = rt.alloc(ObjKind::Function {
                f: Func::Native(ctor),
                name: Some(name.to_string()),
            });
            rt.set_prop(ctor_id, "prototype", Value::Obj(proto));
            rt.set_prop(proto, "constructor", Value::Obj(ctor_id));
            rt.set_prop(global, name, Value::Obj(ctor_id));
        }
        let regexp_ctor = rt.native_function(Some("RegExp"), regexp_constructor);
        let map_ctor = rt.native_function(Some("Map"), map_constructor);
        let set_ctor = rt.native_function(Some("Set"), set_constructor);
        let weakmap_ctor = rt.native_function(Some("WeakMap"), weakmap_constructor);
        let weakset_ctor = rt.native_function(Some("WeakSet"), weakset_constructor);
        let symbol_ctor = rt.native_function(Some("Symbol"), symbol_constructor);
        let symbol_for = rt.native_function(Some("for"), symbol_for);
        let symbol_key_for = rt.native_function(Some("keyFor"), symbol_key_for);
        rt.set_prop(symbol_ctor, "for", Value::Obj(symbol_for));
        rt.set_prop(symbol_ctor, "keyFor", Value::Obj(symbol_key_for));
        for well_known in [
            "asyncIterator",
            "hasInstance",
            "isConcatSpreadable",
            "iterator",
            "match",
            "matchAll",
            "replace",
            "search",
            "species",
            "split",
            "toPrimitive",
            "toStringTag",
            "unscopables",
        ] {
            let symbol = rt.symbol_value(well_known.to_string());
            rt.set_prop(symbol_ctor, well_known, symbol);
        }
        let bigint_ctor = rt.native_function(Some("BigInt"), bigint_constructor);
        let string_ctor = rt.native_function(Some("String"), string_constructor);
        let from_char_code = rt.native_function(Some("fromCharCode"), string_from_char_code);
        rt.set_prop(string_ctor, "fromCharCode", Value::Obj(from_char_code));
        let string_proto = rt.alloc(ObjKind::Object);
        rt.set_prop(string_ctor, "prototype", Value::Obj(string_proto));
        rt.set_prop(string_proto, "constructor", Value::Obj(string_ctor));
        let str_code_point_at = rt.native_function(Some("codePointAt"), string_proto_code_point_at);
        let str_replace_all = rt.native_function(Some("replaceAll"), string_proto_replace_all);
        let str_match_all = rt.native_function(Some("matchAll"), string_proto_match_all);
        rt.set_prop(string_proto, "codePointAt", Value::Obj(str_code_point_at));
        rt.set_prop(string_proto, "replaceAll", Value::Obj(str_replace_all));
        rt.set_prop(string_proto, "matchAll", Value::Obj(str_match_all));
        let number_ctor = rt.native_function(Some("Number"), number_constructor);
        let number_is_integer = rt.native_function(Some("isInteger"), number_is_integer);
        let number_is_safe_integer = rt.native_function(Some("isSafeInteger"), number_is_safe_integer);
        rt.set_prop(number_ctor, "isInteger", Value::Obj(number_is_integer));
        rt.set_prop(number_ctor, "isSafeInteger", Value::Obj(number_is_safe_integer));
        let math = rt.alloc(ObjKind::Object);
        let floor_fn = rt.native_function(Some("floor"), math_floor);
        let ceil_fn = rt.native_function(Some("ceil"), math_ceil);
        let round_fn = rt.native_function(Some("round"), math_round);
        let abs_fn = rt.native_function(Some("abs"), math_abs);
        let max_fn = rt.native_function(Some("max"), math_max);
        let min_fn = rt.native_function(Some("min"), math_min);
        let sqrt_fn = rt.native_function(Some("sqrt"), math_sqrt);
        let pow_fn = rt.native_function(Some("pow"), math_pow);
        let sin_fn = rt.native_function(Some("sin"), math_sin);
        let cos_fn = rt.native_function(Some("cos"), math_cos);
        let tan_fn = rt.native_function(Some("tan"), math_tan);
        let log_fn = rt.native_function(Some("log"), math_log);
        let trunc_fn = rt.native_function(Some("trunc"), math_trunc);
        let sign_fn = rt.native_function(Some("sign"), math_sign);
        let random_fn = rt.native_function(Some("random"), math_random);
        let exp_fn = rt.native_function(Some("exp"), math_exp);
        let log2_fn = rt.native_function(Some("log2"), math_log2);
        let log10_fn = rt.native_function(Some("log10"), math_log10);
        let asin_fn = rt.native_function(Some("asin"), math_asin);
        let acos_fn = rt.native_function(Some("acos"), math_acos);
        let atan_fn = rt.native_function(Some("atan"), math_atan);
        let atan2_fn = rt.native_function(Some("atan2"), math_atan2);
        let cbrt_fn = rt.native_function(Some("cbrt"), math_cbrt);
        let hypot_fn = rt.native_function(Some("hypot"), math_hypot);
        let imul_fn = rt.native_function(Some("imul"), math_imul);
        let clz32_fn = rt.native_function(Some("clz32"), math_clz32);
        let fround_fn = rt.native_function(Some("fround"), math_fround);
        rt.set_prop(math, "floor", Value::Obj(floor_fn));
        rt.set_prop(math, "ceil", Value::Obj(ceil_fn));
        rt.set_prop(math, "round", Value::Obj(round_fn));
        rt.set_prop(math, "abs", Value::Obj(abs_fn));
        rt.set_prop(math, "max", Value::Obj(max_fn));
        rt.set_prop(math, "min", Value::Obj(min_fn));
        rt.set_prop(math, "sqrt", Value::Obj(sqrt_fn));
        rt.set_prop(math, "pow", Value::Obj(pow_fn));
        rt.set_prop(math, "sin", Value::Obj(sin_fn));
        rt.set_prop(math, "cos", Value::Obj(cos_fn));
        rt.set_prop(math, "tan", Value::Obj(tan_fn));
        rt.set_prop(math, "log", Value::Obj(log_fn));
        rt.set_prop(math, "trunc", Value::Obj(trunc_fn));
        rt.set_prop(math, "sign", Value::Obj(sign_fn));
        rt.set_prop(math, "random", Value::Obj(random_fn));
        rt.set_prop(math, "exp", Value::Obj(exp_fn));
        rt.set_prop(math, "log2", Value::Obj(log2_fn));
        rt.set_prop(math, "log10", Value::Obj(log10_fn));
        rt.set_prop(math, "asin", Value::Obj(asin_fn));
        rt.set_prop(math, "acos", Value::Obj(acos_fn));
        rt.set_prop(math, "atan", Value::Obj(atan_fn));
        rt.set_prop(math, "atan2", Value::Obj(atan2_fn));
        rt.set_prop(math, "cbrt", Value::Obj(cbrt_fn));
        rt.set_prop(math, "hypot", Value::Obj(hypot_fn));
        rt.set_prop(math, "imul", Value::Obj(imul_fn));
        rt.set_prop(math, "clz32", Value::Obj(clz32_fn));
        rt.set_prop(math, "fround", Value::Obj(fround_fn));
        rt.set_prop(math, "PI", Value::Num(std::f64::consts::PI));
        rt.set_prop(math, "E", Value::Num(std::f64::consts::E));
        rt.set_prop(math, "LN2", Value::Num(std::f64::consts::LN_2));
        rt.set_prop(math, "LN10", Value::Num(std::f64::consts::LN_10));
        rt.set_prop(math, "LOG2E", Value::Num(std::f64::consts::LOG2_E));
        rt.set_prop(math, "LOG10E", Value::Num(std::f64::consts::LOG10_E));
        rt.set_prop(math, "SQRT2", Value::Num(std::f64::consts::SQRT_2));
        rt.set_prop(math, "SQRT1_2", Value::Num(std::f64::consts::FRAC_1_SQRT_2));
        let is_finite = rt.native_function(Some("isFinite"), is_finite);
        let is_nan = rt.native_function(Some("isNaN"), is_nan);
        let parse_int_fn = rt.native_function(Some("parseInt"), parse_int);
        let parse_float_fn = rt.native_function(Some("parseFloat"), parse_float);
        let encode_uri_component = rt.native_function(Some("encodeURIComponent"), uri_encode_component);
        let decode_uri_component = rt.native_function(Some("decodeURIComponent"), uri_decode_component);
        let encode_uri = rt.native_function(Some("encodeURI"), uri_encode);
        let decode_uri = rt.native_function(Some("decodeURI"), uri_decode);
        rt.set_prop(number_ctor, "isNaN", Value::Obj(is_nan));
        rt.set_prop(number_ctor, "isFinite", Value::Obj(is_finite));
        rt.set_prop(number_ctor, "parseInt", Value::Obj(parse_int_fn));
        rt.set_prop(number_ctor, "parseFloat", Value::Obj(parse_float_fn));
        let number_proto = rt.alloc(ObjKind::Object);
        rt.set_prop(number_ctor, "prototype", Value::Obj(number_proto));
        rt.set_prop(number_proto, "constructor", Value::Obj(number_ctor));
        let number_to_fixed = rt.native_function(Some("toFixed"), number_proto_to_fixed);
        let number_to_string = rt.native_function(Some("toString"), number_proto_to_string);
        rt.set_prop(number_proto, "toFixed", Value::Obj(number_to_fixed));
        rt.set_prop(number_proto, "toString", Value::Obj(number_to_string));
        let promise_ctor = rt.native_function(Some("Promise"), promise_constructor);
        let resolve = rt.native_function(Some("resolve"), promise_resolve);
        let reject = rt.native_function(Some("reject"), promise_reject);
        let all = rt.native_function(Some("all"), promise_all);
        let race = rt.native_function(Some("race"), promise_race);
        let all_settled = rt.native_function(Some("allSettled"), promise_all_settled);
        rt.set_prop(promise_ctor, "resolve", Value::Obj(resolve));
        rt.set_prop(promise_ctor, "reject", Value::Obj(reject));
        rt.set_prop(promise_ctor, "all", Value::Obj(all));
        rt.set_prop(promise_ctor, "race", Value::Obj(race));
        rt.set_prop(promise_ctor, "allSettled", Value::Obj(all_settled));
        rt.set_prop(promise_ctor, "prototype", Value::Obj(promise_proto));
        rt.set_prop(promise_proto, "constructor", Value::Obj(promise_ctor));
        let proto_then = rt.native_function(Some("then"), promise_proto_then);
        let proto_catch = rt.native_function(Some("catch"), promise_proto_catch);
        let proto_finally = rt.native_function(Some("finally"), promise_proto_finally);
        rt.set_prop(promise_proto, "then", Value::Obj(proto_then));
        rt.set_prop(promise_proto, "catch", Value::Obj(proto_catch));
        rt.set_prop(promise_proto, "finally", Value::Obj(proto_finally));
        let console = rt.alloc(ObjKind::Object);
        for (name, level) in [
            ("log", ConsoleLevel::Log),
            ("info", ConsoleLevel::Info),
            ("warn", ConsoleLevel::Warn),
            ("error", ConsoleLevel::Error),
            ("debug", ConsoleLevel::Debug),
        ] {
            let method = rt.native_function(Some(name), console_method(level));
            rt.set_prop(console, name, Value::Obj(method));
        }
        let json = rt.alloc(ObjKind::Object);
        let json_parse = rt.native_function(Some("parse"), json_parse);
        let json_stringify = rt.native_function(Some("stringify"), json_stringify);
        rt.set_prop(json, "parse", Value::Obj(json_parse));
        rt.set_prop(json, "stringify", Value::Obj(json_stringify));

        let date_proto = rt.alloc(ObjKind::Object);
        rt.date_proto = date_proto;
        let date_ctor = rt.native_function(Some("Date"), date_constructor);
        rt.set_prop(date_ctor, "prototype", Value::Obj(date_proto));
        rt.set_prop(date_proto, "constructor", Value::Obj(date_ctor));
        let date_now = rt.native_function(Some("now"), date_now);
        let date_parse = rt.native_function(Some("parse"), date_parse);
        let date_utc = rt.native_function(Some("UTC"), date_utc);
        rt.set_prop(date_ctor, "now", Value::Obj(date_now));
        rt.set_prop(date_ctor, "parse", Value::Obj(date_parse));
        rt.set_prop(date_ctor, "UTC", Value::Obj(date_utc));
        let get_time = rt.native_function(Some("getTime"), date_get_time);
        let date_value_of = rt.native_function(Some("valueOf"), date_get_time);
        let date_to_iso = rt.native_function(Some("toISOString"), date_to_iso_string);
        let date_to_json = rt.native_function(Some("toJSON"), date_to_iso_string);
        let date_to_string = rt.native_function(Some("toString"), date_to_iso_string);
        rt.set_prop(date_proto, "getTime", Value::Obj(get_time));
        rt.set_prop(date_proto, "valueOf", Value::Obj(date_value_of));
        rt.set_prop(date_proto, "toISOString", Value::Obj(date_to_iso));
        rt.set_prop(date_proto, "toJSON", Value::Obj(date_to_json));
        rt.set_prop(date_proto, "toString", Value::Obj(date_to_string));

        let array_buffer_ctor = rt.native_function(Some("ArrayBuffer"), array_buffer_constructor);
        let uint8_ctor = rt.native_function(Some("Uint8Array"), uint8_array_constructor);
        let int32_ctor = rt.native_function(Some("Int32Array"), int32_array_constructor);
        let float64_ctor = rt.native_function(Some("Float64Array"), float64_array_constructor);
        let data_view_ctor = rt.native_function(Some("DataView"), data_view_constructor);
        rt.set_prop(global, "Object", Value::Obj(object_ctor));
        rt.set_prop(global, "Array", Value::Obj(array_ctor));
        rt.set_prop(global, "ArrayBuffer", Value::Obj(array_buffer_ctor));
        rt.set_prop(global, "Uint8Array", Value::Obj(uint8_ctor));
        rt.set_prop(global, "Int32Array", Value::Obj(int32_ctor));
        rt.set_prop(global, "Float64Array", Value::Obj(float64_ctor));
        rt.set_prop(global, "DataView", Value::Obj(data_view_ctor));
        rt.set_prop(global, "Function", Value::Obj(function_ctor));
        rt.set_prop(global, "String", Value::Obj(string_ctor));
        rt.set_prop(global, "Number", Value::Obj(number_ctor));
        rt.set_prop(global, "Math", Value::Obj(math));
        rt.set_prop(global, "isFinite", Value::Obj(is_finite));
        rt.set_prop(global, "isNaN", Value::Obj(is_nan));
        rt.set_prop(global, "parseInt", Value::Obj(parse_int_fn));
        rt.set_prop(global, "parseFloat", Value::Obj(parse_float_fn));
        rt.set_prop(global, "encodeURIComponent", Value::Obj(encode_uri_component));
        rt.set_prop(global, "decodeURIComponent", Value::Obj(decode_uri_component));
        rt.set_prop(global, "encodeURI", Value::Obj(encode_uri));
        rt.set_prop(global, "decodeURI", Value::Obj(decode_uri));
        rt.set_prop(global, "Error", Value::Obj(error_ctor));
        rt.set_prop(global, "RegExp", Value::Obj(regexp_ctor));
        rt.set_prop(global, "Map", Value::Obj(map_ctor));
        rt.set_prop(global, "Set", Value::Obj(set_ctor));
        rt.set_prop(global, "WeakMap", Value::Obj(weakmap_ctor));
        rt.set_prop(global, "WeakSet", Value::Obj(weakset_ctor));
        rt.set_prop(global, "Symbol", Value::Obj(symbol_ctor));
        rt.set_prop(global, "BigInt", Value::Obj(bigint_ctor));
        rt.set_prop(global, "Promise", Value::Obj(promise_ctor));
        rt.set_prop(global, "Date", Value::Obj(date_ctor));
        rt.set_prop(global, "console", Value::Obj(console));
        rt.set_prop(global, "JSON", Value::Obj(json));
        rt
    }

    /// Backend name for the seam.
    pub fn name(&self) -> &str {
        "jawnjs"
    }

    /// Backend version.
    pub fn version(&self) -> &str {
        env!("CARGO_PKG_VERSION")
    }

    /// Capability/feature report for diagnostics and the engine seam.
    pub fn features(&self) -> Vec<&'static str> {
        vec![
            "parser",
            "interpreter",
            "objects",
            "arrays",
            "functions",
            "exceptions",
            "promises",
            "host-abi",
            "conformance",
            "heap-budget",
            "time-budget",
            "threads",
            "console-drain",
            "inspect",
            "interrupt",
        ]
    }

    /// Override the per-eval instruction budget (tests/watchdog).
    pub fn set_max_steps(&mut self, max: u64) {
        self.max_steps = max;
    }

    /// Override the live heap-object budget (tests/host).
    pub fn set_max_heap_objects(&mut self, max: usize) {
        self.max_heap_objects = max.max(1);
    }

    pub fn max_heap_objects(&self) -> usize {
        self.max_heap_objects
    }

    /// Live heap objects allocated by the runtime.
    pub fn heap_objects(&self) -> usize {
        self.heap.len().saturating_sub(self.free_list.len())
    }

    /// Cap the estimated live heap bytes (0 = unlimited).
    pub fn set_max_heap_bytes(&mut self, max: usize) {
        self.max_heap_bytes = max;
    }

    pub fn max_heap_bytes(&self) -> usize {
        self.max_heap_bytes
    }

    /// Estimated bytes held by live heap objects, properties, arrays and strings.
    pub fn heap_bytes(&self) -> usize {
        let mut total = 0usize;
        for object in &self.heap {
            let object = object.lock().unwrap_or_else(|p| p.into_inner());
            if matches!(object.kind, ObjKind::Free) {
                continue;
            }
            total += 64;
            total += match &object.kind {
                ObjKind::Array(elements) => elements.len() * 16,
                ObjKind::Map(entries) => entries.len() * 32,
                ObjKind::Set(items) => items.len() * 16,
                ObjKind::WeakMap(entries) => entries.len() * 32,
                ObjKind::WeakSet(items) => items.len() * 16,
                ObjKind::Generator(_) => 256,
                ObjKind::ArrayBuffer(bytes) => bytes.len(),
                ObjKind::TypedArray { length, .. } => *length * 16,
                ObjKind::DataView { byte_length, .. } => *byte_length,
                ObjKind::Function { name, .. } => name.as_ref().map(|n| n.len()).unwrap_or(0),
                _ => 0,
            };
            for (key, value) in &object.props {
                total += key.len() + 16 + value_heap_bytes(value);
            }
            total += object.accessors.len() * 16;
        }
        total
    }

    /// Heap slot vector length and capacity (diagnostics).
    pub fn heap_slots(&self) -> (usize, usize) {
        (self.heap.len(), self.heap.capacity())
    }

    pub fn gc_collections(&self) -> u64 {
        self.gc_collections
    }

    pub fn gc_reclaimed(&self) -> usize {
        self.gc_reclaimed
    }

    /// Bounded mark/sweep pass. Functions and promises are conservative roots
    /// because native closures can hold opaque object ids; plain objects,
    /// arrays, buffers and views are reclaimed when no live root reaches them.
    pub fn collect_garbage(&mut self) -> usize {
        let len = self.heap.len();
        let mut marked = vec![false; len];
        let mut objects: Vec<ObjId> = Vec::new();
        let mut envs: Vec<Arc<Mutex<Env>>> = Vec::new();
        let mut env_seen: HashSet<usize> = HashSet::new();
        for id in [
            self.global_obj,
            self.function_proto,
            self.promise_proto,
            self.object_proto,
            self.date_proto,
            self.error_proto,
        ] {
            if id.0 < len {
                objects.push(id);
            }
        }
        objects.extend(self.error_protos.values().copied());
        for value in self.global_env.lock().unwrap_or_else(|p| p.into_inner()).vars.values() {
            if let Value::Obj(id) = value {
                objects.push(*id);
            }
        }
        envs.push(self.global_env.clone());
        // Native closures with opaque Rust state root themselves via
        // native_root until their state is consumed (release_native_root);
        // user closures are traced through their captured env when marked.
        for (index, object) in self.heap.iter().enumerate() {
            if object.lock().unwrap_or_else(|p| p.into_inner()).native_root {
                objects.push(ObjId(index));
            }
        }
        for job in &self.jobs {
            for value in [&job.callback, &job.argument] {
                if let Value::Obj(id) = value {
                    objects.push(*id);
                }
            }
            if let Some(id) = job.derived {
                objects.push(ObjId(id.0));
            }
        }
        for record in self.modules.values() {
            objects.push(record.namespace);
            envs.push(record.env.clone());
        }
        for brand in self.private_brands.values() {
            for value in brand.props.values() {
                if let Value::Obj(id) = value {
                    objects.push(*id);
                }
            }
            for accessor in brand.accessors.values() {
                if let Some(get) = accessor.get {
                    objects.push(get);
                }
                if let Some(set) = accessor.set {
                    objects.push(set);
                }
            }
        }
        for id in &self.call_stack {
            objects.push(*id);
        }
        // Suspended async/yield frames: their call envs and captured
        // locals live only inside opaque CPS continuations (jobs 00000636
        // (c), 00000643); the registry holds them until resume or drop.
        {
            let roots = self
                .suspended_roots
                .lock()
                .unwrap_or_else(|p| p.into_inner());
            for (_, root_envs, root_values) in roots.iter() {
                envs.extend(root_envs.iter().cloned());
                for value in root_values {
                    if let Value::Obj(id) = value {
                        objects.push(*id);
                    }
                }
            }
        }
        // Queued thread tasks and the last thread outcome hold Values that
        // are otherwise unreachable from the heap (job 00000636 (b)).
        if let Some(controls) = &self.thread_controls {
            let controls = controls.lock().unwrap_or_else(|p| p.into_inner());
            for control in controls.iter() {
                for value in control.gc_root_values() {
                    if let Value::Obj(id) = value {
                        objects.push(id);
                    }
                }
            }
        }
        loop {
            while let Some(id) = objects.pop() {
                if id.0 >= len || marked[id.0] {
                    continue;
                }
                marked[id.0] = true;
                let object = self.heap[id.0].lock().unwrap_or_else(|p| p.into_inner());
                if let Some(proto) = object.prototype {
                    objects.push(proto);
                }
                for value in object.props.values() {
                    if let Value::Obj(child) = value {
                        objects.push(*child);
                    }
                }
                for accessor in object.accessors.values() {
                    if let Some(get) = accessor.get {
                        objects.push(get);
                    }
                    if let Some(set) = accessor.set {
                        objects.push(set);
                    }
                }
                for captured in &object.native_captures {
                    objects.push(*captured);
                }
                match &object.kind {
                    ObjKind::Array(elements) | ObjKind::Set(elements) => {
                        for value in elements {
                            if let Value::Obj(child) = value {
                                objects.push(*child);
                            }
                        }
                    }
                    ObjKind::WeakSet(elements) => {
                        for child in elements {
                            objects.push(*child);
                        }
                    }
                    ObjKind::WeakMap(entries) => {
                        for (key, value) in entries {
                            objects.push(*key);
                            if let Value::Obj(child) = value {
                                objects.push(*child);
                            }
                        }
                    }
                    ObjKind::Map(entries) => {
                        for (key, value) in entries {
                            for value in [key, value] {
                                if let Value::Obj(child) = value {
                                    objects.push(*child);
                                }
                            }
                        }
                    }
                    ObjKind::TypedArray { buffer, .. } | ObjKind::DataView { buffer, .. } => {
                        objects.push(*buffer);
                    }
                    ObjKind::Function { f: Func::User(user), .. } => {
                        envs.push(user.env.clone());
                    }
                    ObjKind::Promise(PromiseState::Fulfilled(value))
                    | ObjKind::Promise(PromiseState::Rejected(value)) => {
                        if let Value::Obj(child) = value {
                            objects.push(*child);
                        }
                    }
                    ObjKind::Promise(PromiseState::Pending { reactions }) => {
                        for reaction in reactions {
                            for value in [&reaction.on_fulfilled, &reaction.on_rejected] {
                                if let Value::Obj(child) = value {
                                    objects.push(*child);
                                }
                            }
                            if let Some(derived) = reaction.derived {
                                objects.push(ObjId(derived.0));
                            }
                        }
                    }
                    _ => {}
                }
            }
            while let Some(env) = envs.pop() {
                let ptr = Arc::as_ptr(&env) as usize;
                if !env_seen.insert(ptr) {
                    continue;
                }
                let (values, parent) = {
                    let scope = env.lock().unwrap_or_else(|p| p.into_inner());
                    (scope.vars.values().cloned().collect::<Vec<_>>(), scope.parent.clone())
                };
                for value in values {
                    if let Value::Obj(id) = value {
                        objects.push(id);
                    }
                }
                if let Some(parent) = parent {
                    envs.push(parent);
                }
            }
            if objects.is_empty() && envs.is_empty() {
                break;
            }
        }
        let mut reclaimed = 0usize;
        for index in 0..len {
            if marked[index] {
                continue;
            }
            let mut object = self.heap[index].lock().unwrap_or_else(|p| p.into_inner());
            if matches!(object.kind, ObjKind::Free) {
                continue;
            }
            object.kind = ObjKind::Free;
            object.props.clear();
            object.accessors.clear();
            object.prototype = None;
            object.promise_handled = false;
            object.native_captures.clear();
            object.native_root = false;
            self.free_list.push(index);
            reclaimed += 1;
        }
        self.rejected_promises.retain(|id| {
            id.0 >= len
                || !matches!(
                    self.heap[id.0].lock().unwrap_or_else(|p| p.into_inner()).kind,
                    ObjKind::Free
                )
        });
        self.gc_collections += 1;
        self.gc_reclaimed += reclaimed;
        // A peak (a load-time closure storm) leaves the slot Vec grown well
        // past its live set; each slot holds a 240-byte ObjectData. Return the
        // slack after a full sweep (job 00000418).
        if self.heap.len() > 4096
            && self.heap.capacity() > self.heap.len().saturating_add(self.heap.len() / 3)
        {
            self.heap.shrink_to_fit();
        }
        reclaimed
    }

    /// Wall-clock budget for one script turn; 0 means unlimited.
    pub fn set_max_time_ms(&mut self, max: u64) {
        self.max_time_ms = max;
    }

    pub fn max_time_ms(&self) -> u64 {
        self.max_time_ms
    }

    /// Shared interrupt flag another thread can set to stop the current eval.
    pub fn interrupt_handle(&self) -> Arc<AtomicBool> {
        Arc::clone(&self.eval_interrupt)
    }

    /// Request cooperative interruption of the running eval (A4.10.0).
    pub fn interrupt(&self) {
        self.eval_interrupt.store(true, Ordering::SeqCst);
    }

    /// Clear a pending interrupt (eval and drain_jobs also clear it at start).
    pub fn clear_interrupt(&self) {
        self.eval_interrupt.store(false, Ordering::SeqCst);
    }

    pub fn is_interrupted(&self) -> bool {
        self.eval_interrupt.load(Ordering::SeqCst)
    }

    /// Fix the clock `Date` reads (tests and the house clock seam).
    pub fn set_clock_ms(&mut self, epoch_ms: u64) {
        self.clock_ms = Some(epoch_ms);
    }

    /// Return `Date` to the system clock.
    pub fn clear_clock_ms(&mut self) {
        self.clock_ms = None;
    }

    /// Current epoch milliseconds for `Date.now`/`new Date()`.
    pub fn clock_now_ms(&self) -> u64 {
        self.clock_ms.unwrap_or_else(system_now_ms)
    }

    /// Define or replace a global value (A4.0 seam extension).
    pub fn define_global(&mut self, name: &str, value: Value) {
        self.global_env
            .lock().unwrap_or_else(|p| p.into_inner())
            .vars
            .insert(name.to_string(), value.clone());
        self.set_prop(self.global_obj, name, value);
    }

    /// Read a global value.
    pub fn get_global(&self, name: &str) -> Value {
        self.lookup_ident(&self.global_env, name)
    }

    /// Read a property from a value, invoking accessors and walking the
    /// prototype chain.
    pub fn get_property(&mut self, value: &Value, key: &str) -> Result<Value, JsError> {
        match value {
            Value::Obj(_) => self
                .read_member(value.clone(), key)
                .map_err(|signal| self.signal_to_error(signal)),
            Value::Str(text) => match key {
                "length" => Ok(Value::Num(text.chars().count() as f64)),
                _ => Ok(Value::Undefined),
            },
            _ => Ok(Value::Undefined),
        }
    }

    /// Set a property on an object value.
    pub fn set_property(
        &mut self,
        value: &Value,
        key: &str,
        new_value: Value,
    ) -> Result<(), JsError> {
        match value {
            Value::Obj(_) => self
                .write_member(value.clone(), key, new_value)
                .map_err(|signal| self.signal_to_error(signal)),
            _ => Err(JsError::with_name(
                "TypeError",
                "set_property target is not an object",
            )),
        }
    }

    /// Call a method on a value with the value as its receiver.
    pub fn call_method(
        &mut self,
        value: &Value,
        key: &str,
        args: &[Value],
    ) -> Result<Value, JsError> {
        let result = (|| -> Result<Value, Signal> {
            if let Value::Obj(id) = value {
                let own = self.read_member(value.clone(), key)?;
                if self.is_function(&own) {
                    return self.call_value(own, value.clone(), args, false);
                }
                match self.kind_tag(*id) {
                    "array" => return self.call_array_method(*id, key, args),
                    "promise" => return self.call_promise_method(*id, key, args),
                    "regexp" => return self.call_regexp_method(*id, key, args),
                    "map" => return self.call_map_method(*id, key, args),
                    "set" => return self.call_set_method(*id, key, args),
                    "typed" => return self.call_typed_method(*id, key, args),
                    "dataview" => return self.call_dataview_method(*id, key, args),
                    _ => {}
                }
                return Err(Signal::Throw(
                    self.error_value("TypeError", &format!("{key} is not a function")),
                ));
            }
            if let Value::Str(text) = value {
                return self.call_string_method(text, key, args);
            }
            if let Value::Num(n) = value {
                return self.call_number_method(*n, key, args);
            }
            Err(Signal::Throw(self.error_value(
                "TypeError",
                &format!("method call '{key}' on a non-object"),
            )))
        })();
        result.map_err(|signal| self.signal_to_error(signal))
    }

    /// A deterministic 0..1 random number for `Math.random()` (job 00000072).
    /// The runtime seeds once per instance; `seed_random` pins tests.
    fn next_random(&mut self) -> f64 {
        let mut x = self.rng_state;
        x ^= x >> 12;
        x ^= x << 25;
        x ^= x >> 27;
        self.rng_state = x;
        let bits = x.wrapping_mul(0x2545_F491_4F6C_DD1D);
        ((bits >> 11) as f64) / ((1u64 << 53) as f64)
    }

    /// Lines written through `console.log`/`info`/`warn`/`error`/`debug`.
    pub fn console_lines(&self) -> &[String] {
        &self.console_lines
    }

    /// The level of each line in [`Runtime::console_lines`], in the same order.
    pub fn console_levels(&self) -> &[ConsoleLevel] {
        &self.console_levels
    }

    /// Lines dropped after the configured console line cap (A4.10.0).
    pub fn console_dropped(&self) -> usize {
        self.console_dropped
    }

    /// Cap retained console lines and bytes per line.
    pub fn set_console_limits(&mut self, max_lines: usize, max_line_bytes: usize) {
        self.max_console_lines = max_lines.max(1);
        self.max_console_line_bytes = max_line_bytes.max(1);
        while self.console_lines.len() > self.max_console_lines {
            self.console_lines.remove(0);
            self.console_levels.remove(0);
            self.console_dropped += 1;
        }
    }

    /// Drain console lines with their levels (a REPL calls this after eval).
    pub fn take_console_entries(&mut self) -> Vec<ConsoleLine> {
        let lines = std::mem::take(&mut self.console_lines);
        let levels = std::mem::take(&mut self.console_levels);
        lines
            .into_iter()
            .zip(levels.into_iter().chain(std::iter::repeat(ConsoleLevel::Log)))
            .map(|(text, level)| ConsoleLine { level, text })
            .collect()
    }

    /// Drain console lines without levels.
    pub fn take_console_lines(&mut self) -> Vec<String> {
        self.console_levels.clear();
        std::mem::take(&mut self.console_lines)
    }

    /// Clear retained console lines and reset the dropped count.
    pub fn clear_console_lines(&mut self) {
        self.console_lines.clear();
        self.console_levels.clear();
        self.console_dropped = 0;
    }

    /// Admit (or withdraw) the in-page JS console host (A4.10.3): only a
    /// first-party page on its own origin gets `__jawn_console_eval` and
    /// `__jawn_console_reset`.
    pub fn set_console_admission(&mut self, admitted: bool) {
        self.console_admitted = admitted;
        if admitted {
            let eval_host = self.native_function(Some("__jawn_console_eval"), console_eval_host);
            self.set_prop(self.global_obj, "__jawn_console_eval", Value::Obj(eval_host));
            let reset_host = self.native_function(Some("__jawn_console_reset"), console_reset_host);
            self.set_prop(self.global_obj, "__jawn_console_reset", Value::Obj(reset_host));
        }
        else {
            self.console_buffer.clear();
            self.set_prop(self.global_obj, "__jawn_console_eval", Value::Undefined);
            self.set_prop(self.global_obj, "__jawn_console_reset", Value::Undefined);
        }
    }

    pub fn console_admitted(&self) -> bool {
        self.console_admitted
    }

    /// The pending multi-line console input (A4.10.3).
    pub fn console_buffer(&self) -> &str {
        &self.console_buffer
    }

    fn console_eval_line(&mut self, line: &str) -> String {
        let mut candidate = if self.console_buffer.is_empty() {
            String::new()
        }
        else {
            let mut pending = std::mem::take(&mut self.console_buffer);
            pending.push('\n');
            pending
        };
        candidate.push_str(line);
        if candidate.trim().is_empty() {
            self.console_buffer.clear();
            return console_result_json(true, false, None, &[], 0, None);
        }
        if candidate.len() > CONSOLE_MAX_INPUT_BYTES {
            self.console_buffer.clear();
            let (entries, dropped) = self.console_drain_entries();
            let message = format!("input is longer than {CONSOLE_MAX_INPUT_BYTES} bytes");
            return console_result_json(
                false,
                false,
                None,
                &entries,
                dropped,
                Some(("Error", &message, None, None)),
            );
        }
        let result = self.eval(&candidate);
        let (entries, dropped) = self.console_drain_entries();
        match result {
            Ok(value) => {
                self.console_buffer.clear();
                let inspected = self.inspect(&value);
                console_result_json(true, false, Some(&inspected), &entries, dropped, None)
            }
            Err(error) if error.is_incomplete() => {
                self.console_buffer = candidate;
                console_result_json(false, true, None, &entries, dropped, None)
            }
            Err(error) => {
                self.console_buffer.clear();
                console_result_json(
                    false,
                    false,
                    None,
                    &entries,
                    dropped,
                    Some((&error.name, &error.message, error.line, error.column)),
                )
            }
        }
    }

    fn console_drain_entries(&mut self) -> (Vec<ConsoleLine>, usize) {
        let entries = self.take_console_entries();
        let dropped = self.console_dropped();
        if dropped > 0 {
            self.clear_console_lines();
        }
        (entries, dropped)
    }

    fn push_console_line(&mut self, level: ConsoleLevel, text: String) {
        let text = truncate_text(&text, self.max_console_line_bytes);
        if self.console_lines.len() >= self.max_console_lines {
            self.console_lines.remove(0);
            self.console_levels.remove(0);
            self.console_dropped += 1;
        }
        self.console_lines.push(text);
        self.console_levels.push(level);
    }

    /// Inspect a value the way a console prints it, bounded to defaults.
    pub fn inspect(&self, value: &Value) -> String {
        self.inspect_with_limits(value, INSPECT_MAX_DEPTH, INSPECT_MAX_ITEMS, INSPECT_MAX_CHARS)
    }

    /// Inspect a value with explicit depth, item and character caps.
    pub fn inspect_with_limits(
        &self,
        value: &Value,
        max_depth: usize,
        max_items: usize,
        max_chars: usize,
    ) -> String {
        let mut state = InspectState {
            seen: HashSet::new(),
            max_depth,
            max_items,
            max_chars,
            truncated: false,
        };
        let mut out = String::new();
        self.inspect_value(value, 0, &mut state, &mut out);
        if state.truncated && !out.ends_with('…') {
            out.push('…');
        }
        out
    }

    fn inspect_value(
        &self,
        value: &Value,
        depth: usize,
        state: &mut InspectState,
        out: &mut String,
    ) {
        if state.truncated {
            return;
        }
        match value {
            Value::Undefined => inspect_append(state, out, "undefined"),
            Value::Null => inspect_append(state, out, "null"),
            Value::Bool(true) => inspect_append(state, out, "true"),
            Value::Bool(false) => inspect_append(state, out, "false"),
            Value::Num(n) => inspect_append(state, out, &format_num(*n)),
            Value::Str(text) => inspect_append(state, out, &quote_string(text)),
            Value::BigInt(n) => inspect_append(state, out, &format!("{n}n")),
            Value::Symbol(_, description) => {
                inspect_append(state, out, &format!("Symbol({description})"))
            }
            Value::Obj(id) => self.inspect_object(*id, depth, state, out),
        }
    }

    fn inspect_object(
        &self,
        id: ObjId,
        depth: usize,
        state: &mut InspectState,
        out: &mut String,
    ) {
        if state.truncated {
            return;
        }
        let Some(slot) = self.heap.get(id.0) else {
            inspect_append(state, out, "[object]");
            return;
        };
        if state.seen.contains(&id.0) {
            inspect_append(state, out, "[Circular]");
            return;
        }
        let object = slot.lock().unwrap_or_else(|poison| poison.into_inner());
        if matches!(object.kind, ObjKind::Free) {
            inspect_append(state, out, "undefined");
            return;
        }
        if depth >= state.max_depth {
            let tag = match &object.kind {
                ObjKind::Array(_) => "[Array]",
                ObjKind::Function { .. } => "[Function]",
                ObjKind::Map(_) => "[Map]",
                ObjKind::Set(_) => "[Set]",
                ObjKind::RegExp(_) => "[RegExp]",
                ObjKind::Date(_) => "[Date]",
                ObjKind::Promise(_) => "[Promise]",
                ObjKind::Error => "[Error]",
                ObjKind::Global => "[Global]",
                _ => "[Object]",
            };
            inspect_append(state, out, tag);
            return;
        }
        state.seen.insert(id.0);
        match &object.kind {
            ObjKind::Function { name, .. } => {
                let label = match name {
                    Some(name) if !name.is_empty() => format!("[Function: {name}]"),
                    _ => "[Function (anonymous)]".to_string(),
                };
                inspect_append(state, out, &label);
            }
            ObjKind::Array(elements) => {
                inspect_append(state, out, "[");
                for (index, item) in elements.iter().enumerate() {
                    if index >= state.max_items {
                        inspect_append(state, out, ", …");
                        break;
                    }
                    if index > 0 {
                        inspect_append(state, out, ", ");
                    }
                    self.inspect_value(item, depth + 1, state, out);
                    if state.truncated {
                        break;
                    }
                }
                inspect_append(state, out, "]");
            }
            ObjKind::Map(entries) => self.inspect_entries("Map", entries, depth, state, out),
            ObjKind::Set(items) => {
                inspect_append(state, out, &format!("Set({})", items.len()));
                if items.is_empty() {
                    inspect_append(state, out, " {}");
                } else {
                    inspect_append(state, out, " { ");
                    for (index, item) in items.iter().enumerate() {
                        if index >= state.max_items {
                            inspect_append(state, out, ", …");
                            break;
                        }
                        if index > 0 {
                            inspect_append(state, out, ", ");
                        }
                        self.inspect_value(item, depth + 1, state, out);
                        if state.truncated {
                            break;
                        }
                    }
                    inspect_append(state, out, " }");
                }
            }
            ObjKind::WeakMap(entries) => {
                inspect_append(state, out, &format!("WeakMap({})", entries.len()));
                if entries.is_empty() {
                    inspect_append(state, out, " {}");
                } else {
                    inspect_append(state, out, " { ");
                    for (index, (key, value)) in entries.iter().enumerate() {
                        if index >= state.max_items {
                            inspect_append(state, out, ", …");
                            break;
                        }
                        if index > 0 {
                            inspect_append(state, out, ", ");
                        }
                        self.inspect_value(&Value::Obj(*key), depth + 1, state, out);
                        if state.truncated {
                            break;
                        }
                        inspect_append(state, out, " => ");
                        self.inspect_value(value, depth + 1, state, out);
                        if state.truncated {
                            break;
                        }
                    }
                    inspect_append(state, out, " }");
                }
            }
            ObjKind::WeakSet(items) => {
                inspect_append(state, out, &format!("WeakSet({})", items.len()));
                if items.is_empty() {
                    inspect_append(state, out, " {}");
                } else {
                    inspect_append(state, out, " { ");
                    for (index, item) in items.iter().enumerate() {
                        if index >= state.max_items {
                            inspect_append(state, out, ", …");
                            break;
                        }
                        if index > 0 {
                            inspect_append(state, out, ", ");
                        }
                        self.inspect_value(&Value::Obj(*item), depth + 1, state, out);
                        if state.truncated {
                            break;
                        }
                    }
                    inspect_append(state, out, " }");
                }
            }
            ObjKind::Error => {
                let name = object
                    .props
                    .get("name")
                    .map(display_value)
                    .unwrap_or_else(|| "Error".to_string());
                let message = object.props.get("message").map(display_value);
                let label = match message {
                    Some(message) if !message.is_empty() => format!("{name}: {message}"),
                    _ => name,
                };
                inspect_append(state, out, &label);
            }
            ObjKind::Promise(PromiseState::Pending { .. }) => {
                inspect_append(state, out, "Promise { <pending> }");
            }
            ObjKind::Promise(PromiseState::Fulfilled(value)) => {
                inspect_append(state, out, "Promise { ");
                self.inspect_value(value, depth + 1, state, out);
                inspect_append(state, out, " }");
            }
            ObjKind::Promise(PromiseState::Rejected(value)) => {
                inspect_append(state, out, "Promise { <rejected> ");
                self.inspect_value(value, depth + 1, state, out);
                inspect_append(state, out, " }");
            }
            ObjKind::RegExp(regex) => {
                let flags = regex.flags();
                let mut text = format!("/{}/", regex.source());
                if flags.global {
                    text.push('g');
                }
                if flags.ignore_case {
                    text.push('i');
                }
                if flags.multiline {
                    text.push('m');
                }
                if flags.dot_all {
                    text.push('s');
                }
                inspect_append(state, out, &text);
            }
            ObjKind::Date(ms) => {
                inspect_append(state, out, &format!("Date({})", iso_from_ms(*ms)));
            }
            ObjKind::ArrayBuffer(bytes) => {
                inspect_append(state, out, &format!("ArrayBuffer({})", bytes.len()));
            }
            ObjKind::TypedArray {
                kind,
                buffer,
                byte_offset,
                length,
            } => {
                let label = match kind {
                    TypedKind::Uint8 => "Uint8Array",
                    TypedKind::Int32 => "Int32Array",
                    TypedKind::Float64 => "Float64Array",
                };
                inspect_append(state, out, &format!("{label}({length}) ["));
                for index in 0..*length {
                    if index >= state.max_items {
                        inspect_append(state, out, ", …");
                        break;
                    }
                    if index > 0 {
                        inspect_append(state, out, ", ");
                    }
                    let value = self.typed_get(*kind, *buffer, *byte_offset, *length, index);
                    self.inspect_value(&value, depth + 1, state, out);
                    if state.truncated {
                        break;
                    }
                }
                inspect_append(state, out, "]");
            }
            ObjKind::DataView { byte_length, .. } => {
                inspect_append(state, out, &format!("DataView({byte_length})"));
            }
            ObjKind::Generator(generator) => {
                inspect_append(
                    state,
                    out,
                    &format!("Generator {{ done: {} }}", generator.done),
                );
            }
            ObjKind::Object | ObjKind::Global => {
                self.inspect_properties(&object, depth, state, out);
            }
            ObjKind::Free => inspect_append(state, out, "undefined"),
        }
        state.seen.remove(&id.0);
    }

    fn inspect_entries(
        &self,
        label: &str,
        entries: &[(Value, Value)],
        depth: usize,
        state: &mut InspectState,
        out: &mut String,
    ) {
        inspect_append(state, out, &format!("{label}({})", entries.len()));
        if entries.is_empty() {
            inspect_append(state, out, " {}");
            return;
        }
        inspect_append(state, out, " { ");
        for (index, (key, value)) in entries.iter().enumerate() {
            if index >= state.max_items {
                inspect_append(state, out, ", …");
                break;
            }
            if index > 0 {
                inspect_append(state, out, ", ");
            }
            self.inspect_value(key, depth + 1, state, out);
            if state.truncated {
                break;
            }
            inspect_append(state, out, " => ");
            self.inspect_value(value, depth + 1, state, out);
            if state.truncated {
                break;
            }
        }
        inspect_append(state, out, " }");
    }

    fn inspect_properties(
        &self,
        object: &ObjectData,
        depth: usize,
        state: &mut InspectState,
        out: &mut String,
    ) {
        inspect_append(state, out, "{");
        let mut shown = 0usize;
        let mut any = false;
        for (key, value) in &object.props {
            if shown >= state.max_items {
                inspect_append(state, out, ", …");
                any = true;
                break;
            }
            if any {
                inspect_append(state, out, ", ");
            } else {
                inspect_append(state, out, " ");
                any = true;
            }
            inspect_append(state, out, &property_label(key));
            inspect_append(state, out, ": ");
            self.inspect_value(value, depth + 1, state, out);
            shown += 1;
            if state.truncated {
                break;
            }
        }
        for (key, accessor) in &object.accessors {
            if shown >= state.max_items {
                if any {
                    inspect_append(state, out, ", …");
                }
                any = true;
                break;
            }
            if any {
                inspect_append(state, out, ", ");
            } else {
                inspect_append(state, out, " ");
                any = true;
            }
            inspect_append(state, out, &property_label(key));
            inspect_append(state, out, ": ");
            let label = match (accessor.get.is_some(), accessor.set.is_some()) {
                (true, true) => "[Getter/Setter]",
                (true, false) => "[Getter]",
                (false, true) => "[Setter]",
                (false, false) => "[Accessor]",
            };
            inspect_append(state, out, label);
            shown += 1;
        }
        if any {
            inspect_append(state, out, " }");
        } else {
            inspect_append(state, out, "}");
        }
    }

    // ----- heap ---------------------------------------------------------

    fn alloc(&mut self, kind: ObjKind) -> ObjId {
        let link_to_function = matches!(&kind, ObjKind::Function { .. })
            && self.function_proto.0 != usize::MAX;
        let link_to_promise = matches!(&kind, ObjKind::Promise(_))
            && self.promise_proto.0 != usize::MAX;
        let link_to_date = matches!(&kind, ObjKind::Date(_)) && self.date_proto.0 != usize::MAX;
        let link_to_array = matches!(&kind, ObjKind::Array(_)) && self.array_proto.0 != usize::MAX;
        let link_to_object = matches!(
            &kind,
            ObjKind::Object
                | ObjKind::Array(_)
                | ObjKind::Function { .. }
                | ObjKind::Error
                | ObjKind::Promise(_)
                | ObjKind::RegExp(_)
                | ObjKind::Map(_)
                | ObjKind::Set(_)
                | ObjKind::WeakMap(_)
                | ObjKind::WeakSet(_)
                | ObjKind::Generator(_)
                | ObjKind::Date(_)
                | ObjKind::ArrayBuffer(_)
                | ObjKind::TypedArray { .. }
                | ObjKind::DataView { .. }
        ) && self.object_proto.0 != usize::MAX;
        let id = if let Some(index) = self.free_list.pop() {
            ObjId(index)
        } else {
            let id = ObjId(self.heap.len());
            self.heap.push(Mutex::new(ObjectData {
                kind: ObjKind::Free,
                props: BTreeMap::new(),
                accessors: BTreeMap::new(),
                prototype: None,
                promise_handled: false,
                frozen: false,
                sealed: false,
                private_props: BTreeMap::new(),
                private_accessors: BTreeMap::new(),
                private_brands: Vec::new(),
                native_captures: Vec::new(),
                native_root: false,
            }));
            id
        };
        *self.heap[id.0].lock().unwrap_or_else(|p| p.into_inner()) = ObjectData {
            kind,
            props: BTreeMap::new(),
            accessors: BTreeMap::new(),
            prototype: None,
            promise_handled: false,
            frozen: false,
            sealed: false,
            private_props: BTreeMap::new(),
            private_accessors: BTreeMap::new(),
            private_brands: Vec::new(),
            native_captures: Vec::new(),
            native_root: false,
        };
        if link_to_function {
            self.heap[id.0].lock().unwrap_or_else(|p| p.into_inner()).prototype = Some(self.function_proto);
        } else if link_to_promise {
            self.heap[id.0].lock().unwrap_or_else(|p| p.into_inner()).prototype = Some(self.promise_proto);
        } else if link_to_array {
            self.heap[id.0].lock().unwrap_or_else(|p| p.into_inner()).prototype = Some(self.array_proto);
        } else if link_to_date {
            self.heap[id.0].lock().unwrap_or_else(|p| p.into_inner()).prototype = Some(self.date_proto);
        } else if link_to_object {
            self.heap[id.0].lock().unwrap_or_else(|p| p.into_inner()).prototype = Some(self.object_proto);
        }
        id
    }

    fn has_own_property(&self, id: ObjId, key: &str) -> bool {
        let object = self.heap[id.0].lock().unwrap_or_else(|p| p.into_inner());
        if object.props.contains_key(key) || object.accessors.contains_key(key) {
            return true;
        }
        match &object.kind {
            ObjKind::Array(elements) => {
                key == "length"
                    || key
                        .parse::<usize>()
                        .map(|index| index < elements.len())
                        .unwrap_or(false)
            }
            ObjKind::Map(_) | ObjKind::Set(_) => key == "size",
            ObjKind::ArrayBuffer(_) => key == "byteLength",
            ObjKind::TypedArray { length, .. } => {
                key == "length"
                    || key == "byteLength"
                    || key == "byteOffset"
                    || key == "buffer"
                    || key
                        .parse::<usize>()
                        .map(|index| index < *length)
                        .unwrap_or(false)
            }
            ObjKind::DataView { .. } => {
                key == "byteLength" || key == "byteOffset" || key == "buffer"
            }
            _ => false,
        }
    }

    fn has_property(&self, id: ObjId, key: &str) -> bool {
        let mut current = Some(id);
        while let Some(cid) = current {
            let next = {
                let object = self.heap[cid.0].lock().unwrap_or_else(|p| p.into_inner());
                if object.props.contains_key(key) || object.accessors.contains_key(key) {
                    return true;
                }
                if let ObjKind::Array(elements) = &object.kind {
                    if key == "length"
                        || key
                            .parse::<usize>()
                            .map(|i| i < elements.len())
                            .unwrap_or(false)
                    {
                        return true;
                    }
                }
                object.prototype
            };
            current = next;
        }
        false
    }

    fn native_function<F>(
        &mut self,
        name: Option<&str>,
        f: F,
    ) -> ObjId
    where
        F: Fn(&mut Runtime, &[Value], Value, bool) -> Result<Value, Signal> + Send + Sync + 'static,
    {
        self.alloc(ObjKind::Function {
            f: Func::Native(Arc::new(f)),
            name: name.map(|s| s.to_string()),
        })
    }

    fn native_function_capturing<F>(
        &mut self,
        name: Option<&str>,
        captures: &[Value],
        f: F,
    ) -> ObjId
    where
        F: Fn(&mut Runtime, &[Value], Value, bool) -> Result<Value, Signal> + Send + Sync + 'static,
    {
        let id = self.native_function(name, f);
        self.record_native_captures(id, captures, false);
        id
    }

    /// Record the heap ids a native closure captured so the mark/sweep pass
    /// traces them; `root` keeps an opaque closure (hidden Rust state) alive.
    fn record_native_captures(&mut self, id: ObjId, captures: &[Value], root: bool) {
        let ids: Vec<ObjId> = captures
            .iter()
            .filter_map(|value| match value {
                Value::Obj(object) => Some(*object),
                _ => None,
            })
            .collect();
        if ids.is_empty() && !root {
            return;
        }
        let mut object = self.heap[id.0].lock().unwrap_or_else(|p| p.into_inner());
        if !ids.is_empty() {
            object.native_captures = ids;
        }
        if root {
            object.native_root = true;
        }
    }

    fn set_prop(&mut self, id: ObjId, key: &str, value: Value) {
        let typed = {
            let object = self.heap[id.0].lock().unwrap_or_else(|p| p.into_inner());
            match &object.kind {
                ObjKind::TypedArray { kind, buffer, byte_offset, length } => {
                    Some((*kind, *buffer, *byte_offset, *length))
                }
                _ => None,
            }
        };
        if let Some((kind, buffer, byte_offset, length)) = typed {
            if let Ok(index) = key.parse::<usize>() {
                if index < length {
                    self.typed_set(kind, buffer, byte_offset, length, index, &value);
                }
                return;
            }
            self.heap[id.0].lock().unwrap_or_else(|p| p.into_inner()).props.insert(key.to_string(), value);
            return;
        }
        let mut object = self.heap[id.0].lock().unwrap_or_else(|p| p.into_inner());
        match &mut object.kind {
            ObjKind::Array(elements) => {
                if let Ok(index) = key.parse::<usize>() {
                    while elements.len() <= index {
                        elements.push(Value::Undefined);
                    }
                    elements[index] = value;
                    return;
                }
                object.props.insert(key.to_string(), value);
            }
            _ => {
                object.props.insert(key.to_string(), value);
            }
        }
    }

    fn typed_get(
        &self,
        kind: TypedKind,
        buffer: ObjId,
        byte_offset: usize,
        length: usize,
        index: usize,
    ) -> Value {
        if index >= length {
            return Value::Undefined;
        }
        let start = byte_offset + index * kind.size();
        let object = self.heap[buffer.0].lock().unwrap_or_else(|p| p.into_inner());
        let ObjKind::ArrayBuffer(bytes) = &object.kind else {
            return Value::Undefined;
        };
        let slice = bytes.get(start..start + kind.size());
        let Some(slice) = slice else {
            return Value::Undefined;
        };
        match kind {
            TypedKind::Uint8 => Value::Num(slice[0] as f64),
            TypedKind::Int32 => Value::Num(i32::from_ne_bytes([slice[0], slice[1], slice[2], slice[3]]) as f64),
            TypedKind::Float64 => {
                let mut raw = [0u8; 8];
                raw.copy_from_slice(slice);
                Value::Num(f64::from_ne_bytes(raw))
            }
        }
    }

    fn typed_set(
        &mut self,
        kind: TypedKind,
        buffer: ObjId,
        byte_offset: usize,
        length: usize,
        index: usize,
        value: &Value,
    ) {
        if index >= length {
            return;
        }
        let start = byte_offset + index * kind.size();
        let number = to_number(value);
        let object = self.heap[buffer.0].lock().unwrap_or_else(|p| p.into_inner());
        if !matches!(object.kind, ObjKind::ArrayBuffer(_)) {
            return;
        }
        drop(object);
        let mut object = self.heap[buffer.0].lock().unwrap_or_else(|p| p.into_inner());
        if let ObjKind::ArrayBuffer(bytes) = &mut object.kind {
            let end = start + kind.size();
            if end > bytes.len() {
                return;
            }
            match kind {
                TypedKind::Uint8 => bytes[start] = (to_int32(value) & 0xff) as u8,
                TypedKind::Int32 => {
                    bytes[start..end].copy_from_slice(&to_int32(value).to_ne_bytes())
                }
                TypedKind::Float64 => {
                    bytes[start..end].copy_from_slice(&number.to_ne_bytes())
                }
            }
        }
    }

    fn get_prop(&self, id: ObjId, key: &str) -> Value {
        let object = self.heap[id.0].lock().unwrap_or_else(|p| p.into_inner());
        match &object.kind {
            ObjKind::Array(elements) => {
                if key == "length" {
                    return Value::Num(elements.len() as f64);
                }
                if let Ok(index) = key.parse::<usize>() {
                    return elements.get(index).cloned().unwrap_or(Value::Undefined);
                }
                object.props.get(key).cloned().unwrap_or(Value::Undefined)
            }
            ObjKind::Map(entries) => {
                if key == "size" {
                    return Value::Num(entries.len() as f64);
                }
                object.props.get(key).cloned().unwrap_or(Value::Undefined)
            }
            ObjKind::Set(items) => {
                if key == "size" {
                    return Value::Num(items.len() as f64);
                }
                object.props.get(key).cloned().unwrap_or(Value::Undefined)
            }
            ObjKind::ArrayBuffer(bytes) => {
                if key == "byteLength" {
                    return Value::Num(bytes.len() as f64);
                }
                object.props.get(key).cloned().unwrap_or(Value::Undefined)
            }
            ObjKind::TypedArray { kind, buffer, byte_offset, length } => match key {
                "length" => Value::Num(*length as f64),
                "byteLength" => Value::Num((*length * kind.size()) as f64),
                "byteOffset" => Value::Num(*byte_offset as f64),
                "buffer" => Value::Obj(*buffer),
                other => match other.parse::<usize>() {
                    Ok(index) => self.typed_get(*kind, *buffer, *byte_offset, *length, index),
                    Err(_) => object.props.get(other).cloned().unwrap_or(Value::Undefined),
                },
            },
            ObjKind::DataView { buffer, byte_offset, byte_length } => match key {
                "byteLength" => Value::Num(*byte_length as f64),
                "byteOffset" => Value::Num(*byte_offset as f64),
                "buffer" => Value::Obj(*buffer),
                other => object.props.get(other).cloned().unwrap_or(Value::Undefined),
            },
            _ => object.props.get(key).cloned().unwrap_or(Value::Undefined),
        }
    }

    fn kind_tag(&self, id: ObjId) -> &'static str {
        let object = self.heap[id.0].lock().unwrap_or_else(|p| p.into_inner());
        match object.kind {
            ObjKind::Object => "object",
            ObjKind::Array(_) => "array",
            ObjKind::Function { .. } => "function",
            ObjKind::Error => "error",
            ObjKind::Promise(_) => "promise",
            ObjKind::RegExp(_) => "regexp",
            ObjKind::Map(_) => "map",
            ObjKind::Set(_) => "set",
            ObjKind::WeakMap(_) => "weakmap",
            ObjKind::WeakSet(_) => "weakset",
            ObjKind::Generator(_) => "generator",
            ObjKind::Date(_) => "date",
            ObjKind::ArrayBuffer(_) => "arraybuffer",
            ObjKind::TypedArray { .. } => "typed",
            ObjKind::DataView { .. } => "dataview",
            ObjKind::Free => "free",
            ObjKind::Global => "global",
        }
    }

    fn is_function(&self, value: &Value) -> bool {
        if let Value::Obj(id) = value {
            let object = self.heap[id.0].lock().unwrap_or_else(|p| p.into_inner());
            matches!(object.kind, ObjKind::Function { .. })
        } else {
            false
        }
    }

    fn error_value(&mut self, kind: &str, message: &str) -> Value {
        let id = self.alloc(ObjKind::Error);
        if let Some(proto) = self
            .error_protos
            .get(kind)
            .copied()
            .or(Some(self.error_proto))
        {
            self.heap[id.0].lock().unwrap_or_else(|p| p.into_inner()).prototype = Some(proto);
        }
        self.set_prop(id, "name", Value::Str(kind.to_string()));
        self.set_prop(id, "message", Value::Str(message.to_string()));
        let stack = self.error_stack(kind, message);
        self.set_prop(id, "stack", Value::Str(stack));
        Value::Obj(id)
    }

    // ----- environments -------------------------------------------------

    fn child_env(parent: Arc<Mutex<Env>>) -> Arc<Mutex<Env>> {
        Arc::new(Mutex::new(Env {
            vars: BTreeMap::new(),
            parent: Some(parent),
            var_scope: false,
            imports: BTreeMap::new(),
            export_targets: BTreeMap::new(),
        }))
    }

    /// The environment a `var` binds in: the nearest function/module/global
    /// scope, skipping a `catch` block scope.
    fn var_env(env: &Arc<Mutex<Env>>) -> Arc<Mutex<Env>> {
        let mut current = env.clone();
        loop {
            let (is_var_scope, parent) = {
                let scope = current.lock().unwrap_or_else(|p| p.into_inner());
                (scope.var_scope, scope.parent.clone())
            };
            if is_var_scope {
                return current;
            }
            match parent {
                Some(next) => current = next,
                None => return current,
            }
        }
    }

    fn lookup_ident(&self, env: &Arc<Mutex<Env>>, name: &str) -> Value {
        let mut current = Some(env.clone());
        while let Some(e) = current {
            let (value, imported, parent) = {
                let scope = e.lock().unwrap_or_else(|p| p.into_inner());
                (
                    scope.vars.get(name).cloned(),
                    scope.imports.get(name).cloned(),
                    scope.parent.clone(),
                )
            };
            if let Some(value) = value {
                return value;
            }
            if let Some((namespace, export_name)) = imported {
                return self.get_prop(namespace, &export_name);
            }
            current = parent;
        }
        self.get_prop(self.global_obj, name)
    }

    fn assign_ident(&mut self, env: &Arc<Mutex<Env>>, name: &str, value: Value) {
        let mut current = Some(env.clone());
        while let Some(e) = current {
            let has = e.lock().unwrap_or_else(|p| p.into_inner()).vars.contains_key(name);
            if has {
                e.lock().unwrap_or_else(|p| p.into_inner()).vars.insert(name.to_string(), value.clone());
                let targets = e
                    .lock().unwrap_or_else(|p| p.into_inner())
                    .export_targets
                    .get(name)
                    .cloned()
                    .unwrap_or_default();
                for (namespace, export_name) in targets {
                    self.set_prop(namespace, &export_name, value.clone());
                }
                // A script-level `var` mirrored onto the global object keeps
                // that property in step when the bare identifier is assigned;
                // lexical globals are never mirrored so they stay off window
                // (job 00001167).
                if Arc::ptr_eq(&e, &self.global_env)
                    && self.has_own_property(self.global_obj, name)
                {
                    self.set_prop(self.global_obj, name, value.clone());
                }
                return;
            }
            let parent = e.lock().unwrap_or_else(|p| p.into_inner()).parent.clone();
            current = parent;
        }
        self.set_prop(self.global_obj, name, value);
    }

    // ----- host ABI -----------------------------------------------------

    /// Register a global host function callable from page script.
    pub fn define_host_function(
        &mut self,
        name: &str,
        func: Box<dyn FnMut(&[Value]) -> Result<Value, JsError> + Send>,
    ) -> Result<(), JsError> {
        let cb = Arc::new(Mutex::new(func));
        let native: NativeFn = Arc::new(move |rt, args, _this, _new| {
            let mut callback = cb.lock().unwrap_or_else(|p| p.into_inner());
            match callback(args) {
                Ok(value) => Ok(value),
                Err(error) => Err(Signal::Throw(rt.error_value("Error", &error.message))),
            }
        });
        let id = self.alloc(ObjKind::Function {
            f: Func::Native(native),
            name: Some(name.to_string()),
        });
        self.set_prop(self.global_obj, name, Value::Obj(id));
        Ok(())
    }

    /// Call a global function by name.
    pub fn call_global(&mut self, name: &str, args: &[Value]) -> Result<Value, JsError> {
        // A timer, animation frame or event dispatch is its own script turn:
        // reset the step counter so a long-lived page (the Guide companion's
        // paint loop) never accumulates earlier turns into the budget.
        self.steps = 0;
        self.started_at = Instant::now();
        let func = self.get_prop(self.global_obj, name);
        if !self.is_function(&func) {
            return Err(JsError::new(format!("{name} is not a function")));
        }
        self.call_value(func, Value::Obj(self.global_obj), args, false)
            .map_err(|signal| self.signal_to_error(signal))
    }

    /// Evaluate a classic script.
    pub fn eval(&mut self, source: &str) -> Result<Value, JsError> {
        self.steps = 0;
        self.started_at = Instant::now();
        self.eval_interrupt.store(false, Ordering::SeqCst);
        let program = parse(source)?;
        let result = self.exec_stmts(&program.body, self.global_env.clone());
        match result {
            Ok(value) => Ok(value),
            Err(signal) => Err(self.signal_to_error(signal)),
        }
    }

    /// Run queued promise jobs/microtasks and collect unhandled rejections.
    pub fn drain_jobs(&mut self) -> Result<(), JsError> {
        self.steps = 0;
        self.started_at = Instant::now();
        self.eval_interrupt.store(false, Ordering::SeqCst);
        let mut processed = 0usize;
        while let Some(job) = self.jobs.pop_front() {
            processed += 1;
            if processed > MAX_JOBS_PER_DRAIN {
                return Err(JsError::new("promise job budget exceeded"));
            }
            match self.run_job(job) {
                Ok(()) => {}
                Err(Signal::Fatal(message)) => return Err(JsError::new(message)),
                Err(_) => return Err(JsError::new("promise reaction failed")),
            }
        }
        self.collect_unhandled_rejections();
        Ok(())
    }

    fn run_job(&mut self, job: PromiseJob) -> Result<(), Signal> {
        if self.is_function(&job.callback) {
            match self.call_value(
                job.callback.clone(),
                Value::Undefined,
                &[job.argument.clone()],
                false,
            ) {
                Ok(result) => {
                    if let Some(derived) = job.derived {
                        self.resolve_derived(derived, result);
                    }
                }
                Err(Signal::Throw(reason)) => {
                    if let Some(derived) = job.derived {
                        self.settle_promise(derived, false, reason);
                    }
                }
                Err(other) => return Err(other),
            }
        } else if let Some(derived) = job.derived {
            if job.fulfilled {
                self.resolve_derived(derived, job.argument);
            } else {
                self.settle_promise(derived, false, job.argument);
            }
        }
        Ok(())
    }

    /// Allocate a fresh unique symbol value.
    fn error_stack(&self, kind: &str, message: &str) -> String {
        let mut trace = format!("{kind}: {message}");
        for frame in self.call_stack.iter().rev().take(8) {
            let name = self
                .heap
                .get(frame.0)
                .and_then(|cell| cell.lock().ok())
                .and_then(|object| match &object.kind {
                    ObjKind::Function { name, .. } => {
                        Some(name.clone().unwrap_or_else(|| "<anonymous>".to_string()))
                    }
                    _ => None,
                })
                .unwrap_or_else(|| "<opaque>".to_string());
            trace.push_str("\n    at ");
            trace.push_str(&name);
        }
        trace
    }

    fn symbol_value(&mut self, description: String) -> Value {
        let id = self.symbol_counter;
        self.symbol_counter = self.symbol_counter.wrapping_add(1).max(1);
        Value::Symbol(id, description)
    }

    /// `await` implementation (job 00000052): unwrap a settled promise,
    /// propagate a rejection, and pump the job queue while a promise is
    /// pending. The runtime is single-threaded, so a pending promise whose
    /// settlement depends on this turn's jobs settles here; budgets keep
    /// running across the pumped turns.
    fn await_value(&mut self, value: Value) -> Result<Value, Signal> {
        let Some(pid) = self.is_promise(&value) else {
            return Ok(value);
        };
        self.mark_handled(pid);
        let mut processed = 0usize;
        loop {
            match self.promise_state(pid) {
                Some(PromiseState::Fulfilled(value)) => return Ok(value),
                Some(PromiseState::Rejected(reason)) => return Err(Signal::Throw(reason)),
                Some(PromiseState::Pending { .. }) => {}
                None => return Ok(value),
            }
            let Some(job) = self.jobs.pop_front() else {
                return Err(Signal::Throw(self.error_value(
                    "TypeError",
                    "await on a promise that cannot settle in this runtime",
                )));
            };
            processed += 1;
            if processed > MAX_JOBS_PER_DRAIN {
                return Err(Signal::fatal("promise job budget exceeded"));
            }
            match self.run_job(job) {
                Ok(()) => {}
                Err(Signal::Throw(reason)) => return Err(Signal::Throw(reason)),
                Err(Signal::Fatal(message)) => return Err(Signal::Fatal(message)),
                Err(_) => return Err(Signal::fatal("promise reaction failed")),
            }
        }
    }

    /// Unhandled rejection reasons collected by drains and not yet taken.
    pub fn take_unhandled_rejections(&mut self) -> Vec<String> {
        std::mem::take(&mut self.unhandled_rejections)
    }

    pub fn unhandled_rejection_count(&self) -> usize {
        self.unhandled_rejections.len()
    }

    fn collect_unhandled_rejections(&mut self) {
        let candidates = std::mem::take(&mut self.rejected_promises);
        for index in candidates {
            let reason_value = {
                let object = self.heap[index.0].lock().unwrap_or_else(|p| p.into_inner());
                if object.promise_handled {
                    None
                } else {
                    match &object.kind {
                        ObjKind::Promise(PromiseState::Rejected(value)) => Some(value.clone()),
                        _ => None,
                    }
                }
            };
            if let Some(value) = reason_value {
                let reason = self.rejection_reason(&value);
                self.heap[index.0].lock().unwrap_or_else(|p| p.into_inner()).promise_handled = true;
                self.unhandled_rejections.push(reason);
            }
        }
    }

    fn rejection_reason(&self, value: &Value) -> String {
        if let Value::Obj(id) = value {
            let object = self.heap[id.0].lock().unwrap_or_else(|p| p.into_inner());
            if let Some(message) = object.props.get("message") {
                return display_value(message);
            }
        }
        display_value(value)
    }

    fn signal_to_error(&self, signal: Signal) -> JsError {
        match signal {
            Signal::Throw(value) => self.thrown_error(&value),
            Signal::Fatal(message) => JsError::new(message),
            Signal::Return(_) => JsError::new("illegal return outside a function"),
            Signal::Break => JsError::new("illegal break outside a loop"),
            Signal::Continue => JsError::new("illegal continue outside a loop"),
        }
    }

    fn thrown_error(&self, value: &Value) -> JsError {
        if let Value::Obj(id) = value {
            let object = self.heap[id.0].lock().unwrap_or_else(|p| p.into_inner());
            let message = object
                .props
                .get("message")
                .map(display_value)
                .unwrap_or_else(|| display_value(value));
            let name = object
                .props
                .get("name")
                .map(display_value)
                .filter(|name| !name.is_empty())
                .unwrap_or_else(|| "Error".to_string());
            let stack = object.props.get("stack").map(display_value);
            let mut error = JsError::with_name(name, message);
            if let Some(stack) = stack {
                error = error.with_stack(stack);
            }
            return error;
        }
        JsError::new(display_value(value))
    }

    fn eval_class(
        &mut self,
        name: &str,
        super_class: Option<&Expr>,
        methods: &[ClassMethod],
        fields: &[ClassField],
        env: &Arc<Mutex<Env>>,
    ) -> Result<Value, Signal> {
        let (super_ctor, super_proto) = match super_class {
            Some(expr) => {
                let value = self.eval_expr(expr, env)?;
                let Value::Obj(ctor_id) = value else {
                    return Err(Signal::Throw(
                        self.error_value("TypeError", "class extends must be a constructor"),
                    ));
                };
                let proto = match self.read_member(Value::Obj(ctor_id), "prototype")? {
                    Value::Obj(proto_id) => proto_id,
                    _ => {
                        return Err(Signal::Throw(
                            self.error_value("TypeError", "superclass has no prototype"),
                        ))
                    }
                };
                (Value::Obj(ctor_id), Value::Obj(proto))
            }
            None => (Value::Undefined, Value::Undefined),
        };
        let class_env = Self::child_env(env.clone());
        class_env
            .lock().unwrap_or_else(|p| p.into_inner())
            .vars
            .insert("__super_ctor__".to_string(), super_ctor.clone());
        class_env
            .lock().unwrap_or_else(|p| p.into_inner())
            .vars
            .insert("__super_proto__".to_string(), super_proto.clone());
        // Computed class member names are evaluated once, in the enclosing
        // scope, when the class is defined (job 00000892).
        let mut method_names: Vec<String> = Vec::with_capacity(methods.len());
        for method in methods {
            let key = match &method.computed {
                Some(expr) => {
                    let value = self.eval_expr(expr, env)?;
                    to_property_key(&value)
                }
                None => method.name.clone(),
            };
            method_names.push(key);
        }
        let mut field_names: Vec<String> = Vec::with_capacity(fields.len());
        for field in fields {
            let key = match &field.computed {
                Some(expr) => {
                    let value = self.eval_expr(expr, env)?;
                    to_property_key(&value)
                }
                None => field.name.clone(),
            };
            field_names.push(key);
        }
        // A private brand per class evaluation isolates private fields, methods
        // and accessors (job 00000237).
        self.next_private_brand += 1;
        let brand = self.next_private_brand;
        self.private_brands.entry(brand).or_default();
        let mut private_map: BTreeMap<String, String> = BTreeMap::new();
        for field in fields {
            if field.name.starts_with('#') {
                private_map
                    .entry(field.name.clone())
                    .or_insert_with(|| private_key(brand, &field.name));
            }
        }
        for method in methods {
            if method.name.starts_with('#') {
                private_map
                    .entry(method.name.clone())
                    .or_insert_with(|| private_key(brand, &method.name));
            }
        }
        let brand_installer =
            self.native_function(Some("__jawn_private_brand__"), move |rt, args, _this, _new| {
                if let Some(Value::Obj(id)) = args.first() {
                    let mut object = rt.heap[id.0].lock().unwrap_or_else(|p| p.into_inner());
                    if !object.private_brands.contains(&brand) {
                        object.private_brands.push(brand);
                    }
                }
                Ok(Value::Undefined)
            });
        class_env.lock().unwrap_or_else(|p| p.into_inner()).vars.insert(
            "__jawn_private_brand__".to_string(),
            Value::Obj(brand_installer),
        );
        let constructor = methods
            .iter()
            .find(|method| method.kind == ClassMethodKind::Constructor)
            .cloned();
        let (params, mut body) = match &constructor {
            Some(method) => (method.params.clone(), method.body.clone()),
            None if matches!(super_ctor, Value::Obj(_)) => (
                Vec::new(),
                vec![Stmt::Expr(Expr::Call {
                    callee: Box::new(Expr::Super),
                    args: vec![Expr::Spread(Box::new(Expr::Ident("arguments".to_string())))],
                    new: false,
                })],
            ),
            None => (Vec::new(), Vec::new()),
        };
        rewrite_stmts_private(&mut body, &private_map);
        // Instance fields initialize at the start of a base constructor and
        // right after `super()` in a derived constructor (job 00000237).
        let mut field_init: Vec<Stmt> = vec![Stmt::Expr(Expr::Call {
            callee: Box::new(Expr::Ident("__jawn_private_brand__".to_string())),
            args: vec![Expr::This],
            new: false,
        })];
        for (index, field) in fields.iter().enumerate() {
            if field.is_static {
                continue;
            }
            let field_name = &field_names[index];
            let mut value_expr = field
                .init
                .clone()
                .unwrap_or_else(|| Expr::Ident("undefined".to_string()));
            rewrite_expr_private(&mut value_expr, &private_map);
            let key = if field.computed.is_none() {
                private_map
                    .get(&field.name)
                    .cloned()
                    .unwrap_or_else(|| field_name.clone())
            } else {
                field_name.clone()
            };
            let target = Expr::Member {
                object: Box::new(Expr::This),
                prop: MemberProp::Named(key),
            };
            field_init.push(Stmt::Expr(Expr::Assign {
                op: AssignOp::Set,
                target: Box::new(target),
                value: Box::new(value_expr),
            }));
        }
        let derived = matches!(super_ctor, Value::Obj(_));
        if derived {
            if let Some(index) = body.iter().position(is_direct_super_call) {
                body.splice(index + 1..index + 1, field_init);
            } else {
                field_init.extend(body);
                body = field_init;
            }
        } else {
            field_init.extend(body);
            body = field_init;
        }
        let uses_arguments = body_uses_arguments(&body);
        let user = UserFn {
            params: Arc::new(params),
            body: Arc::new(body),
            env: class_env.clone(),
            arrow: false,
            is_async: false,
            generator: false,
            uses_arguments,
        };
        let ctor_id = self.alloc(ObjKind::Function {
            f: Func::User(user),
            name: Some(name.to_string()),
        });
        if !self.heap[ctor_id.0].lock().unwrap_or_else(|p| p.into_inner()).private_brands.contains(&brand) {
            self.heap[ctor_id.0].lock().unwrap_or_else(|p| p.into_inner()).private_brands.push(brand);
        }
        let proto_id = self.alloc(ObjKind::Object);
        if let Value::Obj(super_proto_id) = super_proto {
            self.heap[proto_id.0].lock().unwrap_or_else(|p| p.into_inner()).prototype = Some(super_proto_id);
        }
        self.set_prop(ctor_id, "prototype", Value::Obj(proto_id));
        self.set_prop(proto_id, "constructor", Value::Obj(ctor_id));
        for (index, method) in methods.iter().enumerate() {
            if method.kind == ClassMethodKind::Constructor {
                continue;
            }
            let method_name = &method_names[index];
            let mut method_body = method.body.clone();
            rewrite_stmts_private(&mut method_body, &private_map);
            let uses_arguments = body_uses_arguments(&method_body);
            let user = UserFn {
                params: Arc::new(method.params.clone()),
                body: Arc::new(method_body),
                env: class_env.clone(),
                arrow: false,
                is_async: method.is_async,
                generator: method.generator,
                uses_arguments,
            };
            let fn_id = self.alloc(ObjKind::Function {
                f: Func::User(user),
                name: Some(method_name.clone()),
            });
            if method.computed.is_none() && method_name.starts_with('#') {
                let branch = self.private_brands.entry(brand).or_default();
                match method.kind {
                    ClassMethodKind::Getter => {
                        branch
                            .accessors
                            .entry(method_name.clone())
                            .or_default()
                            .get = Some(fn_id);
                    }
                    ClassMethodKind::Setter => {
                        branch
                            .accessors
                            .entry(method_name.clone())
                            .or_default()
                            .set = Some(fn_id);
                    }
                    _ => {
                        branch.props.insert(method_name.clone(), Value::Obj(fn_id));
                    }
                }
                continue;
            }
            let target = if method.is_static { ctor_id } else { proto_id };
            match method.kind {
                ClassMethodKind::Getter => {
                    self.heap[target.0]
                        .lock().unwrap_or_else(|p| p.into_inner())
                        .accessors
                        .entry(method_name.clone())
                        .or_default()
                        .get = Some(fn_id);
                }
                ClassMethodKind::Setter => {
                    self.heap[target.0]
                        .lock().unwrap_or_else(|p| p.into_inner())
                        .accessors
                        .entry(method_name.clone())
                        .or_default()
                        .set = Some(fn_id);
                }
                _ => {
                    self.set_prop(target, method_name, Value::Obj(fn_id));
                }
            }
        }
        for (index, field) in fields.iter().enumerate() {
            if !field.is_static {
                continue;
            }
            let field_name = &field_names[index];
            let mut init = field.init.clone();
            if let Some(expr) = init.as_mut() {
                rewrite_expr_private(expr, &private_map);
            }
            let value = match &init {
                Some(expr) => self.eval_expr(expr, &class_env)?,
                None => Value::Undefined,
            };
            if let Some(key) = if field.computed.is_none() {
                private_map.get(&field.name)
            } else {
                None
            } {
                self.heap[ctor_id.0]
                    .lock().unwrap_or_else(|p| p.into_inner())
                    .private_props
                    .insert(key.clone(), value);
            } else {
                self.set_prop(ctor_id, field_name, value);
            }
        }
        env.lock().unwrap_or_else(|p| p.into_inner())
            .vars
            .insert(name.to_string(), Value::Obj(ctor_id));
        Ok(Value::Obj(ctor_id))
    }

    /// Install a module loader for `eval_module` / dynamic `import()` (job 00000053).
    pub fn set_module_loader(&mut self, loader: Box<dyn ModuleLoader + Send>) {
        self.module_loader = Some(Arc::new(Mutex::new(loader)));
    }

    /// Evaluate a module graph starting at `specifier` and return its namespace.
    pub fn eval_module(&mut self, specifier: &str) -> Result<Value, JsError> {
        let loader = self
            .module_loader
            .clone()
            .ok_or_else(|| JsError::new("eval_module needs a module loader"))?;
        self.started_at = Instant::now();
        let (id, source) = {
            let mut host = loader.lock().unwrap_or_else(|p| p.into_inner());
            host.load(specifier, None)?
        };
        let namespace = self.load_module(&id, &source, &loader, 0)?;
        Ok(Value::Obj(namespace))
    }

    /// Install a loader and evaluate one module graph in one call.
    pub fn eval_module_with_loader(
        &mut self,
        specifier: &str,
        loader: Box<dyn ModuleLoader + Send>,
    ) -> Result<Value, JsError> {
        self.set_module_loader(loader);
        self.eval_module(specifier)
    }

    fn dynamic_import(&mut self, specifier: &str) -> Result<Value, JsError> {
        let loader = self
            .module_loader
            .clone()
            .ok_or_else(|| JsError::new("import() needs a module loader"))?;
        let referrer = self.module_stack.last().cloned();
        let (id, source) = {
            let mut host = loader.lock().unwrap_or_else(|p| p.into_inner());
            host.load(specifier, referrer.as_deref())?
        };
        let namespace = self.load_module(&id, &source, &loader, 0)?;
        Ok(Value::Obj(namespace))
    }

    fn load_module(
        &mut self,
        id: &str,
        source: &str,
        loader: &Arc<Mutex<Box<dyn ModuleLoader + Send>>>,
        depth: usize,
    ) -> Result<ObjId, JsError> {
        if let Some(record) = self.modules.get(id) {
            return Ok(record.namespace);
        }
        if depth > MAX_MODULE_DEPTH {
            return Err(JsError::new("module graph depth exceeded"));
        }
        if self.modules.len() >= MODULE_REGISTRY_LIMIT {
            return Err(JsError::new("module registry limit exceeded"));
        }
        let program = crate::parser::parse(source)?;
        struct PendingImport {
            source: String,
            default_binding: Option<String>,
            namespace: Option<String>,
            named: Vec<(String, String)>,
        }
        let mut imports: Vec<PendingImport> = Vec::new();
        let mut export_pairs: Vec<(String, String)> = Vec::new();
        let mut reexports: Vec<(String, Vec<(String, String)>)> = Vec::new();
        let mut export_alls: Vec<(String, Option<String>)> = Vec::new();
        let mut body: Vec<Stmt> = Vec::new();
        let mut default_counter = 0usize;
        for stmt in program.body {
            match stmt {
                Stmt::Import {
                    source,
                    default_binding,
                    namespace,
                    named,
                } => imports.push(PendingImport {
                    source,
                    default_binding,
                    namespace,
                    named,
                }),
                Stmt::ExportDecl { decl, names } => {
                    for (local, exported) in names {
                        export_pairs.push((exported, local));
                    }
                    body.push(*decl);
                }
                Stmt::ExportNamed {
                    source: Some(source),
                    entries,
                } => reexports.push((source, entries)),
                Stmt::ExportNamed {
                    source: None,
                    entries,
                } => {
                    for (local, exported) in entries {
                        export_pairs.push((exported, local));
                    }
                }
                Stmt::ExportAll { source, namespace } => export_alls.push((source, namespace)),
                Stmt::ExportDefaultExpr(expr) => {
                    default_counter += 1;
                    let local = format!("__default_{}__", default_counter);
                    export_pairs.push(("default".to_string(), local.clone()));
                    body.push(Stmt::Var(VarKind::Var, vec![(local, Some(expr))]));
                }
                Stmt::ExportDefaultDecl(decl) => match decl.as_ref() {
                    Stmt::Function { name, .. } | Stmt::Class { name, .. } => {
                        export_pairs.push(("default".to_string(), name.clone()));
                        body.push(*decl);
                    }
                    _ => body.push(*decl),
                },
                other => body.push(other),
            }
        }
        let module_env = Self::child_env(self.global_env.clone());
        module_env.lock().unwrap_or_else(|p| p.into_inner()).var_scope = true;
        let namespace = self.alloc(ObjKind::Object);
        let mut exports: Vec<(String, ExportSource)> = Vec::new();
        for (exported, local) in &export_pairs {
            self.set_prop(namespace, exported, Value::Undefined);
            exports.push((exported.clone(), ExportSource::Local(local.clone())));
            module_env
                .lock().unwrap_or_else(|p| p.into_inner())
                .export_targets
                .entry(local.clone())
                .or_default()
                .push((namespace, exported.clone()));
        }
        self.modules.insert(
            id.to_string(),
            ModuleRecord {
                env: module_env.clone(),
                namespace,
                exports: exports.clone(),
            },
        );
        let result: Result<(), JsError> = (|| {
            for import in imports {
                let (dep_id, dep_source) = {
                    let mut host = loader.lock().unwrap_or_else(|p| p.into_inner());
                    host.load(&import.source, Some(id))?
                };
                let dep_ns = self.load_module(&dep_id, &dep_source, loader, depth + 1)?;
                if let Some(name) = import.default_binding {
                    module_env
                        .lock().unwrap_or_else(|p| p.into_inner())
                        .imports
                        .insert(name, (dep_ns, "default".to_string()));
                }
                if let Some(name) = import.namespace {
                    module_env
                        .lock().unwrap_or_else(|p| p.into_inner())
                        .vars
                        .insert(name, Value::Obj(dep_ns));
                }
                for (imported, local) in import.named {
                    module_env
                        .lock().unwrap_or_else(|p| p.into_inner())
                        .imports
                        .insert(local, (dep_ns, imported));
                }
            }
            let mut synthetic = 0usize;
            for (source, entries) in reexports {
                let (dep_id, dep_source) = {
                    let mut host = loader.lock().unwrap_or_else(|p| p.into_inner());
                    host.load(&source, Some(id))?
                };
                let dep_ns = self.load_module(&dep_id, &dep_source, loader, depth + 1)?;
                for (imported, exported) in entries {
                    synthetic += 1;
                    let local = format!("__re_{}__", synthetic);
                    module_env
                        .lock().unwrap_or_else(|p| p.into_inner())
                        .imports
                        .insert(local, (dep_ns, imported.clone()));
                    let value = self.get_prop(dep_ns, &imported);
                    self.set_prop(namespace, &exported, value);
                    exports.push((exported.clone(), ExportSource::Import(dep_ns, imported.clone())));
                    let propagated = self.modules.get(&dep_id).and_then(|record| {
                        record.exports.iter().find_map(|(name, source)| {
                            if name == &imported {
                                if let ExportSource::Local(local) = source {
                                    return Some((record.env.clone(), local.clone()));
                                }
                            }
                            None
                        })
                    });
                    if let Some((dep_env, dep_local)) = propagated {
                        dep_env
                            .lock().unwrap_or_else(|p| p.into_inner())
                            .export_targets
                            .entry(dep_local)
                            .or_default()
                            .push((namespace, exported.clone()));
                    }
                }
            }
            for (source, ns_name) in export_alls {
                let (dep_id, dep_source) = {
                    let mut host = loader.lock().unwrap_or_else(|p| p.into_inner());
                    host.load(&source, Some(id))?
                };
                let dep_ns = self.load_module(&dep_id, &dep_source, loader, depth + 1)?;
                if let Some(ns_name) = ns_name {
                    self.set_prop(namespace, &ns_name, Value::Obj(dep_ns));
                    exports.push((ns_name, ExportSource::Import(dep_ns, "*".to_string())));
                    continue;
                }
                let dep_exports = self
                    .modules
                    .get(&dep_id)
                    .map(|record| record.exports.clone())
                    .unwrap_or_default();
                for (name, source_kind) in dep_exports {
                    if name == "default" || exports.iter().any(|(existing, _)| existing == &name)
                    {
                        continue;
                    }
                    if let ExportSource::Local(_) = source_kind {
                        let value = self.get_prop(dep_ns, &name);
                        self.set_prop(namespace, &name, value);
                        exports.push((name.clone(), ExportSource::Import(dep_ns, name.clone())));
                        let propagated = self.modules.get(&dep_id).and_then(|record| {
                            record.exports.iter().find_map(|(export_name, source)| {
                                if export_name == &name {
                                    if let ExportSource::Local(local) = source {
                                        return Some((record.env.clone(), local.clone()));
                                    }
                                }
                                None
                            })
                        });
                        if let Some((dep_env, dep_local)) = propagated {
                            dep_env
                                .lock().unwrap_or_else(|p| p.into_inner())
                                .export_targets
                                .entry(dep_local)
                                .or_default()
                                .push((namespace, name.clone()));
                        }
                    } else if let ExportSource::Import(dep_ns, import_name) = source_kind {
                        let value = self.get_prop(dep_ns, &import_name);
                        self.set_prop(namespace, &name, value);
                        exports.push((name.clone(), ExportSource::Import(dep_ns, import_name)));
                    }
                }
            }
            if let Some(record) = self.modules.get_mut(id) {
                record.exports = exports.clone();
            }
            self.module_stack.push(id.to_string());
            let outcome = self.exec_stmts(&body, module_env.clone());
            self.module_stack.pop();
            outcome.map_err(|signal| self.signal_to_error(signal))?;
            for (exported, source_kind) in &exports {
                let value = match source_kind {
                    ExportSource::Local(local) => self.lookup_ident(&module_env, local),
                    ExportSource::Import(ns, name) => {
                        if name == "*" {
                            Value::Obj(*ns)
                        } else {
                            self.get_prop(*ns, name)
                        }
                    }
                };
                self.set_prop(namespace, exported, value);
            }
            Ok(())
        })();
        if let Err(error) = result {
            self.modules.remove(id);
            return Err(error);
        }
        self.heap[namespace.0].lock().unwrap_or_else(|p| p.into_inner()).frozen = true;
        Ok(namespace)
    }

    fn tick(&mut self) -> Result<(), Signal> {
        self.steps += 1;
        if let Some(flag) = &self.interrupt {
            if flag.load(Ordering::Relaxed) {
                return Err(Signal::Fatal("thread terminated".to_string()));
            }
        }
        if self.eval_interrupt.load(Ordering::Relaxed) {
            return Err(Signal::Fatal("script interrupted".to_string()));
        }
        if let Some(hits) = &self.safepoint_hits {
            if let Some(flag) = &self.gc_requested {
                if flag.load(Ordering::Relaxed) {
                    hits.fetch_add(1, Ordering::Relaxed);
                }
            }
        }
        if self.steps > self.max_steps {
            return Err(Signal::Fatal(
                "instruction budget exceeded; script stopped".to_string(),
            ));
        }
        if self.heap_objects() > self.max_heap_objects {
            return Err(Signal::Fatal(
                format!(
                    "heap budget exceeded; script stopped (heap_objects={} max_heap_objects={} heap_bytes={})",
                    self.heap_objects(),
                    self.max_heap_objects,
                    self.heap_bytes()
                ),
            ));
        }
        if self.max_heap_bytes > 0 && self.heap_bytes() > self.max_heap_bytes {
            return Err(Signal::Fatal(
                "heap bytes budget exceeded; script stopped".to_string(),
            ));
        }
        if self.max_time_ms > 0
            && self.started_at.elapsed().as_millis() as u64 > self.max_time_ms
        {
            return Err(Signal::Fatal(
                "time budget exceeded; script stopped".to_string(),
            ));
        }
        Ok(())
    }

    // ----- statements ---------------------------------------------------

    fn for_each_keys(&self, value: &Value) -> Vec<String> {
        match value {
            Value::Str(text) => (0..text.chars().count()).map(|i| i.to_string()).collect(),
            Value::Obj(id) => object_key_list(self, *id, false),
            _ => Vec::new(),
        }
    }

    fn for_each_values(&mut self, value: &Value) -> Result<Vec<Value>, Signal> {
        match value {
            Value::Str(text) => Ok(text.chars().map(|ch| Value::Str(ch.to_string())).collect()),
            Value::Obj(id) => {
                let (items, pairs) = {
                    let object = self.heap[id.0].lock().unwrap_or_else(|p| p.into_inner());
                    match &object.kind {
                        ObjKind::Array(elements) => (Some(elements.clone()), None),
                        ObjKind::Set(items) => (Some(items.clone()), None),
                        ObjKind::Map(entries) => (None, Some(entries.clone())),
                        _ => (None, None),
                    }
                };
                if let Some(items) = items {
                    return Ok(items);
                }
                if let Some(entries) = pairs {
                    return Ok(entries
                        .into_iter()
                        .map(|(key, value)| {
                            let pair = self.alloc(ObjKind::Array(vec![key, value]));
                            Value::Obj(pair)
                        })
                        .collect());
                }
                Err(Signal::Throw(
                    self.error_value("TypeError", "value is not iterable"),
                ))
            }
            _ => Err(Signal::Throw(
                self.error_value("TypeError", "value is not iterable"),
            )),
        }
    }

    /// `for await...of` in the non-CPS interpreter path (the async function
    /// driver normally runs the CPS loop): prefer `Symbol.asyncIterator`, then
    /// `Symbol.iterator` (awaiting promise values), then native collections,
    /// and await each value.
    fn for_await_values(&mut self, value: &Value) -> Result<Vec<Value>, Signal> {
        let async_method = self.read_member(value.clone(), "Symbol(asyncIterator)")?;
        let method = if self.is_function(&async_method) {
            Some(async_method)
        } else {
            let sync_method = self.read_member(value.clone(), "Symbol(iterator)")?;
            if self.is_function(&sync_method) {
                Some(sync_method)
            } else {
                None
            }
        };
        let mut out = Vec::new();
        if let Some(method) = method {
            let iterator = self.call_value(method, value.clone(), &[], false)?;
            if !matches!(iterator, Value::Obj(_)) {
                return Err(Signal::Throw(
                    self.error_value("TypeError", "async iterator is not an object"),
                ));
            }
            let mut guard = 0usize;
            loop {
                self.tick()?;
                guard += 1;
                if guard > 1_000_000 {
                    return Err(Signal::fatal("for await iteration budget exceeded"));
                }
                let next = self.read_member(iterator.clone(), "next")?;
                if !self.is_function(&next) {
                    return Err(Signal::Throw(
                        self.error_value("TypeError", "iterator has no next method"),
                    ));
                }
                let result = self.call_value(next, iterator.clone(), &[], false)?;
                let result = self.await_value(result)?;
                if !matches!(result, Value::Obj(_)) {
                    return Err(Signal::Throw(
                        self.error_value("TypeError", "iterator result is not an object"),
                    ));
                }
                let done = truthy(&self.read_member(result.clone(), "done")?);
                if done {
                    break;
                }
                let item = self.read_member(result, "value")?;
                out.push(self.await_value(item)?);
            }
            return Ok(out);
        }
        let items = self.for_each_values(value)?;
        for item in items {
            self.tick()?;
            out.push(self.await_value(item)?);
        }
        Ok(out)
    }

    fn bind_params(
        &mut self,
        params: &[Param],
        args: &[Value],
        env: &Arc<Mutex<Env>>,
    ) -> Result<(), Signal> {
        for (index, param) in params.iter().enumerate() {
            match param {
                Param::Name(name) => {
                    let value = args.get(index).cloned().unwrap_or(Value::Undefined);
                    env.lock().unwrap_or_else(|p| p.into_inner()).vars.insert(name.clone(), value);
                }
                Param::Default(name, expr) => {
                    let value = match args.get(index) {
                        Some(value) if !matches!(value, Value::Undefined) => value.clone(),
                        _ => self.eval_expr(expr, env)?,
                    };
                    env.lock().unwrap_or_else(|p| p.into_inner()).vars.insert(name.clone(), value);
                }
                Param::Rest(name) => {
                    let rest: Vec<Value> = if index < args.len() {
                        args[index..].to_vec()
                    } else {
                        Vec::new()
                    };
                    let array = self.alloc(ObjKind::Array(rest));
                    env.lock().unwrap_or_else(|p| p.into_inner()).vars.insert(name.clone(), Value::Obj(array));
                }
                Param::Pattern(pattern, default) => {
                    let value = match args.get(index) {
                        Some(value) if !matches!(value, Value::Undefined) => value.clone(),
                        _ => match default {
                            Some(expr) => self.eval_expr(expr, env)?,
                            None => Value::Undefined,
                        },
                    };
                    self.bind_pattern(pattern, value, env)?;
                }
            }
        }
        Ok(())
    }

    fn bind_pattern(
        &mut self,
        pattern: &Pattern,
        value: Value,
        env: &Arc<Mutex<Env>>,
    ) -> Result<(), Signal> {
        match pattern {
            Pattern::Ident(name) => {
                env.lock().unwrap_or_else(|p| p.into_inner()).vars.insert(name.clone(), value);
                Ok(())
            }
            Pattern::Hole => Ok(()),
            Pattern::Array(items) => {
                let values = self.for_each_values(&value)?;
                for (index, item) in items.iter().enumerate() {
                    if let Pattern::Rest(inner) = item {
                        let rest: Vec<Value> = values.iter().skip(index).cloned().collect();
                        let rest_id = self.alloc(ObjKind::Array(rest));
                        self.bind_pattern(inner, Value::Obj(rest_id), env)?;
                        break;
                    }
                    let item_value = values.get(index).cloned().unwrap_or(Value::Undefined);
                    self.bind_pattern(item, item_value, env)?;
                }
                Ok(())
            }
            Pattern::Object(entries) => {
                let mut consumed: Vec<String> = Vec::new();
                for (key, item) in entries {
                    if let Pattern::Rest(inner) = item {
                        let mut rest = self.alloc(ObjKind::Object);
                        if let Value::Obj(source) = value {
                            let keys = object_key_list(self, source, false);
                            for k in keys {
                                if consumed.iter().any(|c| c == &k) {
                                    continue;
                                }
                                let v = self.read_member(Value::Obj(source), &k)?;
                                self.set_prop(rest, &k, v);
                            }
                        }
                        self.bind_pattern(inner, Value::Obj(rest), env)?;
                        break;
                    }
                    consumed.push(key.clone());
                    let member = self.read_member(value.clone(), key)?;
                    self.bind_pattern(item, member, env)?;
                }
                Ok(())
            }
            Pattern::Default(inner, default) => {
                let bound = if matches!(value, Value::Undefined) {
                    self.eval_expr(default, env)?
                } else {
                    value
                };
                self.bind_pattern(inner, bound, env)
            }
            Pattern::Rest(inner) => self.bind_pattern(inner, value, env),
        }
    }

    /// Assign a value through a destructuring-assignment target expression
    /// (`[a, b] = ...`, `({ a } = ...)`), supporting identifier and member
    /// targets, nested array/object patterns, defaults and rest (job 00000892).
    pub(crate) fn assign_destructure_expr(
        &mut self,
        target: &Expr,
        value: Value,
        env: &Arc<Mutex<Env>>,
    ) -> Result<(), Signal> {
        match target {
            Expr::Ident(name) => {
                self.assign_ident(env, name, value);
                Ok(())
            }
            Expr::Member { object, prop } => {
                let receiver = self.eval_expr(object, env)?;
                let key = self.member_key(prop, env)?;
                self.write_member(receiver, &key, value)
            }
            Expr::Assign {
                op: AssignOp::Set,
                target: inner,
                value: default,
            } => {
                let bound = if matches!(value, Value::Undefined) {
                    self.eval_expr(default, env)?
                } else {
                    value
                };
                self.assign_destructure_expr(inner, bound, env)
            }
            Expr::Array(items) => {
                let values = self.for_each_values(&value)?;
                for (index, item) in items.iter().enumerate() {
                    if let Expr::Spread(inner) = item {
                        let rest: Vec<Value> = values.iter().skip(index).cloned().collect();
                        let rest_id = self.alloc(ObjKind::Array(rest));
                        self.assign_destructure_expr(inner, Value::Obj(rest_id), env)?;
                        break;
                    }
                    if matches!(item, Expr::Lit(Lit::Null)) {
                        continue;
                    }
                    let item_value = values.get(index).cloned().unwrap_or(Value::Undefined);
                    self.assign_destructure_expr(item, item_value, env)?;
                }
                Ok(())
            }
            Expr::Object(entries) => {
                let mut consumed: Vec<String> = Vec::new();
                for entry in entries {
                    match entry {
                        ObjectEntry::Spread(inner) => {
                            let mut rest = self.alloc(ObjKind::Object);
                            if let Value::Obj(source) = value {
                                let keys = object_key_list(self, source, false);
                                for k in keys {
                                    if consumed.iter().any(|c| c == &k) {
                                        continue;
                                    }
                                    let v = self.read_member(Value::Obj(source), &k)?;
                                    self.set_prop(rest, &k, v);
                                }
                            }
                            self.assign_destructure_expr(inner, Value::Obj(rest), env)?;
                            break;
                        }
                        ObjectEntry::ComputedProperty(key_expr, item) => {
                            let key_value = self.eval_expr(key_expr, env)?;
                            let key = to_property_key(&key_value);
                            consumed.push(key.clone());
                            let member = self.read_member(value.clone(), &key)?;
                            self.assign_destructure_expr(item, member, env)?;
                        }
                        ObjectEntry::Property(key, item) => {
                            consumed.push(key.clone());
                            let member = self.read_member(value.clone(), key)?;
                            self.assign_destructure_expr(item, member, env)?;
                        }
                        _ => return Err(Signal::fatal("invalid assignment target")),
                    }
                }
                Ok(())
            }
            _ => Err(Signal::fatal("invalid assignment target")),
        }
    }

    fn exec_stmts(
        &mut self,
        stmts: &[Stmt],
        env: Arc<Mutex<Env>>,
    ) -> Result<Value, Signal> {
        // Hoist function declarations in this scope. A script-level
        // declaration also defines a property on the global object, so
        // `window.name` reads the same function as the bare identifier
        // (job 00001167).
        let global_scope = Arc::ptr_eq(&env, &self.global_env);
        for stmt in stmts {
            if let Stmt::Function {
                name,
                params,
                body,
                is_async,
                generator,
            } = stmt
            {
                let user = UserFn {
                    params: params.clone(),
                    body: body.clone(),
                    env: env.clone(),
                    arrow: false,
                    is_async: *is_async,
                    generator: *generator,
                    uses_arguments: body_uses_arguments(body),
                };
                let id = self.alloc(ObjKind::Function {
                    f: Func::User(user),
                    name: Some(name.clone()),
                });
                env.lock().unwrap_or_else(|p| p.into_inner())
                    .vars
                    .insert(name.clone(), Value::Obj(id));
                if global_scope {
                    self.set_prop(self.global_obj, name, Value::Obj(id));
                }
            }
        }

        // Hoist `var` bindings: JavaScript gives a `var` its function/script
        // scope from the start even when its declaration statement appears
        // later. Minified bundles rely on it (jQuery's parseHTML assigns `o`
        // before its trailing `var r, i, o`); without hoisting that assignment
        // resolves outward and clobbers an outer variable (job 00000270).
        let mut hoisted = Vec::new();
        for stmt in stmts {
            Self::collect_var_names(stmt, &mut hoisted);
        }
        if !hoisted.is_empty() {
            let target = Self::var_env(&env);
            let global_target = Arc::ptr_eq(&target, &self.global_env);
            {
                let mut scope = target.lock().unwrap_or_else(|p| p.into_inner());
                for name in &hoisted {
                    scope.vars.entry(name.clone()).or_insert(Value::Undefined);
                }
            }
            if global_target {
                // A script-level `var` defines a property on the global object
                // from the start (ECMAScript CreateGlobalVarBinding); define it
                // only when absent so an existing global (a builtin or a host
                // global) is kept (job 00001167).
                for name in &hoisted {
                    if !self.has_own_property(self.global_obj, name) {
                        self.set_prop(self.global_obj, name, Value::Undefined);
                    }
                }
            }
        }

        let mut last = Value::Undefined;
        for stmt in stmts {
            self.tick()?;
            match stmt {
                Stmt::Function { .. } => {}
                _ => {
                    last = self.exec_stmt(stmt, env.clone())?;
                }
            }
        }
        Ok(last)
    }

    /// Collect `var` declaration names in a statement list, descending into
    /// blocks, loops, switch and try but not into nested functions or classes.
    fn collect_var_names(stmt: &Stmt, names: &mut Vec<String>) {
        match stmt {
            Stmt::Var(VarKind::Var, decls) => {
                for (name, _) in decls {
                    names.push(name.clone());
                }
            }
            Stmt::Destructure { kind: VarKind::Var, pattern, .. } => {
                Self::collect_pattern_names(pattern, names);
            }
            Stmt::For { init, body, .. } => {
                if let Some(ForInit::Var(VarKind::Var, decls)) = init {
                    for (name, _) in decls {
                        names.push(name.clone());
                    }
                }
                Self::collect_var_names(body, names);
            }
            Stmt::ForEach { decl: Some(VarKind::Var), target, body, .. } => {
                Self::collect_pattern_names(target, names);
                Self::collect_var_names(body, names);
            }
            Stmt::ForEach { body, .. } => Self::collect_var_names(body, names),
            Stmt::Block(body) | Stmt::Try { body, .. } => {
                for stmt in body {
                    Self::collect_var_names(stmt, names);
                }
                if let Stmt::Try { catch, finally, .. } = stmt {
                    if let Some((_, body)) = catch {
                        for stmt in body {
                            Self::collect_var_names(stmt, names);
                        }
                    }
                    if let Some(body) = finally {
                        for stmt in body {
                            Self::collect_var_names(stmt, names);
                        }
                    }
                }
            }
            Stmt::If { then, els, .. } => {
                Self::collect_var_names(then, names);
                if let Some(els) = els {
                    Self::collect_var_names(els, names);
                }
            }
            Stmt::While { body, .. } | Stmt::DoWhile { body, .. } => {
                Self::collect_var_names(body, names);
            }
            Stmt::Label(_, body) => Self::collect_var_names(body, names),
            Stmt::Switch { cases, .. } => {
                for case in cases {
                    for stmt in &case.body {
                        Self::collect_var_names(stmt, names);
                    }
                }
            }
            Stmt::ExportDecl { decl, .. } => Self::collect_var_names(decl, names),
            _ => {}
        }
    }

    fn collect_pattern_names(pattern: &Pattern, names: &mut Vec<String>) {
        match pattern {
            Pattern::Ident(name) => names.push(name.clone()),
            Pattern::Hole => {}
            Pattern::Rest(inner) | Pattern::Default(inner, _) => {
                Self::collect_pattern_names(inner, names)
            }
            Pattern::Array(items) => {
                for item in items {
                    Self::collect_pattern_names(item, names);
                }
            }
            Pattern::Object(entries) => {
                for (_, value) in entries {
                    Self::collect_pattern_names(value, names);
                }
            }
        }
    }

    fn exec_stmt(
        &mut self,
        stmt: &Stmt,
        env: Arc<Mutex<Env>>,
    ) -> Result<Value, Signal> {
        match stmt {
            Stmt::Empty | Stmt::Function { .. } => Ok(Value::Undefined),
            Stmt::Block(body) => self.exec_stmts(body, env),
            Stmt::Label(_, body) => self.exec_stmt(body, env),
            Stmt::Class { name, super_class, methods, fields } => {
                self.eval_class(name, super_class.as_ref(), methods, fields, &env)
            }
            Stmt::Var(kind, decls) => {
                let target = match kind {
                    VarKind::Var => Self::var_env(&env),
                    _ => env.clone(),
                };
                // A script-level `var` also defines/writes a property on the
                // global object so `window.name` matches the bare identifier
                // (job 00001167). Lexical bindings (`let`/`const`) are never
                // mirrored and stay off the global object.
                let mirror_global = matches!(kind, VarKind::Var)
                    && Arc::ptr_eq(&target, &self.global_env);
                for (name, init) in decls {
                    match init {
                        Some(expr) => {
                            let value = self.eval_expr(expr, &env)?;
                            target
                                .lock()
                                .unwrap_or_else(|p| p.into_inner())
                                .vars
                                .insert(name.clone(), value.clone());
                            if mirror_global {
                                self.set_prop(self.global_obj, name, value);
                            }
                        }
                        // A bare `var x;` keeps the binding's current value;
                        // hoisting already created it as undefined (job 00000270).
                        None => {
                            target
                                .lock()
                                .unwrap_or_else(|p| p.into_inner())
                                .vars
                                .entry(name.clone())
                                .or_insert(Value::Undefined);
                            if mirror_global && !self.has_own_property(self.global_obj, name) {
                                self.set_prop(self.global_obj, name, Value::Undefined);
                            }
                        }
                    }
                }
                Ok(Value::Undefined)
            }
            Stmt::Expr(expr) => self.eval_expr(expr, &env),
            Stmt::Return(value) => {
                let result = match value {
                    Some(expr) => self.eval_expr(expr, &env)?,
                    None => Value::Undefined,
                };
                Err(Signal::Return(result))
            }
            Stmt::If { test, then, els } => {
                let condition = self.eval_expr(test, &env)?;
                if truthy(&condition) {
                    self.exec_stmt(then, env)
                } else if let Some(els) = els {
                    self.exec_stmt(els, env)
                } else {
                    Ok(Value::Undefined)
                }
            }
            Stmt::While { test, body } => loop {
                self.tick()?;
                let condition = self.eval_expr(test, &env)?;
                if !truthy(&condition) {
                    break Ok(Value::Undefined);
                }
                match self.exec_stmt(body, env.clone()) {
                    Ok(_) => {}
                    Err(Signal::Break) => break Ok(Value::Undefined),
                    Err(Signal::Continue) => continue,
                    Err(other) => return Err(other),
                }
            },
            Stmt::DoWhile { body, test } => loop {
                self.tick()?;
                match self.exec_stmt(body, env.clone()) {
                    Ok(_) => {}
                    Err(Signal::Break) => break Ok(Value::Undefined),
                    Err(Signal::Continue) => {}
                    Err(other) => return Err(other),
                }
                let condition = self.eval_expr(test, &env)?;
                if !truthy(&condition) {
                    break Ok(Value::Undefined);
                }
            },
            Stmt::For {
                init,
                test,
                update,
                body,
            } => {
                if let Some(init) = init {
                    match init {
                        ForInit::Var(_kind, decls) => {
                            for (name, expr) in decls {
                                let value = match expr {
                                    Some(e) => self.eval_expr(e, &env)?,
                                    None => Value::Undefined,
                                };
                                env.lock().unwrap_or_else(|p| p.into_inner()).vars.insert(name.clone(), value);
                            }
                        }
                        ForInit::Expr(expr) => {
                            self.eval_expr(expr, &env)?;
                        }
                    }
                }
                loop {
                    self.tick()?;
                    if let Some(test) = test {
                        let condition = self.eval_expr(test, &env)?;
                        if !truthy(&condition) {
                            break;
                        }
                    }
                    match self.exec_stmt(body, env.clone()) {
                        Ok(_) => {}
                        Err(Signal::Break) => break,
                        Err(Signal::Continue) => {}
                        Err(other) => return Err(other),
                    }
                    if let Some(update) = update {
                        self.eval_expr(update, &env)?;
                    }
                }
                Ok(Value::Undefined)
            }
            Stmt::Switch { test, cases } => {
                let discriminant = self.eval_expr(test, &env)?;
                let mut matched = None;
                let mut default_index = None;
                for (index, case) in cases.iter().enumerate() {
                    match &case.test {
                        Some(label) => {
                            let value = self.eval_expr(label, &env)?;
                            if strict_eq(&discriminant, &value) {
                                matched = Some(index);
                                break;
                            }
                        }
                        None => default_index = Some(index),
                    }
                }
                let Some(begin) = matched.or(default_index) else {
                    return Ok(Value::Undefined);
                };
                for case in &cases[begin..] {
                    match self.exec_stmts(&case.body, env.clone()) {
                        Ok(_) => {}
                        Err(Signal::Break) => break,
                        Err(other) => return Err(other),
                    }
                }
                Ok(Value::Undefined)
            }
            Stmt::ForEach {
                kind,
                decl: _,
                target,
                iterable,
                body,
            } => {
                let value = self.eval_expr(iterable, &env)?;
                let items: Vec<Value> = match kind {
                    ForEachKind::In => self
                        .for_each_keys(&value)
                        .into_iter()
                        .map(Value::Str)
                        .collect(),
                    ForEachKind::Of => self.for_each_values(&value)?,
                    ForEachKind::OfAwait => self.for_await_values(&value)?,
                };
                for item in items {
                    self.tick()?;
                    self.bind_pattern(target, item, &env)?;
                    match self.exec_stmt(body, env.clone()) {
                        Ok(_) => {}
                        Err(Signal::Break) => break,
                        Err(Signal::Continue) => {}
                        Err(other) => return Err(other),
                    }
                }
                Ok(Value::Undefined)
            }
            Stmt::Destructure { kind, pattern, init } => {
                let value = self.eval_expr(init, &env)?;
                let target = match kind {
                    VarKind::Var => Self::var_env(&env),
                    _ => env.clone(),
                };
                self.bind_pattern(pattern, value, &target)?;
                Ok(Value::Undefined)
            }
            Stmt::Break => Err(Signal::Break),
            Stmt::Continue => Err(Signal::Continue),
            Stmt::Import { .. }
            | Stmt::ExportDecl { .. }
            | Stmt::ExportNamed { .. }
            | Stmt::ExportAll { .. }
            | Stmt::ExportDefaultExpr(_)
            | Stmt::ExportDefaultDecl(_) => Err(Signal::Throw(self.error_value(
                "SyntaxError",
                "import/export is only valid in a module",
            ))),
            Stmt::Throw(expr) => {
                let value = self.eval_expr(expr, &env)?;
                Err(Signal::Throw(value))
            }
            Stmt::Try {
                body,
                catch,
                finally,
            } => {
                let mut result = self.exec_stmts(body, env.clone());
                if catch.is_some() && matches!(&result, Err(Signal::Throw(_))) {
                    let old = std::mem::replace(&mut result, Ok(Value::Undefined));
                    if let Err(Signal::Throw(thrown)) = old {
                        let (param, catch_body) = catch.as_ref().unwrap();
                        let catch_env = Self::child_env(env.clone());
                        if let Some(name) = param {
                            catch_env
                                .lock().unwrap_or_else(|p| p.into_inner())
                                .vars
                                .insert(name.clone(), thrown);
                        }
                        result = self.exec_stmts(catch_body, catch_env);
                    } else {
                        result = old;
                    }
                }
                if let Some(finally_body) = finally {
                    let finally_result = self.exec_stmts(finally_body, env);
                    if finally_result.is_err() {
                        result = finally_result;
                    }
                }
                result
            }
        }
    }

    // ----- expressions --------------------------------------------------

    fn eval_expr(
        &mut self,
        expr: &Expr,
        env: &Arc<Mutex<Env>>,
    ) -> Result<Value, Signal> {
        match expr {
            Expr::Lit(lit) => Ok(match lit {
                Lit::Num(n) => Value::Num(*n),
                Lit::Str(s) => Value::Str(s.clone()),
                Lit::Bool(b) => Value::Bool(*b),
                Lit::Null => Value::Null,
                Lit::BigInt(digits) => digits
                    .parse::<i128>()
                    .map(Value::BigInt)
                    .unwrap_or(Value::Num(f64::NAN)),
            }),
            Expr::Template(parts) => {
                let mut out = String::new();
                for part in parts {
                    match part {
                        TemplatePart::Str(text) => out.push_str(text),
                        TemplatePart::Expr(expr) => {
                            let value = self.eval_expr(expr, env)?;
                            out.push_str(&to_string_value(&value));
                        }
                    }
                }
                Ok(Value::Str(out))
            }
            Expr::Regex { pattern, flags } => {
                match Regex::compile(pattern, flags) {
                    Ok(regex) => {
                        let id = self.alloc_regexp(regex);
                        Ok(Value::Obj(id))
                    }
                    Err(message) => Err(Signal::Throw(self.error_value("SyntaxError", &message))),
                }
            }
            Expr::Ident(name) => Ok(self.lookup_ident(env, name)),
            Expr::This => Ok(self.lookup_ident(env, "this")),
            Expr::Spread(inner) => self.eval_expr(inner, env),
            Expr::Array(items) => {
                let mut values = Vec::with_capacity(items.len());
                for item in items {
                    match item {
                        Expr::Spread(inner) => {
                            let value = self.eval_expr(inner, env)?;
                            values.extend(self.for_each_values(&value)?);
                        }
                        other => values.push(self.eval_expr(other, env)?),
                    }
                }
                let id = self.alloc(ObjKind::Array(values));
                Ok(Value::Obj(id))
            }
            Expr::Object(entries) => {
                let id = self.alloc(ObjKind::Object);
                for entry in entries {
                    match entry {
                        ObjectEntry::Property(key, value_expr) => {
                            let value = self.eval_expr(value_expr, env)?;
                            self.set_prop(id, key, value);
                        }
                        ObjectEntry::ComputedProperty(key_expr, value_expr) => {
                            let key_value = self.eval_expr(key_expr, env)?;
                            let key = to_property_key(&key_value);
                            let value = self.eval_expr(value_expr, env)?;
                            self.set_prop(id, &key, value);
                        }
                        ObjectEntry::ComputedMethod(key_expr, function_expr) => {
                            let key_value = self.eval_expr(key_expr, env)?;
                            let key = to_property_key(&key_value);
                            let value = self.eval_expr(function_expr, env)?;
                            self.set_prop(id, &key, value);
                        }
                        ObjectEntry::ComputedGetter(key_expr, function_expr) => {
                            let key_value = self.eval_expr(key_expr, env)?;
                            let key = to_property_key(&key_value);
                            if let Value::Obj(fid) = self.eval_expr(function_expr, env)? {
                                self.heap[id.0]
                                    .lock().unwrap_or_else(|p| p.into_inner())
                                    .accessors
                                    .entry(key)
                                    .or_default()
                                    .get = Some(fid);
                            }
                        }
                        ObjectEntry::ComputedSetter(key_expr, function_expr) => {
                            let key_value = self.eval_expr(key_expr, env)?;
                            let key = to_property_key(&key_value);
                            if let Value::Obj(fid) = self.eval_expr(function_expr, env)? {
                                self.heap[id.0]
                                    .lock().unwrap_or_else(|p| p.into_inner())
                                    .accessors
                                    .entry(key)
                                    .or_default()
                                    .set = Some(fid);
                            }
                        }
                        ObjectEntry::Getter(key, function_expr) => {
                            if let Value::Obj(fid) = self.eval_expr(function_expr, env)? {
                                self.heap[id.0]
                                    .lock().unwrap_or_else(|p| p.into_inner())
                                    .accessors
                                    .entry(key.clone())
                                    .or_default()
                                    .get = Some(fid);
                            }
                        }
                        ObjectEntry::Setter(key, function_expr) => {
                            if let Value::Obj(fid) = self.eval_expr(function_expr, env)? {
                                self.heap[id.0]
                                    .lock().unwrap_or_else(|p| p.into_inner())
                                    .accessors
                                    .entry(key.clone())
                                    .or_default()
                                    .set = Some(fid);
                            }
                        }
                        ObjectEntry::Spread(expr) => {
                            let source = self.eval_expr(expr, env)?;
                            if let Value::Obj(source_id) = source {
                                let keys = object_key_list(self, source_id, false);
                                for key in keys {
                                    let value =
                                        self.read_member(Value::Obj(source_id), &key)?;
                                    self.heap[id.0]
                                        .lock().unwrap_or_else(|p| p.into_inner())
                                        .props
                                        .insert(key, value);
                                }
                            }
                        }
                    }
                }
                Ok(Value::Obj(id))
            }
            Expr::Function { name, params, body, is_async, generator } => {
                let self_env = name.as_ref().map(|_| {
                    Arc::new(Mutex::new(Env {
                        vars: BTreeMap::new(),
                        parent: Some(env.clone()),
                        var_scope: false,
                        imports: BTreeMap::new(),
                        export_targets: BTreeMap::new(),
                    }))
                });
                let user = UserFn {
                    params: params.clone(),
                    body: body.clone(),
                    env: self_env
                        .as_ref()
                        .map(|scope| scope.clone())
                        .unwrap_or_else(|| env.clone()),
                    arrow: false,
                    is_async: *is_async,
                    generator: *generator,
                    uses_arguments: body_uses_arguments(body),
                };
                let id = self.alloc(ObjKind::Function {
                    f: Func::User(user),
                    name: name.clone(),
                });
                if let (Some(name), Some(scope)) = (name.as_ref(), self_env.as_ref()) {
                    scope
                        .lock().unwrap_or_else(|p| p.into_inner())
                        .vars
                        .insert(name.clone(), Value::Obj(id));
                }
                Ok(Value::Obj(id))
            }
            Expr::Arrow { params, body, is_async } => {
                let body = match body {
                    ArrowBody::Block(stmts) => stmts.clone(),
                    ArrowBody::Expr(expr) => Arc::new(vec![Stmt::Return(Some((**expr).clone()))]),
                };
                let uses_arguments = body_uses_arguments(&body);
                let user = UserFn {
                    params: params.clone(),
                    body,
                    env: env.clone(),
                    arrow: true,
                    is_async: *is_async,
                    generator: false,
                    uses_arguments,
                };
                let id = self.alloc(ObjKind::Function {
                    f: Func::User(user),
                    name: None,
                });
                Ok(Value::Obj(id))
            }
            Expr::Await(inner) => {
                let value = self.eval_expr(inner, env)?;
                self.await_value(value)
            }
            Expr::Yield(inner) => match inner {
                Some(inner) => self.eval_expr(inner, env),
                None => Ok(Value::Undefined),
            },
            Expr::YieldStar(inner) => self.eval_expr(inner, env),
            Expr::Class { name, super_class, methods, fields } => {
                let class_name = name.clone().unwrap_or_default();
                self.eval_class(&class_name, super_class.as_deref(), methods, fields, env)
            }
            Expr::Member { object, prop } => {
                let receiver = self.eval_expr(object, env)?;
                let key = self.member_key(prop, env)?;
                self.read_member(receiver, &key)
            }
            Expr::OptionalMember { object, prop } => {
                let receiver = self.eval_expr(object, env)?;
                if matches!(receiver, Value::Null | Value::Undefined) {
                    return Ok(Value::Undefined);
                }
                let key = self.member_key(prop, env)?;
                self.read_member(receiver, &key)
            }
            Expr::OptionalCall { callee, args } => {
                let target = self.eval_expr(callee, env)?;
                if matches!(target, Value::Null | Value::Undefined) {
                    return Ok(Value::Undefined);
                }
                let values = self.eval_args(args, env)?;
                self.call_value(target, Value::Undefined, &values, false)
            }
            Expr::DynamicImport(specifier) => {
                let value = self.eval_expr(specifier, env)?;
                let Value::Str(spec) = value else {
                    let error = self.error_value("TypeError", "import() specifier must be a string");
                    let promise = self.alloc(ObjKind::Promise(PromiseState::Rejected(error)));
                    self.rejected_promises.push(promise);
                    return Ok(Value::Obj(promise));
                };
                match self.dynamic_import(&spec) {
                    Ok(namespace) => {
                        let promise = self
                            .alloc(ObjKind::Promise(PromiseState::Fulfilled(namespace)));
                        Ok(Value::Obj(promise))
                    }
                    Err(error) => {
                        let error_value = self.error_value(&error.name, &error.message);
                        let promise =
                            self.alloc(ObjKind::Promise(PromiseState::Rejected(error_value)));
                        self.rejected_promises.push(promise);
                        Ok(Value::Obj(promise))
                    }
                }
            }
            Expr::Call { callee, args, new } => {
                self.eval_call(callee, args, *new, env)
            }
            Expr::Unary { op: UnaryOp::Delete, expr, .. } => self.eval_delete(expr, env),
            Expr::Unary { op, expr, .. } => {
                let value = self.eval_expr(expr, env)?;
                self.eval_unary(*op, expr, value, env)
            }
            Expr::Update { op, target, prefix } => {
                let current = self.eval_expr(target, env)?;
                let old = to_number(&current);
                let new_value = match op {
                    UpdateOp::Increment => old + 1.0,
                    UpdateOp::Decrement => old - 1.0,
                };
                self.assign_target(target, Value::Num(new_value), env)?;
                Ok(Value::Num(if *prefix { new_value } else { old }))
            }
            Expr::Binary { op, left, right } => {
                let l = self.eval_expr(left, env)?;
                let r = self.eval_expr(right, env)?;
                self.eval_binary(*op, l, r)
            }
            Expr::Logical { op, left, right } => {
                let l = self.eval_expr(left, env)?;
                let take_right = match op {
                    LogOp::And => !truthy(&l),
                    LogOp::Or => truthy(&l),
                    LogOp::Nullish => !matches!(l, Value::Null | Value::Undefined),
                };
                if take_right {
                    Ok(l)
                } else {
                    self.eval_expr(right, env)
                }
            }
            Expr::Assign { op, target, value } => {
                if matches!(target.as_ref(), Expr::Array(_) | Expr::Object(_)) {
                    if *op != AssignOp::Set {
                        return Err(Signal::fatal("invalid assignment target"));
                    }
                    let rhs = self.eval_expr(value, env)?;
                    self.assign_destructure_expr(target, rhs.clone(), env)?;
                    return Ok(rhs);
                }
                enum Slot<'a> {
                    Ident(&'a str),
                    Member(Value, String),
                }
                // ECMAScript evaluates the assignment target reference before the
                // right-hand side; a chained `(o.p = {...}).x = o.p.y = ...`
                // depends on that order.
                let slot = match target.as_ref() {
                    Expr::Ident(name) => Slot::Ident(name),
                    Expr::Member { object, prop } => {
                        let receiver = self.eval_expr(object, env)?;
                        let key = self.member_key(prop, env)?;
                        Slot::Member(receiver, key)
                    }
                    _ => return Err(Signal::fatal("invalid assignment target")),
                };
                let current = match op {
                    AssignOp::Set | AssignOp::Or | AssignOp::And | AssignOp::Nullish => None,
                    _ => Some(match &slot {
                        Slot::Ident(name) => self.lookup_ident(env, name),
                        Slot::Member(receiver, key) => {
                            self.read_member(receiver.clone(), key)?
                        }
                    }),
                };
                if matches!(op, AssignOp::Or | AssignOp::And | AssignOp::Nullish) {
                    let current_value = match &slot {
                        Slot::Ident(name) => self.lookup_ident(env, name),
                        Slot::Member(receiver, key) => {
                            self.read_member(receiver.clone(), key)?
                        }
                    };
                    let take_rhs = match op {
                        AssignOp::Or => !truthy(&current_value),
                        AssignOp::And => truthy(&current_value),
                        AssignOp::Nullish => {
                            matches!(current_value, Value::Null | Value::Undefined)
                        }
                        _ => unreachable!(),
                    };
                    if !take_rhs {
                        return Ok(current_value);
                    }
                    let rhs = self.eval_expr(value, env)?;
                    match &slot {
                        Slot::Ident(name) => self.assign_ident(env, name, rhs.clone()),
                        Slot::Member(receiver, key) => {
                            self.write_member(receiver.clone(), key, rhs.clone())?
                        }
                    }
                    return Ok(rhs);
                }
                let rhs = self.eval_expr(value, env)?;
                let new_value = match op {
                    AssignOp::Set => rhs,
                    _ => {
                        let current = current.unwrap_or(Value::Undefined);
                        let combined = match op {
                            AssignOp::Add => binary_add(current, rhs),
                            AssignOp::Sub => Ok(binary_num(current, rhs, |a, b| a - b)),
                            AssignOp::Mul => Ok(binary_num(current, rhs, |a, b| a * b)),
                            AssignOp::Div => Ok(binary_num(current, rhs, |a, b| a / b)),
                            AssignOp::Rem => Ok(binary_num(current, rhs, |a, b| a % b)),
                            AssignOp::Exp => Ok(Value::Num(to_number(&current).powf(to_number(&rhs)))),
                            AssignOp::BitAnd => {
                                Ok(Value::Num((to_int32(&current) & to_int32(&rhs)) as f64))
                            }
                            AssignOp::BitOr => {
                                Ok(Value::Num((to_int32(&current) | to_int32(&rhs)) as f64))
                            }
                            AssignOp::BitXor => {
                                Ok(Value::Num((to_int32(&current) ^ to_int32(&rhs)) as f64))
                            }
                            AssignOp::Shl => Ok(Value::Num(
                                to_int32(&current)
                                    .wrapping_shl(to_uint32(&rhs) & 31) as f64,
                            )),
                            AssignOp::Shr => Ok(Value::Num(
                                to_int32(&current).wrapping_shr(to_uint32(&rhs) & 31) as f64,
                            )),
                            AssignOp::UShr => Ok(Value::Num(
                                ((to_int32(&current) as u32) >> (to_uint32(&rhs) & 31)) as f64,
                            )),
                            AssignOp::Set | AssignOp::Or | AssignOp::And | AssignOp::Nullish => {
                                unreachable!()
                            }
                        };
                        combined?
                    }
                };
                match &slot {
                    Slot::Ident(name) => self.assign_ident(env, name, new_value.clone()),
                    Slot::Member(receiver, key) => {
                        self.write_member(receiver.clone(), key, new_value.clone())?
                    }
                }
                Ok(new_value)
            }
            Expr::Conditional { test, then, els } => {
                let condition = self.eval_expr(test, env)?;
                if truthy(&condition) {
                    self.eval_expr(then, env)
                } else {
                    self.eval_expr(els, env)
                }
            }
            Expr::Sequence(items) => {
                let mut last = Value::Undefined;
                for item in items {
                    last = self.eval_expr(item, env)?;
                }
                Ok(last)
            }
            Expr::Super => Err(Signal::fatal(
                "super is only valid inside a class method or constructor",
            )),
        }
    }

    fn member_key(
        &mut self,
        prop: &MemberProp,
        env: &Arc<Mutex<Env>>,
    ) -> Result<String, Signal> {
        match prop {
            MemberProp::Named(name) => {
                // A `#name` that reached evaluation unrewritten is private
                // syntax outside the class body that declared it. A string
                // key such as `obj['#id']` is a computed property and never
                // takes this arm (job 00000283: the companion's `$('#...')`).
                if name.starts_with('#') {
                    return Err(Signal::Throw(self.error_value(
                        "TypeError",
                        "private name is not accessible outside its class",
                    )));
                }
                Ok(name.clone())
            }
            MemberProp::Computed(expr) => {
                let value = self.eval_expr(expr, env)?;
                Ok(to_property_key(&value))
            }
        }
    }

    /// Property read that invokes accessor getters (Object.defineProperty
    /// `get:` descriptors), walking the prototype chain, before data lookup.
    fn read_member(&mut self, receiver: Value, key: &str) -> Result<Value, Signal> {
        if key.starts_with('\u{1}') {
            let Some(start) = (match &receiver {
                Value::Obj(id) => Some(*id),
                _ => None,
            }) else {
                return Ok(Value::Undefined);
            };
            let Some((brand, name)) = parse_private_key(key) else {
                return Ok(Value::Undefined);
            };
            if !self.heap[start.0].lock().unwrap_or_else(|p| p.into_inner()).private_brands.contains(&brand) {
                return Err(Signal::Throw(self.error_value(
                    "TypeError",
                    "private field is not accessible on this object",
                )));
            }
            let own_getter = self.heap[start.0]
                .lock().unwrap_or_else(|p| p.into_inner())
                .private_accessors
                .get(key)
                .and_then(|accessor| accessor.get);
            if let Some(getter_id) = own_getter {
                return self.call_value(Value::Obj(getter_id), receiver, &[], false);
            }
            let own = self.heap[start.0].lock().unwrap_or_else(|p| p.into_inner()).private_props.get(key).cloned();
            if let Some(value) = own {
                return Ok(value);
            }
            let brand_getter = self
                .private_brands
                .get(&brand)
                .and_then(|branch| branch.accessors.get(name))
                .and_then(|accessor| accessor.get);
            if let Some(getter_id) = brand_getter {
                return self.call_value(Value::Obj(getter_id), receiver, &[], false);
            }
            let method = self
                .private_brands
                .get(&brand)
                .and_then(|branch| branch.props.get(name))
                .cloned();
            if let Some(value) = method {
                return Ok(value);
            }
            return Ok(Value::Undefined);
        }
        // Every function has a default `.prototype` object (the JS constructor
        // prototype). Materialize it lazily so shim/prototype setup and method
        // assignments work without allocating it at every function creation.
        if key == "prototype" {
            if let Value::Obj(fid) = receiver {
                let (is_function, has_prototype) = {
                    let object = self.heap[fid.0].lock().unwrap_or_else(|p| p.into_inner());
                    let is_function = matches!(object.kind, ObjKind::Function { .. });
                    let has_prototype = object.props.contains_key("prototype")
                        || object.accessors.contains_key("prototype");
                    (is_function, has_prototype)
                };
                if is_function && !has_prototype {
                    let pid = self.alloc(ObjKind::Object);
                    self.set_prop(pid, "constructor", Value::Obj(fid));
                    self.set_prop(fid, "prototype", Value::Obj(pid));
                    return Ok(Value::Obj(pid));
                }
            }
        }
        if let Value::Obj(start) = receiver {
            let mut current = Some(start);
            while let Some(id) = current {
                let (getter, data, prototype) = {
                    let object = self.heap[id.0].lock().unwrap_or_else(|p| p.into_inner());
                    let getter = object.accessors.get(key).and_then(|accessor| accessor.get);
                    let data = if getter.is_some() {
                        None
                    } else {
                        match &object.kind {
                            ObjKind::Array(elements) => {
                                if key == "length" {
                                    Some(Value::Num(elements.len() as f64))
                                } else if let Ok(index) = key.parse::<usize>() {
                                    elements.get(index).cloned()
                                } else {
                                    object.props.get(key).cloned()
                                }
                            }
                            ObjKind::Map(entries) => {
                                if key == "size" {
                                    Some(Value::Num(entries.len() as f64))
                                } else {
                                    object.props.get(key).cloned()
                                }
                            }
                            ObjKind::Set(items) => {
                                if key == "size" {
                                    Some(Value::Num(items.len() as f64))
                                } else {
                                    object.props.get(key).cloned()
                                }
                            }
                            ObjKind::ArrayBuffer(bytes) => {
                                if key == "byteLength" {
                                    Some(Value::Num(bytes.len() as f64))
                                } else {
                                    object.props.get(key).cloned()
                                }
                            }
                            ObjKind::TypedArray { kind, buffer, byte_offset, length } => match key {
                                "length" => Some(Value::Num(*length as f64)),
                                "byteLength" => Some(Value::Num((*length * kind.size()) as f64)),
                                "byteOffset" => Some(Value::Num(*byte_offset as f64)),
                                "buffer" => Some(Value::Obj(*buffer)),
                                other => match other.parse::<usize>() {
                                    Ok(index) => Some(self.typed_get(*kind, *buffer, *byte_offset, *length, index)),
                                    Err(_) => object.props.get(other).cloned(),
                                },
                            },
                            ObjKind::DataView { buffer, byte_offset, byte_length } => match key {
                                "byteLength" => Some(Value::Num(*byte_length as f64)),
                                "byteOffset" => Some(Value::Num(*byte_offset as f64)),
                                "buffer" => Some(Value::Obj(*buffer)),
                                other => object.props.get(other).cloned(),
                            },
                            ObjKind::Function { f, .. } => {
                                if let Some(value) = object.props.get(key) {
                                    Some(value.clone())
                                } else {
                                    match key {
                                        "length" => Some(Value::Num(match f {
                                            Func::User(user) => user.params.len() as f64,
                                            Func::Native(_) => 0.0,
                                        })),
                                        "name" => Some(Value::Str(match &object.kind {
                                            ObjKind::Function { name, .. } => name
                                                .clone()
                                                .unwrap_or_default(),
                                            _ => String::new(),
                                        })),
                                        _ => None,
                                    }
                                }
                            }
                            _ => object.props.get(key).cloned(),
                        }
                    };
                    let prototype = object.prototype;
                    (getter, data, prototype)
                };
                if let Some(getter_id) = getter {
                    return self.call_value(Value::Obj(getter_id), receiver, &[], false);
                }
                if let Some(value) = data {
                    return Ok(value);
                }
                current = prototype;
            }
            return Ok(self.member_value(receiver, key));
        }
        Ok(self.member_value(receiver, key))
    }

    /// Property write: invoke an inherited/own accessor setter, otherwise
    /// create/update an own data property on the receiver object.
    fn write_member(&mut self, receiver: Value, key: &str, value: Value) -> Result<(), Signal> {
        let start = match receiver {
            Value::Obj(id) => id,
            other => {
                let kind = match other {
                    Value::Undefined => "undefined",
                    Value::Null => "null",
                    Value::Bool(_) => "boolean",
                    Value::Num(_) => "number",
                    Value::BigInt(_) => "bigint",
                    Value::Symbol(_, _) => "symbol",
                    Value::Str(_) => "string",
                    Value::Obj(_) => "object",
                };
                return Err(Signal::Throw(self.error_value(
                    "TypeError",
                    &format!("cannot set property '{key}' on {kind}"),
                )));
            }
        };
        if key.starts_with('\u{1}') {
            let Some((brand, name)) = parse_private_key(key) else {
                return Ok(());
            };
            if !self.heap[start.0].lock().unwrap_or_else(|p| p.into_inner()).private_brands.contains(&brand) {
                return Err(Signal::Throw(self.error_value(
                    "TypeError",
                    "private field is not accessible on this object",
                )));
            }
            let own_setter = self.heap[start.0]
                .lock().unwrap_or_else(|p| p.into_inner())
                .private_accessors
                .get(key)
                .and_then(|accessor| accessor.set);
            if let Some(setter_id) = own_setter {
                self.call_value(Value::Obj(setter_id), Value::Obj(start), &[value], false)?;
                return Ok(());
            }
            let brand_setter = self
                .private_brands
                .get(&brand)
                .and_then(|branch| branch.accessors.get(name))
                .and_then(|accessor| accessor.set);
            if let Some(setter_id) = brand_setter {
                self.call_value(Value::Obj(setter_id), Value::Obj(start), &[value], false)?;
                return Ok(());
            }
            self.heap[start.0]
                .lock().unwrap_or_else(|p| p.into_inner())
                .private_props
                .insert(key.to_string(), value);
            return Ok(());
        }
        if self.heap[start.0].lock().unwrap_or_else(|p| p.into_inner()).frozen {
            return Ok(());
        }
        let mut current = Some(start);
        while let Some(id) = current {
            let (accessor, prototype) = {
                let object = self.heap[id.0].lock().unwrap_or_else(|p| p.into_inner());
                (object.accessors.get(key).cloned(), object.prototype)
            };
            if let Some(accessor) = accessor {
                if let Some(setter_id) = accessor.set {
                    self.call_value(Value::Obj(setter_id), Value::Obj(start), &[value], false)?;
                }
                // Getter-only accessor: sloppy-mode set is a no-op; do not
                // create a shadowing data property.
                return Ok(());
            }
            current = prototype;
        }
        self.set_prop(start, key, value);
        Ok(())
    }

    fn member_value(&self, receiver: Value, key: &str) -> Value {
        match receiver {
            Value::Obj(id) => self.get_prop(id, key),
            Value::Str(s) => {
                // String methods are dispatched on call; property access is
                // limited to length and numeric indices.
                if key == "length" {
                    Value::Num(s.chars().count() as f64)
                } else if let Ok(index) = key.parse::<usize>() {
                    s.chars()
                        .nth(index)
                        .map(|c| Value::Str(c.to_string()))
                        .unwrap_or(Value::Undefined)
                } else {
                    Value::Undefined
                }
            }
            _ => Value::Undefined,
        }
    }

    fn assign_target(
        &mut self,
        target: &Expr,
        value: Value,
        env: &Arc<Mutex<Env>>,
    ) -> Result<(), Signal> {
        match target {
            Expr::Ident(name) => {
                self.assign_ident(env, name, value);
                Ok(())
            }
            Expr::Member { object, prop } => {
                let receiver = self.eval_expr(object, env)?;
                let key = self.member_key(prop, env)?;
                self.write_member(receiver, &key, value)
            }
            _ => Err(Signal::fatal("invalid assignment target")),
        }
    }

    fn eval_delete(
        &mut self,
        target: &Expr,
        env: &Arc<Mutex<Env>>,
    ) -> Result<Value, Signal> {
        match target {
            Expr::Member { object, prop } => {
                let receiver = self.eval_expr(object, env)?;
                let key = self.member_key(prop, env)?;
                if let Value::Obj(id) = receiver {
                    let mut object = self.heap[id.0].lock().unwrap_or_else(|p| p.into_inner());
                    object.props.remove(&key);
                    object.accessors.remove(&key);
                    if let ObjKind::Array(elements) = &mut object.kind {
                        if let Ok(index) = key.parse::<usize>() {
                            if index < elements.len() {
                                elements[index] = Value::Undefined;
                            }
                        }
                    }
                }
                Ok(Value::Bool(true))
            }
            Expr::Ident(name) => {
                let mut current = Some(env.clone());
                while let Some(scope) = current {
                    if scope.lock().unwrap_or_else(|p| p.into_inner()).vars.contains_key(name) {
                        return Ok(Value::Bool(false));
                    }
                    current = scope.lock().unwrap_or_else(|p| p.into_inner()).parent.clone();
                }
                if self.global_has(name) {
                    self.heap[self.global_obj.0].lock().unwrap_or_else(|p| p.into_inner()).props.remove(name);
                }
                Ok(Value::Bool(true))
            }
            _ => Ok(Value::Bool(true)),
        }
    }

    fn eval_unary(
        &mut self,
        op: UnaryOp,
        expr: &Expr,
        value: Value,
        env: &Arc<Mutex<Env>>,
    ) -> Result<Value, Signal> {
        match op {
            UnaryOp::Neg => Ok(Value::Num(-to_number(&value))),
            UnaryOp::Plus => Ok(Value::Num(to_number(&value))),
            UnaryOp::Not => Ok(Value::Bool(!truthy(&value))),
            UnaryOp::BitNot => {
                let n = to_number(&value) as i32;
                Ok(Value::Num(!n as f64))
            }
            UnaryOp::Void => Ok(Value::Undefined),
            UnaryOp::Delete => Ok(Value::Bool(true)),
            UnaryOp::Typeof => {
                // `typeof unresolvableIdentifier` is "undefined", not a throw.
                if let Expr::Ident(name) = expr {
                    if matches!(self.lookup_ident(env, name), Value::Undefined)
                        && !self.global_has(name)
                    {
                        return Ok(Value::Str("undefined".to_string()));
                    }
                }
                let kind = if self.is_function(&value) {
                    "function"
                } else {
                    type_of(&value)
                };
                Ok(Value::Str(kind.to_string()))
            }
        }
    }

    fn global_has(&self, name: &str) -> bool {
        let object = self.heap[self.global_obj.0].lock().unwrap_or_else(|p| p.into_inner());
        object.props.contains_key(name)
    }

    fn eval_binary(&mut self, op: BinOp, l: Value, r: Value) -> Result<Value, Signal> {
        match op {
            BinOp::Add => binary_add(l, r),
            BinOp::Sub => Ok(binary_num(l, r, |a, b| a - b)),
            BinOp::Mul => Ok(binary_num(l, r, |a, b| a * b)),
            BinOp::Div => Ok(binary_num(l, r, |a, b| a / b)),
            BinOp::Rem => Ok(binary_num(l, r, |a, b| a % b)),
            BinOp::Exp => Ok(Value::Num(to_number(&l).powf(to_number(&r)))),
            BinOp::Eq => Ok(Value::Bool(loose_eq(&l, &r))),
            BinOp::Ne => Ok(Value::Bool(!loose_eq(&l, &r))),
            BinOp::StrictEq => Ok(Value::Bool(strict_eq(&l, &r))),
            BinOp::StrictNe => Ok(Value::Bool(!strict_eq(&l, &r))),
            BinOp::Lt | BinOp::Le | BinOp::Gt | BinOp::Ge => compare_values(op, l, r),
            BinOp::BitAnd => Ok(Value::Num((to_int32(&l) & to_int32(&r)) as f64)),
            BinOp::BitOr => Ok(Value::Num((to_int32(&l) | to_int32(&r)) as f64)),
            BinOp::BitXor => Ok(Value::Num((to_int32(&l) ^ to_int32(&r)) as f64)),
            BinOp::Shl => Ok(Value::Num(
                (to_int32(&l).wrapping_shl(to_uint32(&r) & 31)) as f64,
            )),
            BinOp::Shr => Ok(Value::Num(
                (to_int32(&l).wrapping_shr(to_uint32(&r) & 31)) as f64,
            )),
            BinOp::UShr => Ok(Value::Num(
                ((to_int32(&l) as u32) >> (to_uint32(&r) & 31)) as f64,
            )),
            BinOp::In => {
                let key = to_property_key(&l);
                let found = match r {
                    Value::Obj(id) => self.has_property(id, &key),
                    _ => false,
                };
                Ok(Value::Bool(found))
            }
            BinOp::InstanceOf => {
                let hit = match (l, r) {
                    (Value::Obj(obj), Value::Obj(ctor)) => {
                        let proto = self.read_member(Value::Obj(ctor), "prototype")?;
                        match proto {
                            Value::Obj(proto_id) => {
                                let mut current = self.heap[obj.0].lock().unwrap_or_else(|p| p.into_inner()).prototype;
                                let mut hit = false;
                                while let Some(id) = current {
                                    if id == proto_id {
                                        hit = true;
                                        break;
                                    }
                                    current = self.heap[id.0].lock().unwrap_or_else(|p| p.into_inner()).prototype;
                                }
                                hit
                            }
                            _ => false,
                        }
                    }
                    _ => false,
                };
                Ok(Value::Bool(hit))
            }
        }
    }

    fn eval_args(
        &mut self,
        args: &[Expr],
        env: &Arc<Mutex<Env>>,
    ) -> Result<Vec<Value>, Signal> {
        let mut values = Vec::with_capacity(args.len());
        for arg in args {
            match arg {
                Expr::Spread(inner) => {
                    let value = self.eval_expr(inner, env)?;
                    values.extend(self.for_each_values(&value)?);
                }
                other => values.push(self.eval_expr(other, env)?),
            }
        }
        Ok(values)
    }

    fn eval_call(
        &mut self,
        callee: &Expr,
        args: &[Expr],
        is_new: bool,
        env: &Arc<Mutex<Env>>,
    ) -> Result<Value, Signal> {
        if let Expr::Member { object, prop } = callee {
            if matches!(**object, Expr::Super) {
                let super_proto = self.lookup_ident(env, "__super_proto__");
                if !matches!(super_proto, Value::Obj(_)) {
                    return Err(Signal::Throw(
                        self.error_value("TypeError", "super member used without a superclass"),
                    ));
                }
                let key = self.member_key(prop, env)?;
                let values = self.eval_args(args, env)?;
                let method = self.read_member(super_proto, &key)?;
                let this_value = self.lookup_ident(env, "this");
                return self.call_value(method, this_value, &values, false);
            }
        }
        if matches!(callee, Expr::Super) {
            let super_ctor = self.lookup_ident(env, "__super_ctor__");
            if !self.is_function(&super_ctor) {
                return Err(Signal::Throw(
                    self.error_value("TypeError", "super() used without a superclass constructor"),
                ));
            }
            let values = self.eval_args(args, env)?;
            let this_value = self.lookup_ident(env, "this");
            return self.call_value(super_ctor, this_value, &values, false);
        }
        // Method call: `receiver.key(args)`.
        if let Expr::Member { object, prop } = callee {
            let receiver = self.eval_expr(object, env)?;
            let key = self.member_key(prop, env)?;
            let values = self.eval_args(args, env)?;

            if let Value::Obj(id) = receiver {
                let own = self.read_member(Value::Obj(id), &key)?;
                if self.is_function(&own) {
                    return self.call_value(own, receiver, &values, is_new);
                }
                match self.kind_tag(id) {
                    "array" => return self.call_array_method(id, &key, &values),
                    "promise" => return self.call_promise_method(id, &key, &values),
                    "regexp" => return self.call_regexp_method(id, &key, &values),
                    "map" => return self.call_map_method(id, &key, &values),
                    "set" => return self.call_set_method(id, &key, &values),
                    "weakmap" => return self.call_weakmap_method(id, &key, &values),
                    "weakset" => return self.call_weakset_method(id, &key, &values),
                    "typed" => return self.call_typed_method(id, &key, &values),
                    "dataview" => return self.call_dataview_method(id, &key, &values),
                    _ => {}
                }
                return Err(Signal::Throw(self.error_value(
                    "TypeError",
                    &format!("{key} is not a function"),
                )));
            }
            if let Value::Str(text) = &receiver {
                return self.call_string_method(text, &key, &values);
            }
            if let Value::Num(n) = &receiver {
                return self.call_number_method(*n, &key, &values);
            }
            return Err(Signal::Throw(self.error_value(
                "TypeError",
                &format!("method call '{key}' on a non-object"),
            )));
        }

        if let Expr::Function { name, params, body, is_async, generator } = callee {
            let user = UserFn {
                params: params.clone(),
                body: body.clone(),
                env: env.clone(),
                arrow: false,
                is_async: *is_async,
                generator: *generator,
                uses_arguments: body_uses_arguments(body),
            };
            let id = self.alloc(ObjKind::Function {
                f: Func::User(user),
                name: name.clone(),
            });
            let values = self.eval_args(args, env)?;
            return self.call_value(Value::Obj(id), Value::Undefined, &values, is_new);
        }
        // A bare identifier call names the callee when it is not a function;
        // "value is not a function" hid which global was missing (job 00000458).
        if let Expr::Ident(name) = callee {
            let func = self.eval_expr(callee, env)?;
            let values = self.eval_args(args, env)?;
            if let Value::Obj(id) = &func {
                let is_function = {
                    let object = self.heap[id.0].lock().unwrap_or_else(|p| p.into_inner());
                    matches!(object.kind, ObjKind::Function { .. })
                };
                if !is_function {
                    return Err(Signal::Throw(self.error_value(
                        "TypeError",
                        &format!("{name} is not a function"),
                    )));
                }
            }
            let this = Value::Obj(self.global_obj);
            return self.call_value(func, this, &values, is_new);
        }
        let func = self.eval_expr(callee, env)?;
        let values = self.eval_args(args, env)?;
        let this = Value::Obj(self.global_obj);
        self.call_value(func, this, &values, is_new)
    }

    fn call_value(
        &mut self,
        func: Value,
        this: Value,
        args: &[Value],
        is_new: bool,
    ) -> Result<Value, Signal> {
        let id = match func {
            Value::Obj(id) => id,
            _ => {
                return Err(Signal::Throw(
                    self.error_value("TypeError", "value is not callable"),
                ))
            }
        };
        let extracted = {
            let object = self.heap[id.0].lock().unwrap_or_else(|p| p.into_inner());
            match &object.kind {
                ObjKind::Function { f, .. } => Some(f.clone()),
                _ => None,
            }
        };
        let f = match extracted {
            Some(f) => f,
            None => {
                // Name the callee's kind so pump errors say what was
                // actually called (job 00000420: a bare "value is not a
                // function" hid an XHR completion slot holding an object).
                let tag = self.kind_tag(id);
                return Err(Signal::Throw(
                    self.error_value("TypeError", &format!("value is not a function ({tag})"))
                ));
            }
        };

        match f {
            Func::Native(native) => native(self, args, this, is_new),
            Func::User(user) => {
                self.call_stack.push(id);
                let outcome = self.call_user_fn(user, id, this, args, is_new);
                self.call_stack.pop();
                outcome
            }
        }
    }

    fn call_user_fn(
        &mut self,
        user: UserFn,
        id: ObjId,
        this: Value,
        args: &[Value],
        is_new: bool,
    ) -> Result<Value, Signal> {
        self.call_depth += 1;
        if self.call_depth > self.max_call_depth {
            self.call_depth = self.call_depth.saturating_sub(1);
            return Err(Signal::fatal("call stack budget exceeded"));
        }
        let call_env = Self::child_env(user.env.clone());
        call_env.lock().unwrap_or_else(|p| p.into_inner()).var_scope = true;
        // A named function expression sees its own name in scope (jQuery's
        // Callbacks.add recurses through its named helper n(t); without the
        // self-binding n resolved to an enclosing var n object — job 00000458).
        // Bound before the parameters so a same-named parameter still shadows it.
        let self_name = {
            let object = self.heap[id.0].lock().unwrap_or_else(|p| p.into_inner());
            match &object.kind {
                ObjKind::Function {
                    name: Some(name), ..
                } => Some(name.clone()),
                _ => None,
            }
        };
        if let Some(name) = self_name {
            call_env
                .lock()
                .unwrap_or_else(|p| p.into_inner())
                .vars
                .insert(name, Value::Obj(id));
        }
        if !user.arrow && user.uses_arguments {
            let arguments = Value::Obj(self.alloc(ObjKind::Array(args.to_vec())));
            call_env
                .lock().unwrap_or_else(|p| p.into_inner())
                .vars
                .insert("arguments".to_string(), arguments);
        }
        self.bind_params(&user.params, args, &call_env)?;
        let this_value = if is_new {
            let object = self.alloc(ObjKind::Object);
            // `new Foo()` must link to Foo.prototype even when the caller never
            // read `.prototype` before: read_member materializes the lazy
            // prototype (with its own `constructor`, which jQuery's
            // isPlainObject checks) while the raw get_prop saw undefined and
            // left instances on Object.prototype (job 00000483).
            let proto = match self.read_member(Value::Obj(id), "prototype") {
                Ok(proto) => proto,
                Err(signal) => {
                    self.call_depth = self.call_depth.saturating_sub(1);
                    return Err(signal);
                }
            };
            if let Value::Obj(pid) = proto {
                self.heap[object.0].lock().unwrap_or_else(|p| p.into_inner()).prototype = Some(pid);
            }
            Value::Obj(object)
        } else if matches!(this, Value::Undefined | Value::Null) {
            Value::Obj(self.global_obj)
        } else {
            this
        };
        // `this` is exposed as an identifier binding for user methods.
        // Arrows keep the defining environment's `this` binding.
        if !user.arrow {
            call_env
                .lock().unwrap_or_else(|p| p.into_inner())
                .vars
                .insert("this".to_string(), this_value.clone());
        }

        if user.generator {
            let generator = suspend::make_generator_object(self, &user, call_env);
            self.call_depth = self.call_depth.saturating_sub(1);
            return Ok(Value::Obj(generator));
        }
        if user.is_async {
            let outcome = suspend::eval_user_async(self, &user, call_env);
            self.call_depth = self.call_depth.saturating_sub(1);
            return outcome;
        }
        let result = self.exec_stmts(&user.body, call_env);
        self.call_depth = self.call_depth.saturating_sub(1);
        match result {
            Err(Signal::Return(value)) => {
                if is_new {
                    if matches!(value, Value::Obj(_)) {
                        Ok(value)
                    } else {
                        Ok(this_value)
                    }
                } else {
                    Ok(value)
                }
            }
            Ok(_) if is_new => Ok(this_value),
            other => other,
        }
    }

    fn call_array_method(
        &mut self,
        id: ObjId,
        key: &str,
        args: &[Value],
    ) -> Result<Value, Signal> {
        match key {
            "join" => {
                let separator = args
                    .first()
                    .map(to_string_value)
                    .unwrap_or_else(|| ",".to_string());
                let object = self.heap[id.0].lock().unwrap_or_else(|p| p.into_inner());
                if let ObjKind::Array(elements) = &object.kind {
                    let parts: Vec<String> = elements.iter().map(to_string_value).collect();
                    Ok(Value::Str(parts.join(&separator)))
                } else {
                    Err(Signal::fatal("join on non-array"))
                }
            }
            "push" => {
                let mut object = self.heap[id.0].lock().unwrap_or_else(|p| p.into_inner());
                if let ObjKind::Array(elements) = &mut object.kind {
                    elements.extend_from_slice(args);
                    Ok(Value::Num(elements.len() as f64))
                } else {
                    Err(Signal::fatal("push on non-array"))
                }
            }
            "pop" => {
                let mut object = self.heap[id.0].lock().unwrap_or_else(|p| p.into_inner());
                if let ObjKind::Array(elements) = &mut object.kind {
                    Ok(elements.pop().unwrap_or(Value::Undefined))
                } else {
                    Err(Signal::fatal("pop on non-array"))
                }
            }
            "indexOf" => {
                let search = args.first().cloned().unwrap_or(Value::Undefined);
                let elements = {
                    let object = self.heap[id.0].lock().unwrap_or_else(|p| p.into_inner());
                    match &object.kind {
                        ObjKind::Array(elements) => elements.clone(),
                        _ => return Err(Signal::fatal("indexOf on non-array")),
                    }
                };
                let position = elements.iter().position(|value| strict_eq(value, &search));
                Ok(Value::Num(position.map(|i| i as f64).unwrap_or(-1.0)))
            }
            "map" | "filter" | "forEach" => {
                let elements = {
                    let object = self.heap[id.0].lock().unwrap_or_else(|p| p.into_inner());
                    match &object.kind {
                        ObjKind::Array(elements) => elements.clone(),
                        _ => return Err(Signal::fatal("array method on non-array")),
                    }
                };
                let callback = args.first().cloned().unwrap_or(Value::Undefined);
                let this_arg = args.get(1).cloned().unwrap_or(Value::Undefined);
                let mut collected: Vec<Value> = Vec::with_capacity(elements.len());
                for (index, item) in elements.iter().enumerate() {
                    let call_args = [item.clone(), Value::Num(index as f64), Value::Obj(id)];
                    let result =
                        self.call_value(callback.clone(), this_arg.clone(), &call_args, false)?;
                    match key {
                        "map" => collected.push(result),
                        "filter" => {
                            if truthy(&result) {
                                collected.push(item.clone());
                            }
                        }
                        _ => {}
                    }
                }
                if key == "forEach" {
                    Ok(Value::Undefined)
                } else {
                    let new_id = self.alloc(ObjKind::Array(collected));
                    Ok(Value::Obj(new_id))
                }
            }
            "slice" => {
                let elements = {
                    let object = self.heap[id.0].lock().unwrap_or_else(|p| p.into_inner());
                    match &object.kind {
                        ObjKind::Array(elements) => elements.clone(),
                        _ => return Err(Signal::fatal("slice on non-array")),
                    }
                };
                let len = elements.len() as isize;
                let start = args.first().map(to_number).unwrap_or(0.0) as isize;
                let begin = if start < 0 {
                    (len + start).max(0) as usize
                } else {
                    start.min(len) as usize
                };
                let end = match args.get(1) {
                    Some(value) => {
                        let e = to_number(value) as isize;
                        if e < 0 {
                            (len + e).max(0) as usize
                        } else {
                            e.min(len) as usize
                        }
                    }
                    None => elements.len(),
                }
                .max(begin);
                let sliced = elements[begin..end].to_vec();
                let new_id = self.alloc(ObjKind::Array(sliced));
                Ok(Value::Obj(new_id))
            }
            "splice" => {
                let removed = {
                    let mut object = self.heap[id.0].lock().unwrap_or_else(|p| p.into_inner());
                    if let ObjKind::Array(elements) = &mut object.kind {
                        let len = elements.len() as isize;
                        let start = args.first().map(to_number).unwrap_or(0.0) as isize;
                        let begin = if start < 0 {
                            (len + start).max(0) as usize
                        } else {
                            start.min(len) as usize
                        };
                        let delete_count = match args.get(1) {
                            Some(value) => {
                                let n = to_number(value);
                                if n.is_nan() { 0 } else { n.max(0.0) as usize }
                            }
                            None => elements.len().saturating_sub(begin),
                        }
                        .min(elements.len().saturating_sub(begin));
                        let removed: Vec<Value> =
                            elements.drain(begin..begin + delete_count).collect();
                        for (offset, item) in args.iter().skip(2).cloned().enumerate() {
                            elements.insert(begin + offset, item);
                        }
                        removed
                    } else {
                        return Err(Signal::fatal("splice on non-array"));
                    }
                };
                let removed_id = self.alloc(ObjKind::Array(removed));
                Ok(Value::Obj(removed_id))
            }
            "shift" => {
                let mut object = self.heap[id.0].lock().unwrap_or_else(|p| p.into_inner());
                if let ObjKind::Array(elements) = &mut object.kind {
                    if elements.is_empty() {
                        Ok(Value::Undefined)
                    } else {
                        Ok(elements.remove(0))
                    }
                } else {
                    Err(Signal::fatal("shift on non-array"))
                }
            }
            "unshift" => {
                let mut object = self.heap[id.0].lock().unwrap_or_else(|p| p.into_inner());
                if let ObjKind::Array(elements) = &mut object.kind {
                    for (offset, item) in args.iter().cloned().enumerate() {
                        elements.insert(offset, item);
                    }
                    Ok(Value::Num(elements.len() as f64))
                } else {
                    Err(Signal::fatal("unshift on non-array"))
                }
            }
            "sort" => {
                let elements = {
                    let object = self.heap[id.0].lock().unwrap_or_else(|p| p.into_inner());
                    match &object.kind {
                        ObjKind::Array(elements) => elements.clone(),
                        _ => return Err(Signal::fatal("sort on non-array")),
                    }
                };
                let comparator = args.first().cloned().unwrap_or(Value::Undefined);
                let sorted = if self.is_function(&comparator) {
                    // Insertion sort keeps the comparison fallible and stable.
                    let mut sorted: Vec<Value> = Vec::with_capacity(elements.len());
                    for item in elements {
                        let mut pos = sorted.len();
                        while pos > 0 {
                            let order = self.call_value(
                                comparator.clone(),
                                Value::Undefined,
                                &[sorted[pos - 1].clone(), item.clone()],
                                false,
                            )?;
                            if to_number(&order) > 0.0 {
                                pos -= 1;
                            } else {
                                break;
                            }
                        }
                        sorted.insert(pos, item);
                    }
                    sorted
                } else {
                    let mut sorted = elements;
                    sorted.sort_by(|a, b| to_string_value(a).cmp(&to_string_value(b)));
                    sorted
                };
                if let ObjKind::Array(elements) = &mut self.heap[id.0].lock().unwrap_or_else(|p| p.into_inner()).kind {
                    *elements = sorted;
                }
                Ok(Value::Obj(id))
            }
            "reduce" => {
                let elements = {
                    let object = self.heap[id.0].lock().unwrap_or_else(|p| p.into_inner());
                    match &object.kind {
                        ObjKind::Array(elements) => elements.clone(),
                        _ => return Err(Signal::fatal("reduce on non-array")),
                    }
                };
                let callback = args.first().cloned().unwrap_or(Value::Undefined);
                if !self.is_function(&callback) {
                    return Err(Signal::Throw(
                        self.error_value("TypeError", "reduce callback is not a function"),
                    ));
                }
                let (mut accumulator, start) = match args.get(1) {
                    Some(initial) => (initial.clone(), 0),
                    None => match elements.first() {
                        Some(first) => (first.clone(), 1),
                        None => {
                            return Err(Signal::Throw(self.error_value(
                                "TypeError",
                                "reduce of empty array with no initial value",
                            )))
                        }
                    },
                };
                for (index, item) in elements.iter().enumerate().skip(start) {
                    accumulator = self.call_value(
                        callback.clone(),
                        Value::Undefined,
                        &[
                            accumulator,
                            item.clone(),
                            Value::Num(index as f64),
                            Value::Obj(id),
                        ],
                        false,
                    )?;
                }
                Ok(accumulator)
            }
            "every" | "some" | "find" | "findIndex" => {
                let elements = {
                    let object = self.heap[id.0].lock().unwrap_or_else(|p| p.into_inner());
                    match &object.kind {
                        ObjKind::Array(elements) => elements.clone(),
                        _ => return Err(Signal::fatal("array search on non-array")),
                    }
                };
                let callback = args.first().cloned().unwrap_or(Value::Undefined);
                let this_arg = args.get(1).cloned().unwrap_or(Value::Undefined);
                let mut found: Option<usize> = None;
                for (index, item) in elements.iter().enumerate() {
                    let result = self.call_value(
                        callback.clone(),
                        this_arg.clone(),
                        &[item.clone(), Value::Num(index as f64), Value::Obj(id)],
                        false,
                    )?;
                    let matched = truthy(&result);
                    match key {
                        "every" => {
                            if !matched {
                                return Ok(Value::Bool(false));
                            }
                        }
                        "some" => {
                            if matched {
                                return Ok(Value::Bool(true));
                            }
                        }
                        _ => {
                            if matched {
                                found = Some(index);
                                break;
                            }
                        }
                    }
                }
                match key {
                    "every" => Ok(Value::Bool(true)),
                    "some" => Ok(Value::Bool(false)),
                    "find" => Ok(found
                        .map(|i| elements[i].clone())
                        .unwrap_or(Value::Undefined)),
                    _ => Ok(Value::Num(found.map(|i| i as f64).unwrap_or(-1.0))),
                }
            }
            "includes" => {
                let elements = {
                    let object = self.heap[id.0].lock().unwrap_or_else(|p| p.into_inner());
                    match &object.kind {
                        ObjKind::Array(elements) => elements.clone(),
                        _ => return Err(Signal::fatal("includes on non-array")),
                    }
                };
                let search = args.first().cloned().unwrap_or(Value::Undefined);
                let found = elements.iter().any(|value| {
                    strict_eq(value, &search)
                        || matches!((value, &search), (Value::Num(a), Value::Num(b)) if a.is_nan() && b.is_nan())
                });
                Ok(Value::Bool(found))
            }
            "concat" => {
                let mut out = {
                    let object = self.heap[id.0].lock().unwrap_or_else(|p| p.into_inner());
                    match &object.kind {
                        ObjKind::Array(elements) => elements.clone(),
                        _ => return Err(Signal::fatal("concat on non-array")),
                    }
                };
                for item in args {
                    let extra = if let Value::Obj(oid) = item {
                        let object = self.heap[oid.0].lock().unwrap_or_else(|p| p.into_inner());
                        match &object.kind {
                            ObjKind::Array(items) => Some(items.clone()),
                            _ => None,
                        }
                    } else {
                        None
                    };
                    match extra {
                        Some(items) => out.extend(items),
                        None => out.push(item.clone()),
                    }
                }
                let new_id = self.alloc(ObjKind::Array(out));
                Ok(Value::Obj(new_id))
            }
            "reverse" => {
                if let ObjKind::Array(elements) = &mut self.heap[id.0].lock().unwrap_or_else(|p| p.into_inner()).kind {
                    elements.reverse();
                }
                Ok(Value::Obj(id))
            }
            "lastIndexOf" => array_proto_lastindexof(self, args, Value::Obj(id), false),
            "flat" => array_proto_flat(self, args, Value::Obj(id), false),
            "flatMap" => array_proto_flat_map(self, args, Value::Obj(id), false),
            "findLast" => array_proto_find_last(self, args, Value::Obj(id), false),
            "findLastIndex" => array_proto_find_last_index(self, args, Value::Obj(id), false),
            "toReversed" => array_proto_to_reversed(self, args, Value::Obj(id), false),
            _ => Err(Signal::Throw(self.error_value(
                "TypeError",
                &format!("array method {key} is not implemented"),
            ))),
        }
    }

    fn call_number_method(
        &mut self,
        n: f64,
        key: &str,
        args: &[Value],
    ) -> Result<Value, Signal> {
        match key {
            "toFixed" => number_proto_to_fixed(self, args, Value::Num(n), false),
            "toString" => number_proto_to_string(self, args, Value::Num(n), false),
            "valueOf" => Ok(Value::Num(n)),
            _ => Err(Signal::Throw(
                self.error_value("TypeError", &format!("number method {key} is not implemented")),
            )),
        }
    }

    fn call_string_method(
        &mut self,
        text: &str,
        key: &str,
        args: &[Value],
    ) -> Result<Value, Signal> {
        let arg0 = args.first().cloned().unwrap_or(Value::Undefined);
        match key {
            "toString" | "valueOf" => Ok(Value::Str(text.to_string())),
            "toUpperCase" => Ok(Value::Str(text.to_uppercase())),
            "replace" => self.string_replace(text, args),
            "toLowerCase" => Ok(Value::Str(text.to_lowercase())),
            "charAt" => {
                let index = to_number(&arg0) as usize;
                Ok(Value::Str(text.chars().nth(index).unwrap_or('\0').to_string()))
            }
            "indexOf" => {
                let needle = to_string_value(&arg0);
                let index = text.find(&needle).map(|i| {
                    text[..i].chars().count() as f64
                }).unwrap_or(-1.0);
                Ok(Value::Num(index))
            }
            "slice" => {
                let start = to_number(&arg0) as isize;
                let chars: Vec<char> = text.chars().collect();
                let len = chars.len() as isize;
                let begin = if start < 0 {
                    (len + start).max(0) as usize
                } else {
                    (start.min(len)) as usize
                };
                let end = match args.get(1) {
                    Some(v) => {
                        let e = to_number(v) as isize;
                        if e < 0 { (len + e).max(0) as usize } else { e.min(len) as usize }
                    }
                    None => chars.len(),
                };
                let end = end.max(begin);
                Ok(Value::Str(chars[begin..end].iter().collect()))
            }
            "trim" => Ok(Value::Str(text.trim().to_string())),
            "concat" => {
                let mut out = String::from(text);
                for value in args {
                    out.push_str(&to_string_value(value));
                }
                Ok(Value::Str(out))
            }
            "substring" => {
                let chars: Vec<char> = text.chars().collect();
                let len = chars.len();
                let clamp = |value: Option<&Value>, default: usize| -> usize {
                    match value {
                        Some(value) => {
                            let n = to_number(value);
                            if !n.is_finite() || n <= 0.0 {
                                0
                            } else {
                                (n as usize).min(len)
                            }
                        }
                        None => default,
                    }
                };
                let mut start = clamp(args.first(), 0);
                let mut end = clamp(args.get(1), len);
                if start > end {
                    std::mem::swap(&mut start, &mut end);
                }
                Ok(Value::Str(chars[start..end].iter().collect()))
            }
            "charCodeAt" => {
                let index = to_number(&arg0);
                if !index.is_finite() || index < 0.0 {
                    return Ok(Value::Num(f64::NAN));
                }
                Ok(Value::Num(match text.chars().nth(index as usize) {
                    Some(ch) => ch as u32 as f64,
                    None => f64::NAN,
                }))
            }
            "lastIndexOf" => {
                let needle = to_string_value(&arg0);
                let haystack = match args.get(1) {
                    Some(value) => {
                        let position = to_number(value);
                        if !position.is_finite() || position < 0.0 {
                            String::new()
                        } else {
                            let chars: Vec<char> = text.chars().collect();
                            let limit = (position as usize)
                                .saturating_add(needle.chars().count())
                                .min(chars.len());
                            chars[..limit].iter().collect()
                        }
                    }
                    None => text.to_string(),
                };
                let index = match haystack.rfind(&needle) {
                    Some(byte_index) => haystack[..byte_index].chars().count() as f64,
                    None => -1.0,
                };
                Ok(Value::Num(index))
            }
            "split" => {
                let parts: Vec<String> = match args.first().map(to_string_value) {
                    None => vec![text.to_string()],
                    Some(sep) if sep.is_empty() => {
                        text.chars().map(|c| c.to_string()).collect()
                    }
                    Some(sep) => text.split(&sep).map(|s| s.to_string()).collect(),
                };
                let array = self.alloc(ObjKind::Array(
                    parts.into_iter().map(Value::Str).collect(),
                ));
                Ok(Value::Obj(array))
            }
            "includes" => {
                let needle = to_string_value(&arg0);
                Ok(Value::Bool(text.contains(&needle)))
            }
            "startsWith" => {
                let needle = to_string_value(&arg0);
                Ok(Value::Bool(text.starts_with(&needle)))
            }
            "endsWith" => {
                let needle = to_string_value(&arg0);
                Ok(Value::Bool(text.ends_with(&needle)))
            }
            // Collation without ICU: case-insensitive first, then code order.
            // The Manager's deskRender sorts labels with localeCompare (job
            // 00000483); Chrome's locale collation also orders case-insensitively.
            "localeCompare" => {
                let other = to_string_value(&arg0);
                let order = match text.to_lowercase().cmp(&other.to_lowercase()) {
                    std::cmp::Ordering::Equal => text.cmp(&other),
                    ordering => ordering,
                };
                Ok(Value::Num(match order {
                    std::cmp::Ordering::Less => -1.0,
                    std::cmp::Ordering::Equal => 0.0,
                    std::cmp::Ordering::Greater => 1.0,
                }))
            }
            "repeat" => {
                let count = to_number(&arg0);
                if !count.is_finite() || count < 0.0 {
                    return Err(Signal::Throw(self.error_value(
                        "RangeError",
                        "repeat count must be non-negative",
                    )));
                }
                let count = count as usize;
                if count > 100_000 {
                    return Err(Signal::Throw(
                        self.error_value("RangeError", "repeat count is too large"),
                    ));
                }
                Ok(Value::Str(text.repeat(count)))
            }
            "trimStart" => Ok(Value::Str(text.trim_start().to_string())),
            "trimEnd" => Ok(Value::Str(text.trim_end().to_string())),
            "match" => self.string_match(text, args),
            "search" => self.string_search(text, args),
            "codePointAt" => string_proto_code_point_at(self, args, Value::Str(text.to_string()), false),
            "replaceAll" => string_proto_replace_all(self, args, Value::Str(text.to_string()), false),
            "matchAll" => string_proto_match_all(self, args, Value::Str(text.to_string()), false),
            "substr" => {
                let chars: Vec<char> = text.chars().collect();
                let len = chars.len() as isize;
                let start = to_number(&arg0);
                let start = if !start.is_finite() {
                    0
                } else if start < 0.0 {
                    (len + start as isize).max(0) as usize
                } else {
                    (start as isize).min(len) as usize
                };
                let count = match args.get(1) {
                    Some(value) => {
                        let n = to_number(value);
                        if !n.is_finite() || n <= 0.0 {
                            0
                        } else {
                            (n as isize).min(len - start as isize).max(0) as usize
                        }
                    }
                    None => chars.len() - start,
                };
                let end = (start + count).min(chars.len());
                Ok(Value::Str(chars[start..end].iter().collect()))
            }
            "padStart" | "padEnd" => {
                let chars: Vec<char> = text.chars().collect();
                let target = to_number(&arg0);
                if !target.is_finite() || target <= chars.len() as f64 {
                    return Ok(Value::Str(text.to_string()));
                }
                let target = target.min(100_000.0) as usize;
                let pad = args
                    .get(1)
                    .map(to_string_value)
                    .unwrap_or_else(|| " ".to_string());
                let pad_chars: Vec<char> = pad.chars().collect();
                if pad_chars.is_empty() {
                    return Ok(Value::Str(text.to_string()));
                }
                let fill: String = (0..target - chars.len())
                    .map(|i| pad_chars[i % pad_chars.len()])
                    .collect();
                let padded = if key == "padStart" {
                    format!("{fill}{text}")
                } else {
                    format!("{text}{fill}")
                };
                Ok(Value::Str(padded))
            }
            _ => Err(Signal::Throw(self.error_value(
                "TypeError",
                &format!("string method {key} is not implemented"),
            ))),
        }
    }

    fn call_typed_method(
        &mut self,
        id: ObjId,
        key: &str,
        args: &[Value],
    ) -> Result<Value, Signal> {
        let snapshot = {
            let object = self.heap[id.0].lock().unwrap_or_else(|p| p.into_inner());
            match &object.kind {
                ObjKind::TypedArray { kind, buffer, byte_offset, length } => {
                    Some((*kind, *buffer, *byte_offset, *length))
                }
                _ => None,
            }
        };
        let Some((kind, buffer, byte_offset, length)) = snapshot else {
            return Err(Signal::Throw(
                self.error_value("TypeError", "typed array method on non-typed-array"),
            ));
        };
        let size = kind.size();
        let index_arg = |value: Option<&Value>, default: usize| -> usize {
            match value {
                Some(value) => {
                    let n = to_number(value);
                    if !n.is_finite() {
                        default
                    } else if n < 0.0 {
                        (length as isize + n as isize).max(0) as usize
                    } else {
                        (n as usize).min(length)
                    }
                }
                None => default,
            }
        };
        match key {
            "subarray" => {
                let begin = index_arg(args.first(), 0);
                let end = index_arg(args.get(1), length);
                let (begin, end) = if begin <= end { (begin, end) } else { (end, begin) };
                let view = self.alloc(ObjKind::TypedArray {
                    kind,
                    buffer,
                    byte_offset: byte_offset + begin * size,
                    length: end - begin,
                });
                Ok(Value::Obj(view))
            }
            "slice" => {
                let begin = index_arg(args.first(), 0);
                let end = index_arg(args.get(1), length);
                let (begin, end) = if begin <= end { (begin, end) } else { (end, begin) };
                let count = end - begin;
                let mut bytes = vec![0u8; count * size];
                for index in 0..count {
                    let source_start = byte_offset + (begin + index) * size;
                    let src = self.heap[buffer.0].lock().unwrap_or_else(|p| p.into_inner());
                    if let ObjKind::ArrayBuffer(source) = &src.kind {
                        if let Some(slice) = source.get(source_start..source_start + size) {
                            bytes[index * size..(index + 1) * size].copy_from_slice(slice);
                        }
                    }
                }
                let new_buffer = self.alloc(ObjKind::ArrayBuffer(bytes));
                let view = self.alloc(ObjKind::TypedArray {
                    kind,
                    buffer: new_buffer,
                    byte_offset: 0,
                    length: count,
                });
                Ok(Value::Obj(view))
            }
            "set" => {
                let source = args.first().cloned().unwrap_or(Value::Undefined);
                let start = match args.get(1) {
                    Some(value) => {
                        let n = to_number(value);
                        if !n.is_finite() || n < 0.0 { 0 } else { n as usize }
                    }
                    None => 0,
                };
                let values = typed_or_array_values(self, &source);
                for (offset, value) in values.into_iter().enumerate() {
                    let target = start + offset;
                    if target >= length {
                        break;
                    }
                    self.typed_set(kind, buffer, byte_offset, length, target, &value);
                }
                Ok(Value::Undefined)
            }
            "fill" => {
                let value = args.first().cloned().unwrap_or(Value::Undefined);
                let begin = index_arg(args.get(1), 0);
                let end = index_arg(args.get(2), length);
                for index in begin..end {
                    self.typed_set(kind, buffer, byte_offset, length, index, &value);
                }
                Ok(Value::Obj(id))
            }
            _ => Err(Signal::Throw(
                self.error_value("TypeError", &format!("typed array method {key} is not implemented")),
            )),
        }
    }

    fn call_dataview_method(
        &mut self,
        id: ObjId,
        key: &str,
        args: &[Value],
    ) -> Result<Value, Signal> {
        let snapshot = {
            let object = self.heap[id.0].lock().unwrap_or_else(|p| p.into_inner());
            match &object.kind {
                ObjKind::DataView { buffer, byte_offset, byte_length } => {
                    Some((*buffer, *byte_offset, *byte_length))
                }
                _ => None,
            }
        };
        let Some((buffer, byte_offset, byte_length)) = snapshot else {
            return Err(Signal::Throw(
                self.error_value("TypeError", "DataView method on non-DataView"),
            ));
        };
        let (kind, writing, default_little) = match key {
            "getUint8" => (TypedKind::Uint8, false, false),
            "setUint8" => (TypedKind::Uint8, true, false),
            "getInt32" => (TypedKind::Int32, false, false),
            "setInt32" => (TypedKind::Int32, true, false),
            "getFloat64" => (TypedKind::Float64, false, false),
            "setFloat64" => (TypedKind::Float64, true, false),
            _ => {
                return Err(Signal::Throw(
                    self.error_value("TypeError", &format!("DataView method {key} is not implemented")),
                ))
            }
        };
        let index = match args.first().map(to_number) {
            Some(value) if value.is_finite() && value >= 0.0 => value as usize,
            _ => {
                return Err(Signal::Throw(
                    self.error_value("RangeError", "DataView offset out of bounds"),
                ))
            }
        };
        let size = kind.size();
        if index.saturating_add(size) > byte_length {
            return Err(Signal::Throw(
                self.error_value("RangeError", "DataView offset out of bounds"),
            ));
        }
        let value_arg = if writing { args.get(1) } else { None };
        let little = match if writing { args.get(2) } else { args.get(1) } {
            Some(Value::Bool(flag)) => *flag,
            _ => default_little,
        };
        let start = byte_offset + index;
        if writing {
            let number = value_arg.map(to_number).unwrap_or(0.0);
            let mut object = self.heap[buffer.0].lock().unwrap_or_else(|p| p.into_inner());
            if let ObjKind::ArrayBuffer(bytes) = &mut object.kind {
                let end = start + size;
                if end <= bytes.len() {
                    match kind {
                        TypedKind::Uint8 => bytes[start] = (to_int32(&Value::Num(number)) & 0xff) as u8,
                        TypedKind::Int32 => {
                            let raw = to_int32(&Value::Num(number)).to_ne_bytes();
                            if little {
                                bytes[start..end].copy_from_slice(&raw);
                            } else {
                                bytes[start..end].copy_from_slice(&raw);
                                bytes[start..end].reverse();
                            }
                        }
                        TypedKind::Float64 => {
                            let mut raw = number.to_ne_bytes();
                            if !little {
                                raw.reverse();
                            }
                            bytes[start..end].copy_from_slice(&raw);
                        }
                    }
                }
            }
            return Ok(Value::Undefined);
        }
        let object = self.heap[buffer.0].lock().unwrap_or_else(|p| p.into_inner());
        let bytes = match &object.kind {
            ObjKind::ArrayBuffer(bytes) => bytes,
            _ => return Ok(Value::Undefined),
        };
        let slice = match bytes.get(start..start + size) {
            Some(slice) => slice,
            None => return Ok(Value::Undefined),
        };
        let value = match kind {
            TypedKind::Uint8 => Value::Num(slice[0] as f64),
            TypedKind::Int32 => {
                let mut raw = [0u8; 4];
                raw.copy_from_slice(slice);
                if !little {
                    raw.reverse();
                }
                Value::Num(i32::from_ne_bytes(raw) as f64)
            }
            TypedKind::Float64 => {
                let mut raw = [0u8; 8];
                raw.copy_from_slice(slice);
                if !little {
                    raw.reverse();
                }
                Value::Num(f64::from_ne_bytes(raw))
            }
        };
        Ok(value)
    }

    fn call_promise_method(
        &mut self,
        id: ObjId,
        key: &str,
        args: &[Value],
    ) -> Result<Value, Signal> {
        match key {
            "then" => {
                let on_fulfilled = args.first().cloned().unwrap_or(Value::Undefined);
                let on_rejected = args.get(1).cloned().unwrap_or(Value::Undefined);
                self.attach_then(id, on_fulfilled, on_rejected)
            }
            "catch" => {
                let on_rejected = args.first().cloned().unwrap_or(Value::Undefined);
                self.attach_then(id, Value::Undefined, on_rejected)
            }
            "finally" => {
                let handler = args.first().cloned().unwrap_or(Value::Undefined);
                let fulfilled_fn = self.finally_handler(handler.clone(), true);
                let rejected_fn = self.finally_handler(handler, false);
                self.attach_then(id, fulfilled_fn, rejected_fn)
            }
            _ => Err(Signal::Throw(self.error_value(
                "TypeError",
                &format!("promise method {key} is not implemented"),
            ))),
        }
    }

    fn attach_then(
        &mut self,
        id: ObjId,
        on_fulfilled: Value,
        on_rejected: Value,
    ) -> Result<Value, Signal> {
        self.mark_handled(id);
        let derived = self.pending_promise();
        self.attach_reaction(
            id,
            Reaction {
                on_fulfilled,
                on_rejected,
                derived: Some(derived),
            },
        );
        Ok(Value::Obj(derived))
    }

    fn pending_promise(&mut self) -> ObjId {
        self.alloc(ObjKind::Promise(PromiseState::Pending {
            reactions: Vec::new(),
        }))
    }

    fn mark_handled(&mut self, id: ObjId) {
        self.heap[id.0].lock().unwrap_or_else(|p| p.into_inner()).promise_handled = true;
    }

    fn promise_state(&self, id: ObjId) -> Option<PromiseState> {
        let object = self.heap[id.0].lock().unwrap_or_else(|p| p.into_inner());
        match &object.kind {
            ObjKind::Promise(state) => Some(state.clone()),
            _ => None,
        }
    }

    fn is_promise(&self, value: &Value) -> Option<ObjId> {
        if let Value::Obj(id) = value {
            if matches!(&self.heap[id.0].lock().unwrap_or_else(|p| p.into_inner()).kind, ObjKind::Promise(_)) {
                return Some(*id);
            }
        }
        None
    }

    fn settle_promise(&mut self, id: ObjId, fulfilled: bool, value: Value) {
        let mut rejected = false;
        let reactions = {
            let mut object = self.heap[id.0].lock().unwrap_or_else(|p| p.into_inner());
            match &mut object.kind {
                ObjKind::Promise(state) => match state {
                    PromiseState::Pending { reactions } => {
                        let taken = std::mem::take(reactions);
                        rejected = !fulfilled;
                        *state = if fulfilled {
                            PromiseState::Fulfilled(value.clone())
                        } else {
                            PromiseState::Rejected(value.clone())
                        };
                        Some(taken)
                    }
                    _ => None,
                },
                _ => None,
            }
        };
        if rejected {
            self.rejected_promises.push(id);
        }
        if let Some(reactions) = reactions {
            for reaction in reactions {
                self.schedule_reaction(fulfilled, value.clone(), reaction);
            }
        }
    }

    fn schedule_reaction(&mut self, fulfilled: bool, value: Value, reaction: Reaction) {
        let handler = if fulfilled {
            reaction.on_fulfilled
        } else {
            reaction.on_rejected
        };
        if self.is_function(&handler) {
            self.jobs.push_back(PromiseJob {
                callback: handler,
                argument: value,
                derived: reaction.derived,
                fulfilled,
            });
        } else if let Some(derived) = reaction.derived {
            self.jobs.push_back(PromiseJob {
                callback: Value::Undefined,
                argument: value,
                derived: Some(derived),
                fulfilled,
            });
        }
    }

    fn attach_reaction(&mut self, id: ObjId, reaction: Reaction) {
        match self.promise_state(id) {
            Some(PromiseState::Fulfilled(value)) => {
                self.schedule_reaction(true, value, reaction);
            }
            Some(PromiseState::Rejected(value)) => {
                self.schedule_reaction(false, value, reaction);
            }
            Some(PromiseState::Pending { .. }) => {
                let mut object = self.heap[id.0].lock().unwrap_or_else(|p| p.into_inner());
                if let ObjKind::Promise(PromiseState::Pending { reactions }) = &mut object.kind {
                    reactions.push(reaction);
                }
            }
            None => {}
        }
    }

    fn resolve_derived(&mut self, derived: ObjId, value: Value) {
        if let Some(source) = self.is_promise(&value) {
            if source == derived {
                let error = self.error_value("TypeError", "Chaining cycle detected for promise");
                self.settle_promise(derived, false, error);
                return;
            }
            self.attach_reaction(
                source,
                Reaction {
                    on_fulfilled: Value::Undefined,
                    on_rejected: Value::Undefined,
                    derived: Some(derived),
                },
            );
            return;
        }
        self.settle_promise(derived, true, value);
    }

    fn native_closure<F>(&mut self, name: &str, f: F) -> Value
    where
        F: Fn(&mut Runtime, &[Value], Value, bool) -> Result<Value, Signal> + Send + Sync + 'static,
    {
        let id = self.alloc(ObjKind::Function {
            f: Func::Native(Arc::new(f)),
            name: Some(name.to_string()),
        });
        Value::Obj(id)
    }

    fn native_closure_capturing<F>(&mut self, name: &str, captures: &[Value], f: F) -> Value
    where
        F: Fn(&mut Runtime, &[Value], Value, bool) -> Result<Value, Signal> + Send + Sync + 'static,
    {
        let id = self.alloc(ObjKind::Function {
            f: Func::Native(Arc::new(f)),
            name: Some(name.to_string()),
        });
        self.record_native_captures(id, captures, false);
        Value::Obj(id)
    }

    /// A native closure holding opaque Rust-side state (a suspended
    /// continuation, a worker state): kept as a conservative root, with any
    /// named heap values it captured traced.
    fn native_closure_rooted<F>(&mut self, name: &str, captures: &[Value], f: F) -> Value
    where
        F: Fn(&mut Runtime, &[Value], Value, bool) -> Result<Value, Signal> + Send + Sync + 'static,
    {
        let id = self.alloc(ObjKind::Function {
            f: Func::Native(Arc::new(f)),
            name: Some(name.to_string()),
        });
        self.record_native_captures(id, captures, true);
        Value::Obj(id)
    }

    /// A promise-reaction closure over a suspended continuation: a conservative
    /// root while the continuation is pending. The fulfilled and rejected halves
    /// share one slot; whichever runs first releases both roots (the opaque
    /// state is consumed) so completed awaits and generators are collected
    /// (job 00000513 fix 5).
    fn native_await_closure<F>(
        &mut self,
        name: &str,
        captures: &[Value],
        slot: Arc<Mutex<Vec<ObjId>>>,
        f: F,
    ) -> Value
    where
        F: Fn(&mut Runtime, &[Value], Value, bool) -> Result<Value, Signal> + Send + Sync + 'static,
    {
        let slot_in = slot.clone();
        let id = self.alloc(ObjKind::Function {
            f: Func::Native(Arc::new(
                move |rt: &mut Runtime, args: &[Value], this: Value, is_new: bool| {
                    let ids: Vec<ObjId> = {
                        let mut guard = slot_in.lock().unwrap_or_else(|p| p.into_inner());
                        std::mem::take(&mut *guard)
                    };
                    for my_id in ids {
                        rt.release_native_root(my_id);
                    }
                    f(rt, args, this, is_new)
                },
            )),
            name: Some(name.to_string()),
        });
        slot.lock().unwrap_or_else(|p| p.into_inner()).push(id);
        self.record_native_captures(id, captures, true);
        Value::Obj(id)
    }

    /// Append one captured heap id to a native closure's recorded captures
    /// (job 00000636 (a)): results settled into `Promise.all` state live only
    /// in Rust until the aggregate completes, so every pending handler
    /// traces the values settled so far.
    fn push_native_capture(&mut self, id: ObjId, value: &Value) {
        let Value::Obj(child) = value else { return };
        if id.0 >= self.heap.len() {
            return;
        }
        let mut object = self.heap[id.0].lock().unwrap_or_else(|p| p.into_inner());
        if !object.native_captures.contains(child) {
            object.native_captures.push(*child);
        }
    }

    /// Wrap a suspension continuation so its frame envs and captured locals
    /// stay GC roots while pending (jobs 00000636 (c), 00000643) and are
    /// dropped the moment it resumes — or is dropped without resuming (a
    /// generator closed/collected while suspended), via the guard the
    /// wrapped closure owns.
    fn wrap_suspended_cont(
        &mut self,
        envs: Vec<Arc<Mutex<Env>>>,
        values: Vec<Value>,
        cont: SuspendCont,
    ) -> SuspendCont {
        let marker = Arc::new(Mutex::new(()));
        self.suspended_roots
            .lock()
            .unwrap_or_else(|p| p.into_inner())
            .push((marker.clone(), envs, values));
        let guard = SuspendedRootGuard {
            registry: self.suspended_roots.clone(),
            marker,
        };
        Box::new(move |rt, result| {
            drop(guard);
            cont(rt, result)
        })
    }

    /// Clear the conservative-root flag on a native closure whose opaque state
    /// was consumed (an await reaction that has run).
    pub fn release_native_root(&mut self, id: ObjId) {
        if id.0 >= self.heap.len() {
            return;
        }
        let mut object = self.heap[id.0].lock().unwrap_or_else(|p| p.into_inner());
        object.native_root = false;
    }

    fn concrete_resolve(&mut self, promise: ObjId, fulfilled: bool) -> Value {
        let name = if fulfilled { "resolve" } else { "reject" };
        self.native_closure_capturing(
            name,
            &[Value::Obj(promise)],
            move |rt, args, _this, _new| {
                let value = args.first().cloned().unwrap_or(Value::Undefined);
                if fulfilled {
                    rt.resolve_derived(promise, value);
                } else {
                    rt.settle_promise(promise, false, value);
                }
                Ok(Value::Undefined)
            },
        )
    }

    fn finally_handler(&mut self, handler: Value, fulfilled: bool) -> Value {
        let name = if fulfilled {
            "finallyFulfilled"
        } else {
            "finallyRejected"
        };
        let captures = vec![handler.clone()];
        self.native_closure_capturing(name, &captures, move |rt, args, _this, _new| {
            let value = args.first().cloned().unwrap_or(Value::Undefined);
            if rt.is_function(&handler) {
                rt.call_value(handler.clone(), Value::Undefined, &[], false)?;
            }
            if fulfilled {
                Ok(value)
            } else {
                Err(Signal::Throw(value))
            }
        })
    }

    fn all_fulfill_handler(
        &mut self,
        state: Arc<Mutex<AllState>>,
        index: usize,
        resolve: Value,
    ) -> Value {
        let self_id: Arc<Mutex<Option<ObjId>>> = Arc::new(Mutex::new(None));
        let self_id_in = self_id.clone();
        let handlers = state.lock().unwrap_or_else(|p| p.into_inner()).handlers.clone();
        let handlers_in = handlers.clone();
        let captures = vec![resolve.clone()];
        let handler = self.native_closure_rooted("allFulfilled", &captures, move |rt, args, _this, _new| {
            let value = args.first().cloned().unwrap_or(Value::Undefined);
            let finished = {
                let mut current = state.lock().unwrap_or_else(|p| p.into_inner());
                if current.done {
                    return Ok(Value::Undefined);
                }
                current.results[index] = value.clone();
                current.remaining = current.remaining.saturating_sub(1);
                if current.remaining == 0 {
                    current.done = true;
                    Some(std::mem::take(&mut current.results))
                } else {
                    None
                }
            };
            // (job 00000636 (a)) Other pending handlers must trace this
            // fulfilled value until the aggregate completes.
            push_capture_to_all(rt, &handlers_in, &value);
            if let Some(results) = finished {
                let array = rt.alloc(ObjKind::Array(results));
                let _ = rt.call_value(
                    resolve.clone(),
                    Value::Undefined,
                    &[Value::Obj(array)],
                    false,
                );
                if let Some(my_id) = *self_id_in.lock().unwrap_or_else(|p| p.into_inner()) {
                    rt.release_native_root(my_id);
                }
                for sibling in handlers_in.lock().unwrap_or_else(|p| p.into_inner()).iter() {
                    rt.release_native_root(*sibling);
                }
            }
            Ok(Value::Undefined)
        });
        if let Value::Obj(id) = handler {
            *self_id.lock().unwrap_or_else(|p| p.into_inner()) = Some(id);
            handlers.lock().unwrap_or_else(|p| p.into_inner()).push(id);
        }
        handler
    }

    fn all_settle_handler(
        &mut self,
        state: Arc<Mutex<AllState>>,
        index: usize,
        fulfilled: bool,
        resolve: Value,
    ) -> Value {
        let self_id: Arc<Mutex<Option<ObjId>>> = Arc::new(Mutex::new(None));
        let self_id_in = self_id.clone();
        let handlers = state.lock().unwrap_or_else(|p| p.into_inner()).handlers.clone();
        let handlers_in = handlers.clone();
        let captures = vec![resolve.clone()];
        let handler = self.native_closure_rooted("allSettled", &captures, move |rt, args, _this, _new| {
            let value = args.first().cloned().unwrap_or(Value::Undefined);
            let entry = rt.alloc(ObjKind::Object);
            rt.set_prop(
                entry,
                "status",
                Value::Str(if fulfilled { "fulfilled" } else { "rejected" }.to_string()),
            );
            if fulfilled {
                rt.set_prop(entry, "value", value.clone());
            } else {
                rt.set_prop(entry, "reason", value.clone());
            }
            let finished = {
                let mut current = state.lock().unwrap_or_else(|p| p.into_inner());
                if current.done {
                    return Ok(Value::Undefined);
                }
                current.results[index] = Value::Obj(entry);
                current.remaining = current.remaining.saturating_sub(1);
                if current.remaining == 0 {
                    current.done = true;
                    Some(std::mem::take(&mut current.results))
                } else {
                    None
                }
            };
            push_capture_to_all(rt, &handlers_in, &Value::Obj(entry));
            push_capture_to_all(rt, &handlers_in, &value);
            if let Some(results) = finished {
                let array = rt.alloc(ObjKind::Array(results));
                let _ = rt.call_value(
                    resolve.clone(),
                    Value::Undefined,
                    &[Value::Obj(array)],
                    false,
                );
                if let Some(my_id) = *self_id_in.lock().unwrap_or_else(|p| p.into_inner()) {
                    rt.release_native_root(my_id);
                }
                for sibling in handlers_in.lock().unwrap_or_else(|p| p.into_inner()).iter() {
                    rt.release_native_root(*sibling);
                }
            }
            Ok(Value::Undefined)
        });
        if let Value::Obj(id) = handler {
            *self_id.lock().unwrap_or_else(|p| p.into_inner()) = Some(id);
            handlers.lock().unwrap_or_else(|p| p.into_inner()).push(id);
        }
        handler
    }
    fn regex_arg(&mut self, args: &[Value], fallback: &str) -> Result<Regex, Signal> {
        match args.first() {
            Some(Value::Obj(id)) => {
                let existing = {
                    let object = self.heap[id.0].lock().unwrap_or_else(|p| p.into_inner());
                    match &object.kind {
                        ObjKind::RegExp(regex) => Some(regex.clone()),
                        _ => None,
                    }
                };
                if let Some(regex) = existing {
                    return Ok(regex);
                }
            }
            Some(Value::Undefined) | None => {}
            Some(other) => {
                let pattern = to_string_value(other);
                return Regex::compile(&pattern, "").map_err(|message| {
                    Signal::Throw(self.error_value("SyntaxError", &message))
                });
            }
        }
        Regex::compile(fallback, "")
            .map_err(|message| Signal::Throw(self.error_value("SyntaxError", &message)))
    }

    fn string_match(&mut self, text: &str, args: &[Value]) -> Result<Value, Signal> {
        let regex = self.regex_arg(args, "")?;
        let chars: Vec<char> = text.chars().collect();
        if regex.is_global() {
            let found = regex.find_all(text);
            if found.is_empty() {
                return Ok(Value::Null);
            }
            let items: Vec<Value> = found
                .iter()
                .map(|m| Value::Str(m.group_text(&chars, 0).unwrap_or_default()))
                .collect();
            let array = self.alloc(ObjKind::Array(items));
            return Ok(Value::Obj(array));
        }
        match regex.find_from(&chars, 0) {
            None => Ok(Value::Null),
            Some(found) => {
                let mut items = vec![Value::Str(
                    found.group_text(&chars, 0).unwrap_or_default(),
                )];
                for group in 1..=found.groups.len() {
                    items.push(match found.group_text(&chars, group) {
                        Some(text) => Value::Str(text),
                        None => Value::Undefined,
                    });
                }
                let array = self.alloc(ObjKind::Array(items));
                self.set_prop(array, "index", Value::Num(found.start as f64));
                self.set_prop(array, "input", Value::Str(text.to_string()));
                Ok(Value::Obj(array))
            }
        }
    }

    fn string_search(&mut self, text: &str, args: &[Value]) -> Result<Value, Signal> {
        let regex = self.regex_arg(args, "")?;
        let chars: Vec<char> = text.chars().collect();
        Ok(Value::Num(match regex.find_from(&chars, 0) {
            Some(found) => found.start as f64,
            None => -1.0,
        }))
    }

    fn string_replace(&mut self, text: &str, args: &[Value]) -> Result<Value, Signal> {
        let search = args.first().cloned().unwrap_or(Value::Undefined);
        let replacement = args.get(1).cloned().unwrap_or(Value::Undefined);
        let chars: Vec<char> = text.chars().collect();
        // Collect matches as (start, end, groups) in character offsets. Group 0
        // is the whole match, matching the callback signature.
        let mut found: Vec<(usize, usize, Vec<Option<String>>)> = Vec::new();
        if let Value::Obj(id) = &search {
            let regex = {
                let object = self.heap[id.0].lock().unwrap_or_else(|p| p.into_inner());
                match &object.kind {
                    ObjKind::RegExp(regex) => Some(regex.clone()),
                    _ => None,
                }
            };
            if let Some(regex) = regex {
                let raw = if regex.is_global() {
                    regex.find_all(text)
                } else {
                    regex.find_from(&chars, 0).into_iter().collect()
                };
                for m in raw {
                    let groups = (0..=m.groups.len())
                        .map(|g| m.group_text(&chars, g))
                        .collect::<Vec<_>>();
                    found.push((m.start, m.end, groups));
                }
            }
        }
        if found.is_empty() && !matches!(search, Value::Obj(_)) {
            let needle = to_string_value(&search);
            if let Some(byte) = text.find(&needle) {
                let start = text[..byte].chars().count();
                let end = start + needle.chars().count();
                found.push((start, end, vec![Some(needle)]));
            }
        }
        if found.is_empty() {
            return Ok(Value::Str(text.to_string()));
        }
        let mut result = String::new();
        let mut cursor = 0usize;
        for (start, end, groups) in &found {
            if *start < cursor {
                continue;
            }
            result.extend(chars[cursor..*start].iter());
            let matched: String = chars[*start..*end].iter().collect();
            let piece = if self.is_function(&replacement) {
                let mut call_args: Vec<Value> = Vec::new();
                for group in groups {
                    call_args.push(match group {
                        Some(text) => Value::Str(text.clone()),
                        None => Value::Undefined,
                    });
                }
                call_args.push(Value::Num(*start as f64));
                call_args.push(Value::Str(text.to_string()));
                let value = self.call_value(
                    replacement.clone(),
                    Value::Undefined,
                    &call_args,
                    false,
                )?;
                to_string_value(&value)
            } else {
                let template = to_string_value(&replacement);
                expand_replacement(&template, &matched, groups)
            };
            result.push_str(&piece);
            cursor = *end;
            // A zero-length global match must still advance so replace
            // terminates instead of spinning.
            if *start == *end && cursor < chars.len() {
                result.push(chars[cursor]);
                cursor += 1;
            }
        }
        result.extend(chars[cursor..].iter());
        Ok(Value::Str(result))
    }

    fn alloc_regexp(&mut self, regex: Regex) -> ObjId {
        let source = regex.source().to_string();
        let flags = regex.flags();
        let id = self.alloc(ObjKind::RegExp(regex));
        self.set_prop(id, "source", Value::Str(source));
        let mut flag_text = String::new();
        if flags.global {
            flag_text.push('g');
        }
        if flags.ignore_case {
            flag_text.push('i');
        }
        if flags.multiline {
            flag_text.push('m');
        }
        if flags.dot_all {
            flag_text.push('s');
        }
        if flags.sticky {
            flag_text.push('y');
        }
        self.set_prop(id, "flags", Value::Str(flag_text));
        self.set_prop(id, "global", Value::Bool(flags.global));
        self.set_prop(id, "ignoreCase", Value::Bool(flags.ignore_case));
        self.set_prop(id, "multiline", Value::Bool(flags.multiline));
        self.set_prop(id, "sticky", Value::Bool(flags.sticky));
        self.set_prop(id, "lastIndex", Value::Num(0.0));
        id
    }

    fn call_regexp_method(
        &mut self,
        id: ObjId,
        key: &str,
        args: &[Value],
    ) -> Result<Value, Signal> {
        let regex = {
            let object = self.heap[id.0].lock().unwrap_or_else(|p| p.into_inner());
            match &object.kind {
                ObjKind::RegExp(regex) => Some(regex.clone()),
                _ => None,
            }
        };
        let Some(regex) = regex else {
            return Err(Signal::Throw(
                self.error_value("TypeError", "regexp method on non-regexp"),
            ));
        };
        let text = args.first().map(to_string_value).unwrap_or_default();
        let chars: Vec<char> = text.chars().collect();
        // `g`/`y` regexes read and update `lastIndex`: a `while (re.exec(s))`
        // loop must advance or it spins forever (persona_canvas.js's path
        // bbox scan, job 00000283).
        let stateful = regex.flags().global || regex.flags().sticky;
        let last_index = if stateful {
            let object = self.heap[id.0].lock().unwrap_or_else(|p| p.into_inner());
            match object.props.get("lastIndex") {
                Some(Value::Num(n)) => *n,
                Some(Value::Str(s)) => s.trim().parse::<f64>().unwrap_or(0.0),
                _ => 0.0,
            }
        } else {
            0.0
        };
        if !last_index.is_finite() || last_index < 0.0 || last_index as usize > chars.len() {
            self.set_prop(id, "lastIndex", Value::Num(0.0));
            return match key {
                "test" => Ok(Value::Bool(false)),
                "exec" => Ok(Value::Null),
                _ => Err(Signal::Throw(self.error_value(
                    "TypeError",
                    &format!("regexp method {key} is not implemented"),
                ))),
            };
        }
        let start = last_index as usize;
        let found = regex
            .find_from(&chars, start)
            .filter(|found| !regex.flags().sticky || found.start == start);
        match key {
            "test" => {
                if stateful {
                    let next = found.as_ref().map(|found| found.end as f64).unwrap_or(0.0);
                    self.set_prop(id, "lastIndex", Value::Num(next));
                }
                Ok(Value::Bool(found.is_some()))
            }
            "exec" => match found {
                None => {
                    if stateful {
                        self.set_prop(id, "lastIndex", Value::Num(0.0));
                    }
                    Ok(Value::Null)
                }
                Some(found) => {
                    if stateful {
                        self.set_prop(id, "lastIndex", Value::Num(found.end as f64));
                    }
                    let mut items = vec![Value::Str(
                        found.group_text(&chars, 0).unwrap_or_default(),
                    )];
                    for group in 1..=found.groups.len() {
                        items.push(match found.group_text(&chars, group) {
                            Some(text) => Value::Str(text),
                            None => Value::Undefined,
                        });
                    }
                    let array = self.alloc(ObjKind::Array(items));
                    self.set_prop(array, "index", Value::Num(found.start as f64));
                    self.set_prop(array, "input", Value::Str(text));
                    Ok(Value::Obj(array))
                }
            },
            _ => Err(Signal::Throw(self.error_value(
                "TypeError",
                &format!("regexp method {key} is not implemented"),
            ))),
        }
    }
    fn call_map_method(
        &mut self,
        id: ObjId,
        key: &str,
        args: &[Value],
    ) -> Result<Value, Signal> {
        match key {
            "set" => {
                let k = args.first().cloned().unwrap_or(Value::Undefined);
                let v = args.get(1).cloned().unwrap_or(Value::Undefined);
                let mut object = self.heap[id.0].lock().unwrap_or_else(|p| p.into_inner());
                if let ObjKind::Map(entries) = &mut object.kind {
                    if let Some(slot) = entries.iter_mut().find(|(ek, _)| strict_eq(ek, &k)) {
                        slot.1 = v;
                    } else {
                        entries.push((k, v));
                    }
                }
                Ok(Value::Obj(id))
            }
            "get" => {
                let k = args.first().cloned().unwrap_or(Value::Undefined);
                let object = self.heap[id.0].lock().unwrap_or_else(|p| p.into_inner());
                let found = match &object.kind {
                    ObjKind::Map(entries) => entries
                        .iter()
                        .find(|(ek, _)| strict_eq(ek, &k))
                        .map(|(_, v)| v.clone()),
                    _ => None,
                };
                Ok(found.unwrap_or(Value::Undefined))
            }
            "has" => {
                let k = args.first().cloned().unwrap_or(Value::Undefined);
                let object = self.heap[id.0].lock().unwrap_or_else(|p| p.into_inner());
                let found = match &object.kind {
                    ObjKind::Map(entries) => entries.iter().any(|(ek, _)| strict_eq(ek, &k)),
                    _ => false,
                };
                Ok(Value::Bool(found))
            }
            "delete" => {
                let k = args.first().cloned().unwrap_or(Value::Undefined);
                let mut object = self.heap[id.0].lock().unwrap_or_else(|p| p.into_inner());
                let found = if let ObjKind::Map(entries) = &mut object.kind {
                    if let Some(pos) = entries.iter().position(|(ek, _)| strict_eq(ek, &k)) {
                        entries.remove(pos);
                        true
                    } else {
                        false
                    }
                } else {
                    false
                };
                Ok(Value::Bool(found))
            }
            "clear" => {
                let mut object = self.heap[id.0].lock().unwrap_or_else(|p| p.into_inner());
                if let ObjKind::Map(entries) = &mut object.kind {
                    entries.clear();
                }
                Ok(Value::Undefined)
            }
            "keys" | "values" => {
                let values: Vec<Value> = {
                    let object = self.heap[id.0].lock().unwrap_or_else(|p| p.into_inner());
                    match &object.kind {
                        ObjKind::Map(entries) => {
                            if key == "keys" {
                                entries.iter().map(|(k, _)| k.clone()).collect()
                            } else {
                                entries.iter().map(|(_, v)| v.clone()).collect()
                            }
                        }
                        _ => Vec::new(),
                    }
                };
                let array = self.alloc(ObjKind::Array(values));
                Ok(Value::Obj(array))
            }
            "entries" => {
                let pairs: Vec<(Value, Value)> = {
                    let object = self.heap[id.0].lock().unwrap_or_else(|p| p.into_inner());
                    match &object.kind {
                        ObjKind::Map(entries) => entries.clone(),
                        _ => Vec::new(),
                    }
                };
                let mut items = Vec::with_capacity(pairs.len());
                for (k, v) in pairs {
                    let pair = self.alloc(ObjKind::Array(vec![k, v]));
                    items.push(Value::Obj(pair));
                }
                let array = self.alloc(ObjKind::Array(items));
                Ok(Value::Obj(array))
            }
            "forEach" => {
                let pairs: Vec<(Value, Value)> = {
                    let object = self.heap[id.0].lock().unwrap_or_else(|p| p.into_inner());
                    match &object.kind {
                        ObjKind::Map(entries) => entries.clone(),
                        _ => Vec::new(),
                    }
                };
                let callback = args.first().cloned().unwrap_or(Value::Undefined);
                let this_arg = args.get(1).cloned().unwrap_or(Value::Undefined);
                for (k, v) in pairs {
                    self.call_value(
                        callback.clone(),
                        this_arg.clone(),
                        &[v, k, Value::Obj(id)],
                        false,
                    )?;
                }
                Ok(Value::Undefined)
            }
            _ => Err(Signal::Throw(self.error_value(
                "TypeError",
                &format!("map method {key} is not implemented"),
            ))),
        }
    }

    fn call_set_method(
        &mut self,
        id: ObjId,
        key: &str,
        args: &[Value],
    ) -> Result<Value, Signal> {
        match key {
            "add" => {
                let value = args.first().cloned().unwrap_or(Value::Undefined);
                let mut object = self.heap[id.0].lock().unwrap_or_else(|p| p.into_inner());
                if let ObjKind::Set(items) = &mut object.kind {
                    if !items.iter().any(|item| strict_eq(item, &value)) {
                        items.push(value);
                    }
                }
                Ok(Value::Obj(id))
            }
            "has" => {
                let value = args.first().cloned().unwrap_or(Value::Undefined);
                let object = self.heap[id.0].lock().unwrap_or_else(|p| p.into_inner());
                let found = match &object.kind {
                    ObjKind::Set(items) => items.iter().any(|item| strict_eq(item, &value)),
                    _ => false,
                };
                Ok(Value::Bool(found))
            }
            "delete" => {
                let value = args.first().cloned().unwrap_or(Value::Undefined);
                let mut object = self.heap[id.0].lock().unwrap_or_else(|p| p.into_inner());
                let removed = if let ObjKind::Set(items) = &mut object.kind {
                    if let Some(pos) = items.iter().position(|item| strict_eq(item, &value)) {
                        items.remove(pos);
                        true
                    } else {
                        false
                    }
                } else {
                    false
                };
                Ok(Value::Bool(removed))
            }
            "clear" => {
                let mut object = self.heap[id.0].lock().unwrap_or_else(|p| p.into_inner());
                if let ObjKind::Set(items) = &mut object.kind {
                    items.clear();
                }
                Ok(Value::Undefined)
            }
            "values" | "keys" => {
                let items: Vec<Value> = {
                    let object = self.heap[id.0].lock().unwrap_or_else(|p| p.into_inner());
                    match &object.kind {
                        ObjKind::Set(items) => items.clone(),
                        _ => Vec::new(),
                    }
                };
                let array = self.alloc(ObjKind::Array(items));
                Ok(Value::Obj(array))
            }
            "forEach" => {
                let items: Vec<Value> = {
                    let object = self.heap[id.0].lock().unwrap_or_else(|p| p.into_inner());
                    match &object.kind {
                        ObjKind::Set(items) => items.clone(),
                        _ => Vec::new(),
                    }
                };
                let callback = args.first().cloned().unwrap_or(Value::Undefined);
                let this_arg = args.get(1).cloned().unwrap_or(Value::Undefined);
                for item in items {
                    self.call_value(
                        callback.clone(),
                        this_arg.clone(),
                        &[item.clone(), item, Value::Obj(id)],
                        false,
                    )?;
                }
                Ok(Value::Undefined)
            }
            _ => Err(Signal::Throw(self.error_value(
                "TypeError",
                &format!("set method {key} is not implemented"),
            ))),
        }
    }

    fn call_weakmap_method(
        &mut self,
        id: ObjId,
        key: &str,
        args: &[Value],
    ) -> Result<Value, Signal> {
        let Some(key_id) = args.first().and_then(|value| match value {
            Value::Obj(obj) => Some(*obj),
            _ => None,
        }) else {
            if matches!(key, "set" | "get" | "has" | "delete") {
                return Err(Signal::Throw(self.error_value(
                    "TypeError",
                    "WeakMap keys must be objects",
                )));
            }
            return Ok(Value::Undefined);
        };
        match key {
            "set" => {
                let value = args.get(1).cloned().unwrap_or(Value::Undefined);
                let mut object = self.heap[id.0].lock().unwrap_or_else(|p| p.into_inner());
                if let ObjKind::WeakMap(entries) = &mut object.kind {
                    if let Some(slot) = entries.iter_mut().find(|(ek, _)| *ek == key_id) {
                        slot.1 = value;
                    } else {
                        entries.push((key_id, value));
                    }
                }
                Ok(Value::Obj(id))
            }
            "get" => {
                let object = self.heap[id.0].lock().unwrap_or_else(|p| p.into_inner());
                let found = match &object.kind {
                    ObjKind::WeakMap(entries) => entries
                        .iter()
                        .find(|(ek, _)| *ek == key_id)
                        .map(|(_, value)| value.clone()),
                    _ => None,
                };
                Ok(found.unwrap_or(Value::Undefined))
            }
            "has" => {
                let object = self.heap[id.0].lock().unwrap_or_else(|p| p.into_inner());
                let found = match &object.kind {
                    ObjKind::WeakMap(entries) => entries.iter().any(|(ek, _)| *ek == key_id),
                    _ => false,
                };
                Ok(Value::Bool(found))
            }
            "delete" => {
                let mut object = self.heap[id.0].lock().unwrap_or_else(|p| p.into_inner());
                let removed = if let ObjKind::WeakMap(entries) = &mut object.kind {
                    if let Some(pos) = entries.iter().position(|(ek, _)| *ek == key_id) {
                        entries.remove(pos);
                        true
                    } else {
                        false
                    }
                } else {
                    false
                };
                Ok(Value::Bool(removed))
            }
            _ => Err(Signal::Throw(self.error_value(
                "TypeError",
                &format!("WeakMap method {key} is not implemented"),
            ))),
        }
    }

    fn call_weakset_method(
        &mut self,
        id: ObjId,
        key: &str,
        args: &[Value],
    ) -> Result<Value, Signal> {
        let Some(key_id) = args.first().and_then(|value| match value {
            Value::Obj(obj) => Some(*obj),
            _ => None,
        }) else {
            if matches!(key, "add" | "has" | "delete") {
                return Err(Signal::Throw(self.error_value(
                    "TypeError",
                    "WeakSet values must be objects",
                )));
            }
            return Ok(Value::Undefined);
        };
        match key {
            "add" => {
                let mut object = self.heap[id.0].lock().unwrap_or_else(|p| p.into_inner());
                if let ObjKind::WeakSet(items) = &mut object.kind {
                    if !items.iter().any(|item| *item == key_id) {
                        items.push(key_id);
                    }
                }
                Ok(Value::Obj(id))
            }
            "has" => {
                let object = self.heap[id.0].lock().unwrap_or_else(|p| p.into_inner());
                let found = match &object.kind {
                    ObjKind::WeakSet(items) => items.iter().any(|item| *item == key_id),
                    _ => false,
                };
                Ok(Value::Bool(found))
            }
            "delete" => {
                let mut object = self.heap[id.0].lock().unwrap_or_else(|p| p.into_inner());
                let removed = if let ObjKind::WeakSet(items) = &mut object.kind {
                    if let Some(pos) = items.iter().position(|item| *item == key_id) {
                        items.remove(pos);
                        true
                    } else {
                        false
                    }
                } else {
                    false
                };
                Ok(Value::Bool(removed))
            }
            _ => Err(Signal::Throw(self.error_value(
                "TypeError",
                &format!("WeakSet method {key} is not implemented"),
            ))),
        }
    }
}

// ----- native constructors ---------------------------------------------

fn object_constructor(
    rt: &mut Runtime,
    args: &[Value],
    _this: Value,
    _new: bool,
) -> Result<Value, Signal> {
    // ToObject: an existing object (including arrays, functions, DOM wrappers
    // and jQuery collections) passes through unchanged. A missing, null or
    // undefined argument makes a new empty object. jQuery's makeArray calls
    // Object(e) to test array-likeness, so returning a fresh object here turned
    // $(collection) into a single-element collection holding the jQuery object
    // itself (job 00000447).
    match args.first() {
        Some(Value::Obj(id)) => Ok(Value::Obj(*id)),
        _ => {
            let id = rt.alloc(ObjKind::Object);
            Ok(Value::Obj(id))
        }
    }
}

fn typed_or_array_values(rt: &mut Runtime, value: &Value) -> Vec<Value> {
    if let Some(items) = array_like_elements(rt, value) {
        return items;
    }
    if let Value::Obj(id) = value {
        let snapshot = {
            let object = rt.heap[id.0].lock().unwrap_or_else(|p| p.into_inner());
            match &object.kind {
                ObjKind::TypedArray { kind, buffer, byte_offset, length } => {
                    (Some((*kind, *buffer, *byte_offset, *length)), None, None)
                }
                ObjKind::Set(items) => (None, Some(items.clone()), None),
                ObjKind::Map(entries) => (None, None, Some(entries.clone())),
                _ => (None, None, None),
            }
        };
        if let Some((kind, buffer, byte_offset, length)) = snapshot.0 {
            return (0..length)
                .map(|index| rt.typed_get(kind, buffer, byte_offset, length, index))
                .collect();
        }
        if let Some(items) = snapshot.1 {
            return items;
        }
        if let Some(entries) = snapshot.2 {
            return entries
                .into_iter()
                .map(|(key, value)| {
                    let pair = rt.alloc(ObjKind::Array(vec![key, value]));
                    Value::Obj(pair)
                })
                .collect();
        }
    }
    match value {
        Value::Str(text) => text.chars().map(|ch| Value::Str(ch.to_string())).collect(),
        _ => Vec::new(),
    }
}

fn array_buffer_constructor(
    rt: &mut Runtime,
    args: &[Value],
    _this: Value,
    _new: bool,
) -> Result<Value, Signal> {
    let length = args.first().map(to_number).unwrap_or(0.0);
    let length = if length.is_finite() && length > 0.0 {
        (length as usize).min(64 * 1024 * 1024)
    } else {
        0
    };
    let id = rt.alloc(ObjKind::ArrayBuffer(vec![0u8; length]));
    Ok(Value::Obj(id))
}

fn typed_array_constructor(
    rt: &mut Runtime,
    kind: TypedKind,
    args: &[Value],
) -> Result<Value, Signal> {
    let size = kind.size();
    let first = args.first().cloned().unwrap_or(Value::Undefined);
    match first {
        Value::Num(length) => {
            let length = if length.is_finite() && length > 0.0 {
                (length as usize).min(16 * 1024 * 1024 / size.max(1))
            } else {
                0
            };
            let buffer = rt.alloc(ObjKind::ArrayBuffer(vec![0u8; length * size]));
            let view = rt.alloc(ObjKind::TypedArray {
                kind,
                buffer,
                byte_offset: 0,
                length,
            });
            Ok(Value::Obj(view))
        }
        Value::Obj(id) => {
            let buffer_len = {
                let object = rt.heap[id.0].lock().unwrap_or_else(|p| p.into_inner());
                match &object.kind {
                    ObjKind::ArrayBuffer(bytes) => Some(bytes.len()),
                    _ => None,
                }
            };
            if let Some(buffer_len) = buffer_len {
                let offset = match args.get(1).map(to_number) {
                    Some(value) if value.is_finite() && value >= 0.0 => value as usize,
                    _ => 0,
                };
                let length = match args.get(2).map(to_number) {
                    Some(value) if value.is_finite() && value >= 0.0 => value as usize,
                    _ => (buffer_len.saturating_sub(offset)) / size,
                };
                if offset.saturating_add(length * size) > buffer_len {
                    return Err(Signal::Throw(
                        rt.error_value("RangeError", "typed array view out of bounds"),
                    ));
                }
                let view = rt.alloc(ObjKind::TypedArray {
                    kind,
                    buffer: id,
                    byte_offset: offset,
                    length,
                });
                return Ok(Value::Obj(view));
            }
            let values = typed_or_array_values(rt, &first);
            let buffer = rt.alloc(ObjKind::ArrayBuffer(vec![0u8; values.len() * size]));
            let view = rt.alloc(ObjKind::TypedArray {
                kind,
                buffer,
                byte_offset: 0,
                length: values.len(),
            });
            for (index, value) in values.iter().enumerate() {
                rt.typed_set(kind, buffer, 0, values.len(), index, value);
            }
            Ok(Value::Obj(view))
        }
        _ => {
            let buffer = rt.alloc(ObjKind::ArrayBuffer(Vec::new()));
            let view = rt.alloc(ObjKind::TypedArray {
                kind,
                buffer,
                byte_offset: 0,
                length: 0,
            });
            Ok(Value::Obj(view))
        }
    }
}

fn uint8_array_constructor(rt: &mut Runtime, args: &[Value], _this: Value, _new: bool) -> Result<Value, Signal> {
    typed_array_constructor(rt, TypedKind::Uint8, args)
}

fn int32_array_constructor(rt: &mut Runtime, args: &[Value], _this: Value, _new: bool) -> Result<Value, Signal> {
    typed_array_constructor(rt, TypedKind::Int32, args)
}

fn float64_array_constructor(rt: &mut Runtime, args: &[Value], _this: Value, _new: bool) -> Result<Value, Signal> {
    typed_array_constructor(rt, TypedKind::Float64, args)
}

fn data_view_constructor(
    rt: &mut Runtime,
    args: &[Value],
    _this: Value,
    _new: bool,
) -> Result<Value, Signal> {
    let Some(Value::Obj(buffer)) = args.first().cloned() else {
        return Err(Signal::Throw(
            rt.error_value("TypeError", "DataView requires an ArrayBuffer"),
        ));
    };
    let buffer_len = {
        let object = rt.heap[buffer.0].lock().unwrap_or_else(|p| p.into_inner());
        match &object.kind {
            ObjKind::ArrayBuffer(bytes) => Some(bytes.len()),
            _ => None,
        }
    };
    let Some(buffer_len) = buffer_len else {
        return Err(Signal::Throw(
            rt.error_value("TypeError", "DataView requires an ArrayBuffer"),
        ));
    };
    let byte_offset = match args.get(1).map(to_number) {
        Some(value) if value.is_finite() && value >= 0.0 => value as usize,
        _ => 0,
    };
    let byte_length = match args.get(2).map(to_number) {
        Some(value) if value.is_finite() && value >= 0.0 => value as usize,
        _ => buffer_len.saturating_sub(byte_offset),
    };
    if byte_offset.saturating_add(byte_length) > buffer_len {
        return Err(Signal::Throw(
            rt.error_value("RangeError", "DataView range out of bounds"),
        ));
    }
    let id = rt.alloc(ObjKind::DataView {
        buffer,
        byte_offset,
        byte_length,
    });
    Ok(Value::Obj(id))
}

fn array_constructor(
    rt: &mut Runtime,
    _args: &[Value],
    _this: Value,
    _new: bool,
) -> Result<Value, Signal> {
    let id = rt.alloc(ObjKind::Array(Vec::new()));
    Ok(Value::Obj(id))
}

fn error_constructor(
    rt: &mut Runtime,
    args: &[Value],
    _this: Value,
    _new: bool,
) -> Result<Value, Signal> {
    let message = args.first().map(to_string_value).unwrap_or_default();
    Ok(rt.error_value("Error", &message))
}

fn regexp_constructor(
    rt: &mut Runtime,
    args: &[Value],
    _this: Value,
    _new: bool,
) -> Result<Value, Signal> {
    if let Some(Value::Obj(id)) = args.first() {
        let existing = match &rt.heap[id.0].lock().unwrap_or_else(|p| p.into_inner()).kind {
            ObjKind::RegExp(regex) => Some(regex.clone()),
            _ => None,
        };
        if let Some(regex) = existing {
            if args.len() < 2 {
                let new_id = rt.alloc_regexp(regex);
                return Ok(Value::Obj(new_id));
            }
        }
    }
    let pattern = args.first().map(to_string_value).unwrap_or_default();
    let flags = args.get(1).map(to_string_value).unwrap_or_default();
    match Regex::compile(&pattern, &flags) {
        Ok(regex) => {
            let id = rt.alloc_regexp(regex);
            Ok(Value::Obj(id))
        }
        Err(message) => Err(Signal::Throw(rt.error_value("SyntaxError", &message))),
    }
}

fn map_constructor(
    rt: &mut Runtime,
    args: &[Value],
    _this: Value,
    _new: bool,
) -> Result<Value, Signal> {
    let id = rt.alloc(ObjKind::Map(Vec::new()));
    if let Some(iterable) = args.first() {
        if let Some(entries) = array_like_elements(rt, iterable) {
            for entry in entries {
                if let Some(pair) = array_like_elements(rt, &entry) {
                    if pair.len() >= 2 {
                        let mut object = rt.heap[id.0].lock().unwrap_or_else(|p| p.into_inner());
                        if let ObjKind::Map(map) = &mut object.kind {
                            if let Some(slot) =
                                map.iter_mut().find(|(ek, _)| strict_eq(ek, &pair[0]))
                            {
                                slot.1 = pair[1].clone();
                            } else {
                                map.push((pair[0].clone(), pair[1].clone()));
                            }
                        }
                    }
                }
            }
        }
    }
    Ok(Value::Obj(id))
}

fn set_constructor(
    rt: &mut Runtime,
    args: &[Value],
    _this: Value,
    _new: bool,
) -> Result<Value, Signal> {
    let id = rt.alloc(ObjKind::Set(Vec::new()));
    if let Some(iterable) = args.first() {
        if let Some(items) = array_like_elements(rt, iterable) {
            let mut object = rt.heap[id.0].lock().unwrap_or_else(|p| p.into_inner());
            if let ObjKind::Set(set) = &mut object.kind {
                for item in items {
                    if !set.iter().any(|existing| strict_eq(existing, &item)) {
                        set.push(item);
                    }
                }
            }
        }
    }
    Ok(Value::Obj(id))
}

fn weakmap_constructor(
    rt: &mut Runtime,
    args: &[Value],
    _this: Value,
    _new: bool,
) -> Result<Value, Signal> {
    let id = rt.alloc(ObjKind::WeakMap(Vec::new()));
    if let Some(iterable) = args.first() {
        if let Some(entries) = array_like_elements(rt, iterable) {
            for entry in entries {
                if let Some(pair) = array_like_elements(rt, &entry) {
                    if pair.len() >= 2 {
                        let Value::Obj(key_id) = pair[0] else {
                            return Err(Signal::Throw(
                                rt.error_value("TypeError", "WeakMap keys must be objects"),
                            ));
                        };
                        let mut object = rt.heap[id.0].lock().unwrap_or_else(|p| p.into_inner());
                        if let ObjKind::WeakMap(map) = &mut object.kind {
                            if let Some(slot) = map.iter_mut().find(|(ek, _)| *ek == key_id) {
                                slot.1 = pair[1].clone();
                            } else {
                                map.push((key_id, pair[1].clone()));
                            }
                        }
                    }
                }
            }
        }
    }
    Ok(Value::Obj(id))
}

fn weakset_constructor(
    rt: &mut Runtime,
    args: &[Value],
    _this: Value,
    _new: bool,
) -> Result<Value, Signal> {
    let id = rt.alloc(ObjKind::WeakSet(Vec::new()));
    if let Some(iterable) = args.first() {
        if let Some(items) = array_like_elements(rt, iterable) {
            let mut keys = Vec::with_capacity(items.len());
            for item in items {
                let Value::Obj(key_id) = item else {
                    return Err(Signal::Throw(
                        rt.error_value("TypeError", "WeakSet values must be objects"),
                    ));
                };
                keys.push(key_id);
            }
            let mut object = rt.heap[id.0].lock().unwrap_or_else(|p| p.into_inner());
            if let ObjKind::WeakSet(set) = &mut object.kind {
                for key_id in keys {
                    if !set.iter().any(|existing| *existing == key_id) {
                        set.push(key_id);
                    }
                }
            }
        }
    }
    Ok(Value::Obj(id))
}

fn symbol_constructor(
    rt: &mut Runtime,
    args: &[Value],
    _this: Value,
    _new: bool,
) -> Result<Value, Signal> {
    let description = args
        .first()
        .map(|value| match value {
            Value::Undefined => String::new(),
            other => to_string_value(other),
        })
        .unwrap_or_default();
    Ok(rt.symbol_value(description))
}

fn symbol_for(
    rt: &mut Runtime,
    args: &[Value],
    _this: Value,
    _new: bool,
) -> Result<Value, Signal> {
    let key = args.first().map(to_string_value).unwrap_or_default();
    if let Some(id) = rt.symbol_registry.get(&key) {
        return Ok(Value::Symbol(*id, key));
    }
    let id = rt.symbol_counter;
    rt.symbol_counter = rt.symbol_counter.wrapping_add(1).max(1);
    rt.symbol_registry.insert(key.clone(), id);
    Ok(Value::Symbol(id, key))
}

fn symbol_key_for(
    rt: &mut Runtime,
    args: &[Value],
    _this: Value,
    _new: bool,
) -> Result<Value, Signal> {
    match args.first() {
        Some(Value::Symbol(id, _)) => {
            let key = rt
                .symbol_registry
                .iter()
                .find(|(_, registered)| *registered == id)
                .map(|(key, _)| key.clone());
            Ok(key.map(Value::Str).unwrap_or(Value::Undefined))
        }
        _ => Ok(Value::Undefined),
    }
}

fn bigint_constructor(
    rt: &mut Runtime,
    args: &[Value],
    _this: Value,
    _new: bool,
) -> Result<Value, Signal> {
    let value = match args.first() {
        Some(Value::BigInt(n)) => Value::BigInt(*n),
        Some(Value::Num(n)) => {
            if !n.is_finite() || n.fract() != 0.0 {
                return Err(Signal::Throw(rt.error_value(
                    "RangeError",
                    "BigInt value must be an integer",
                )));
            }
            Value::BigInt(*n as i128)
        }
        Some(Value::Bool(b)) => Value::BigInt(if *b { 1 } else { 0 }),
        Some(Value::Str(text)) => match text.trim().parse::<i128>() {
            Ok(n) => Value::BigInt(n),
            Err(_) => {
                return Err(Signal::Throw(rt.error_value(
                    "SyntaxError",
                    "cannot convert string to BigInt",
                )))
            }
        },
        Some(Value::Undefined) => {
            return Err(Signal::Throw(
                rt.error_value("TypeError", "cannot convert undefined to BigInt"),
            ))
        }
        Some(Value::Null) => {
            return Err(Signal::Throw(
                rt.error_value("TypeError", "cannot convert null to BigInt"),
            ))
        }
        _ => Value::BigInt(0),
    };
    Ok(value)
}

fn string_constructor(
    _rt: &mut Runtime,
    args: &[Value],
    _this: Value,
    _new: bool,
) -> Result<Value, Signal> {
    if args.is_empty() {
        return Ok(Value::Str(String::new()));
    }
    Ok(Value::Str(to_string_value(&args[0])))
}

fn string_from_char_code(
    _rt: &mut Runtime,
    args: &[Value],
    _this: Value,
    _new: bool,
) -> Result<Value, Signal> {
    let mut out = String::new();
    for arg in args {
        let code = to_number(arg);
        if code.is_finite() {
            let code = (code as i64).rem_euclid(65536) as u32;
            if let Some(ch) = char::from_u32(code) {
                out.push(ch);
            }
        }
    }
    Ok(Value::Str(out))
}

fn number_constructor(
    _rt: &mut Runtime,
    args: &[Value],
    _this: Value,
    _new: bool,
) -> Result<Value, Signal> {
    if args.is_empty() {
        return Ok(Value::Num(0.0));
    }
    Ok(Value::Num(to_number(&args[0])))
}

fn math_random(
    rt: &mut Runtime,
    _args: &[Value],
    _this: Value,
    _new: bool,
) -> Result<Value, Signal> {
    // xorshift64* over the runtime RNG state, seeded from the clock unless a
    // deterministic seed was set (job 00000072).
    let value = rt.next_random();
    Ok(Value::Num(value))
}

fn math_exp(
    _rt: &mut Runtime,
    args: &[Value],
    _this: Value,
    _new: bool,
) -> Result<Value, Signal> {
    Ok(Value::Num(
        args.first().map(to_number).unwrap_or(f64::NAN).exp(),
    ))
}

fn math_log2(
    _rt: &mut Runtime,
    args: &[Value],
    _this: Value,
    _new: bool,
) -> Result<Value, Signal> {
    Ok(Value::Num(
        args.first().map(to_number).unwrap_or(f64::NAN).log2(),
    ))
}

fn math_log10(
    _rt: &mut Runtime,
    args: &[Value],
    _this: Value,
    _new: bool,
) -> Result<Value, Signal> {
    Ok(Value::Num(
        args.first().map(to_number).unwrap_or(f64::NAN).log10(),
    ))
}

fn math_asin(
    _rt: &mut Runtime,
    args: &[Value],
    _this: Value,
    _new: bool,
) -> Result<Value, Signal> {
    Ok(Value::Num(
        args.first().map(to_number).unwrap_or(f64::NAN).asin(),
    ))
}

fn math_acos(
    _rt: &mut Runtime,
    args: &[Value],
    _this: Value,
    _new: bool,
) -> Result<Value, Signal> {
    Ok(Value::Num(
        args.first().map(to_number).unwrap_or(f64::NAN).acos(),
    ))
}

fn math_atan(
    _rt: &mut Runtime,
    args: &[Value],
    _this: Value,
    _new: bool,
) -> Result<Value, Signal> {
    Ok(Value::Num(
        args.first().map(to_number).unwrap_or(f64::NAN).atan(),
    ))
}

fn math_atan2(
    _rt: &mut Runtime,
    args: &[Value],
    _this: Value,
    _new: bool,
) -> Result<Value, Signal> {
    let y = args.first().map(to_number).unwrap_or(f64::NAN);
    let x = args.get(1).map(to_number).unwrap_or(f64::NAN);
    Ok(Value::Num(y.atan2(x)))
}

fn math_cbrt(
    _rt: &mut Runtime,
    args: &[Value],
    _this: Value,
    _new: bool,
) -> Result<Value, Signal> {
    Ok(Value::Num(
        args.first().map(to_number).unwrap_or(f64::NAN).cbrt(),
    ))
}

fn math_hypot(
    _rt: &mut Runtime,
    args: &[Value],
    _this: Value,
    _new: bool,
) -> Result<Value, Signal> {
    let mut sum = 0.0f64;
    let mut any_inf = false;
    let mut any_nan = false;
    for arg in args {
        let n = to_number(arg);
        if n.is_infinite() {
            any_inf = true;
        } else if n.is_nan() {
            any_nan = true;
        } else {
            sum += n * n;
        }
    }
    if any_inf {
        Ok(Value::Num(f64::INFINITY))
    } else if any_nan {
        Ok(Value::Num(f64::NAN))
    } else {
        Ok(Value::Num(sum.sqrt()))
    }
}

fn math_imul(
    _rt: &mut Runtime,
    args: &[Value],
    _this: Value,
    _new: bool,
) -> Result<Value, Signal> {
    let a = args.first().map(to_int32).unwrap_or(0);
    let b = args.get(1).map(to_int32).unwrap_or(0);
    Ok(Value::Num(a.wrapping_mul(b) as f64))
}

fn math_clz32(
    _rt: &mut Runtime,
    args: &[Value],
    _this: Value,
    _new: bool,
) -> Result<Value, Signal> {
    let n = args.first().map(|v| to_uint32(v)).unwrap_or(0);
    Ok(Value::Num(n.leading_zeros() as f64))
}

fn math_fround(
    _rt: &mut Runtime,
    args: &[Value],
    _this: Value,
    _new: bool,
) -> Result<Value, Signal> {
    let n = args.first().map(to_number).unwrap_or(f64::NAN);
    Ok(Value::Num(n as f32 as f64))
}

fn math_floor(
    _rt: &mut Runtime,
    args: &[Value],
    _this: Value,
    _new: bool,
) -> Result<Value, Signal> {
    Ok(Value::Num(
        args.first().map(to_number).unwrap_or(f64::NAN).floor(),
    ))
}

fn math_ceil(
    _rt: &mut Runtime,
    args: &[Value],
    _this: Value,
    _new: bool,
) -> Result<Value, Signal> {
    Ok(Value::Num(
        args.first().map(to_number).unwrap_or(f64::NAN).ceil(),
    ))
}

fn math_round(
    _rt: &mut Runtime,
    args: &[Value],
    _this: Value,
    _new: bool,
) -> Result<Value, Signal> {
    Ok(Value::Num(
        args.first().map(to_number).unwrap_or(f64::NAN).round(),
    ))
}

fn math_abs(
    _rt: &mut Runtime,
    args: &[Value],
    _this: Value,
    _new: bool,
) -> Result<Value, Signal> {
    Ok(Value::Num(
        args.first().map(to_number).unwrap_or(f64::NAN).abs(),
    ))
}

fn math_max(
    _rt: &mut Runtime,
    args: &[Value],
    _this: Value,
    _new: bool,
) -> Result<Value, Signal> {
    let mut result = f64::NEG_INFINITY;
    for arg in args {
        let n = to_number(arg);
        if n.is_nan() {
            return Ok(Value::Num(f64::NAN));
        }
        if n > result {
            result = n;
        }
    }
    Ok(Value::Num(result))
}

fn math_min(
    _rt: &mut Runtime,
    args: &[Value],
    _this: Value,
    _new: bool,
) -> Result<Value, Signal> {
    let mut result = f64::INFINITY;
    for arg in args {
        let n = to_number(arg);
        if n.is_nan() {
            return Ok(Value::Num(f64::NAN));
        }
        if n < result {
            result = n;
        }
    }
    Ok(Value::Num(result))
}

fn math_sqrt(
    _rt: &mut Runtime,
    args: &[Value],
    _this: Value,
    _new: bool,
) -> Result<Value, Signal> {
    Ok(Value::Num(
        args.first().map(to_number).unwrap_or(f64::NAN).sqrt(),
    ))
}

fn math_pow(
    _rt: &mut Runtime,
    args: &[Value],
    _this: Value,
    _new: bool,
) -> Result<Value, Signal> {
    let base = args.first().map(to_number).unwrap_or(f64::NAN);
    let exponent = args.get(1).map(to_number).unwrap_or(f64::NAN);
    Ok(Value::Num(base.powf(exponent)))
}

fn math_sin(
    _rt: &mut Runtime,
    args: &[Value],
    _this: Value,
    _new: bool,
) -> Result<Value, Signal> {
    Ok(Value::Num(
        args.first().map(to_number).unwrap_or(f64::NAN).sin(),
    ))
}

fn math_cos(
    _rt: &mut Runtime,
    args: &[Value],
    _this: Value,
    _new: bool,
) -> Result<Value, Signal> {
    Ok(Value::Num(
        args.first().map(to_number).unwrap_or(f64::NAN).cos(),
    ))
}

fn math_tan(
    _rt: &mut Runtime,
    args: &[Value],
    _this: Value,
    _new: bool,
) -> Result<Value, Signal> {
    Ok(Value::Num(
        args.first().map(to_number).unwrap_or(f64::NAN).tan(),
    ))
}

fn math_log(
    _rt: &mut Runtime,
    args: &[Value],
    _this: Value,
    _new: bool,
) -> Result<Value, Signal> {
    Ok(Value::Num(
        args.first().map(to_number).unwrap_or(f64::NAN).ln(),
    ))
}

fn math_trunc(
    _rt: &mut Runtime,
    args: &[Value],
    _this: Value,
    _new: bool,
) -> Result<Value, Signal> {
    Ok(Value::Num(
        args.first().map(to_number).unwrap_or(f64::NAN).trunc(),
    ))
}

fn math_sign(
    _rt: &mut Runtime,
    args: &[Value],
    _this: Value,
    _new: bool,
) -> Result<Value, Signal> {
    let n = args.first().map(to_number).unwrap_or(f64::NAN);
    let sign = if n.is_nan() {
        f64::NAN
    } else if n > 0.0 {
        1.0
    } else if n < 0.0 {
        -1.0
    } else {
        n
    };
    Ok(Value::Num(sign))
}

fn parse_integer(value: &Value, radix: Option<f64>) -> f64 {
    let text = to_string_value(value);
    let mut s = text.trim_start();
    let mut sign = 1.0;
    if let Some(rest) = s.strip_prefix('-') {
        sign = -1.0;
        s = rest;
    } else if let Some(rest) = s.strip_prefix('+') {
        s = rest;
    }
    let mut radix = radix.map(|n| n as u32).unwrap_or(0);
    if radix != 0 && !(2..=36).contains(&radix) {
        return f64::NAN;
    }
    if radix == 0 {
        if s.starts_with("0x") || s.starts_with("0X") {
            radix = 16;
            s = &s[2..];
        } else {
            radix = 10;
        }
    } else if radix == 16 && (s.starts_with("0x") || s.starts_with("0X")) {
        s = &s[2..];
    }
    let mut number = 0.0f64;
    let mut any = false;
    for ch in s.chars() {
        match ch.to_digit(radix) {
            Some(digit) => {
                number = number * radix as f64 + digit as f64;
                any = true;
            }
            None => break,
        }
    }
    if any {
        sign * number
    } else {
        f64::NAN
    }
}

fn parse_int(
    _rt: &mut Runtime,
    args: &[Value],
    _this: Value,
    _new: bool,
) -> Result<Value, Signal> {
    let value = args.first().unwrap_or(&Value::Undefined);
    let radix = args.get(1).map(to_number);
    Ok(Value::Num(parse_integer(value, radix)))
}

fn parse_float(
    _rt: &mut Runtime,
    args: &[Value],
    _this: Value,
    _new: bool,
) -> Result<Value, Signal> {
    let text = args.first().map(to_string_value).unwrap_or_default();
    let trimmed = text.trim_start();
    let mut candidate = String::new();
    for ch in trimmed.chars() {
        if ch.is_ascii_digit() || matches!(ch, '+' | '-' | '.' | 'e' | 'E') {
            candidate.push(ch);
        } else {
            break;
        }
    }
    loop {
        if let Ok(number) = candidate.parse::<f64>() {
            return Ok(Value::Num(number));
        }
        if candidate.pop().is_none() {
            return Ok(Value::Num(f64::NAN));
        }
    }
}

fn is_finite(
    _rt: &mut Runtime,
    args: &[Value],
    _this: Value,
    _new: bool,
) -> Result<Value, Signal> {
    let n = args.first().map(to_number).unwrap_or(f64::NAN);
    Ok(Value::Bool(n.is_finite()))
}

fn is_nan(
    _rt: &mut Runtime,
    args: &[Value],
    _this: Value,
    _new: bool,
) -> Result<Value, Signal> {
    let n = args.first().map(to_number).unwrap_or(f64::NAN);
    Ok(Value::Bool(n.is_nan()))
}

fn array_is_array(
    rt: &mut Runtime,
    args: &[Value],
    _this: Value,
    _new: bool,
) -> Result<Value, Signal> {
    let yes = match args.first() {
        Some(Value::Obj(id)) => matches!(rt.heap[id.0].lock().unwrap_or_else(|p| p.into_inner()).kind, ObjKind::Array(_)),
        _ => false,
    };
    Ok(Value::Bool(yes))
}

fn function_proto_to_string(
    rt: &mut Runtime,
    _args: &[Value],
    this: Value,
    _new: bool,
) -> Result<Value, Signal> {
    let Value::Obj(id) = this else {
        return Err(Signal::Throw(rt.error_value(
            "TypeError",
            "Function.prototype.toString requires a function",
        )));
    };
    let text = {
        let object = rt.heap[id.0].lock().unwrap_or_else(|p| p.into_inner());
        match &object.kind {
            ObjKind::Function { f, name } => {
                let name = name.as_deref().unwrap_or("");
                // Built-ins and host callbacks have no JS source. The ES2018
                // `[native code]` form is what jQuery's isPlainObject compares
                // (`fnToString.call(Ctor) === fnToString.call(Object)`), so a
                // native built-in must not read like a user constructor.
                Some(match f {
                    Func::Native(_) => format!("function {name}() {{ [native code] }}"),
                    Func::User(_) => format!("function {name}() {{ [code] }}"),
                })
            }
            _ => None,
        }
    };
    match text {
        Some(text) => Ok(Value::Str(text)),
        None => Err(Signal::Throw(rt.error_value(
            "TypeError",
            "Function.prototype.toString requires a function",
        ))),
    }
}

fn function_call_native(
    rt: &mut Runtime,
    args: &[Value],
    this: Value,
    _new: bool,
) -> Result<Value, Signal> {
    let this_arg = args.first().cloned().unwrap_or(Value::Undefined);
    let rest: Vec<Value> = args.iter().skip(1).cloned().collect();
    rt.call_value(this, this_arg, &rest, false)
}

fn function_apply_native(
    rt: &mut Runtime,
    args: &[Value],
    this: Value,
    _new: bool,
) -> Result<Value, Signal> {
    let this_arg = args.first().cloned().unwrap_or(Value::Undefined);
    let call_args = match args.get(1) {
        Some(list) => array_like_elements(rt, list).unwrap_or_default(),
        None => Vec::new(),
    };
    rt.call_value(this, this_arg, &call_args, false)
}

fn function_bind_native(
    rt: &mut Runtime,
    args: &[Value],
    this: Value,
    _new: bool,
) -> Result<Value, Signal> {
    if !rt.is_function(&this) {
        return Err(Signal::Throw(
            rt.error_value("TypeError", "Function.prototype.bind called on a non-function"),
        ));
    }
    let bound_this = args.first().cloned().unwrap_or(Value::Undefined);
    let bound_args: Vec<Value> = args.iter().skip(1).cloned().collect();
    let target = this;
    let mut captures = vec![target.clone(), bound_this.clone()];
    captures.extend(bound_args.iter().cloned());
    let bound = rt.native_function_capturing(
        Some("bound"),
        &captures,
        move |rt, call_args, _call_this, is_new| {
            let mut combined = bound_args.clone();
            combined.extend_from_slice(call_args);
            let receiver = if is_new {
                Value::Undefined
            } else {
                bound_this.clone()
            };
            rt.call_value(target.clone(), receiver, &combined, is_new)
        },
    );
    Ok(Value::Obj(bound))
}

fn uri_encode_component(
    _rt: &mut Runtime,
    args: &[Value],
    _this: Value,
    _new: bool,
) -> Result<Value, Signal> {
    let input = args.first().map(to_string_value).unwrap_or_default();
    Ok(Value::Str(percent_encode(&input, false)))
}

fn uri_encode(
    _rt: &mut Runtime,
    args: &[Value],
    _this: Value,
    _new: bool,
) -> Result<Value, Signal> {
    let input = args.first().map(to_string_value).unwrap_or_default();
    Ok(Value::Str(percent_encode(&input, true)))
}

fn uri_decode_component(
    rt: &mut Runtime,
    args: &[Value],
    _this: Value,
    _new: bool,
) -> Result<Value, Signal> {
    let input = args.first().map(to_string_value).unwrap_or_default();
    match percent_decode(&input, false) {
        Ok(text) => Ok(Value::Str(text)),
        Err(message) => Err(Signal::Throw(rt.error_value("URIError", &message))),
    }
}

fn uri_decode(
    rt: &mut Runtime,
    args: &[Value],
    _this: Value,
    _new: bool,
) -> Result<Value, Signal> {
    let input = args.first().map(to_string_value).unwrap_or_default();
    match percent_decode(&input, true) {
        Ok(text) => Ok(Value::Str(text)),
        Err(message) => Err(Signal::Throw(rt.error_value("URIError", &message))),
    }
}

fn is_uri_unreserved(byte: u8) -> bool {
    byte.is_ascii_alphanumeric() || matches!(byte, b'-' | b'_' | b'.' | b'!' | b'~' | b'*' | b'\'' | b'(' | b')')
}

fn is_uri_reserved(byte: u8) -> bool {
    matches!(
        byte,
        b';' | b',' | b'/' | b'?' | b':' | b'@' | b'&' | b'=' | b'+' | b'$' | b'#'
    )
}

fn percent_encode(input: &str, whole_uri: bool) -> String {
    let mut out = String::new();
    for byte in input.bytes() {
        if is_uri_unreserved(byte) || (whole_uri && is_uri_reserved(byte)) {
            out.push(byte as char);
        } else {
            out.push_str(&format!("%{:02X}", byte));
        }
    }
    out
}

fn percent_decode(input: &str, whole_uri: bool) -> Result<String, String> {
    let bytes = input.as_bytes();
    let mut out: Vec<u8> = Vec::with_capacity(bytes.len());
    let mut index = 0;
    while index < bytes.len() {
        if bytes[index] != b'%' {
            out.push(bytes[index]);
            index += 1;
            continue;
        }
        if index + 2 >= bytes.len() {
            return Err("malformed URI component".to_string());
        }
        let hi = (bytes[index + 1] as char).to_digit(16);
        let lo = (bytes[index + 2] as char).to_digit(16);
        let (Some(hi), Some(lo)) = (hi, lo) else {
            return Err("malformed URI component".to_string());
        };
        let byte = ((hi << 4) | lo) as u8;
        if whole_uri && is_uri_reserved(byte) {
            out.extend_from_slice(&bytes[index..index + 3]);
        } else {
            out.push(byte);
        }
        index += 3;
    }
    String::from_utf8(out).map_err(|_| "URI component is not valid UTF-8".to_string())
}

fn function_constructor(
    rt: &mut Runtime,
    args: &[Value],
    _this: Value,
    _new: bool,
) -> Result<Value, Signal> {
    let mut params = Vec::new();
    if args.len() > 1 {
        for arg in &args[..args.len() - 1] {
            for name in to_string_value(arg).split(',') {
                let name = name.trim();
                if !name.is_empty() {
                    params.push(Param::Name(name.to_string()));
                }
            }
        }
    }
    let body_source = args.last().map(to_string_value).unwrap_or_default();
    let program = match parse(&body_source) {
        Ok(program) => program,
        Err(error) => {
            return Err(Signal::Throw(
                rt.error_value("SyntaxError", &error.message),
            ))
        }
    };
    let uses_arguments = body_uses_arguments(&program.body);
    let user = UserFn {
        params: Arc::new(params),
        body: Arc::new(program.body),
        env: rt.global_env.clone(),
        arrow: false,
        is_async: false,
        generator: false,
        uses_arguments,
    };
    let id = rt.alloc(ObjKind::Function {
        f: Func::User(user),
        name: Some("anonymous".to_string()),
    });
    Ok(Value::Obj(id))
}

fn array_like_elements(rt: &Runtime, value: &Value) -> Option<Vec<Value>> {
    let Value::Obj(id) = value else {
        return None;
    };
    let object = rt.heap[id.0].lock().unwrap_or_else(|p| p.into_inner());
    match &object.kind {
        ObjKind::Array(elements) => Some(elements.clone()),
        _ => {
            let length = match object.props.get("length") {
                Some(Value::Num(n)) => *n as usize,
                _ => 0,
            };
            let mut out = Vec::with_capacity(length);
            for index in 0..length {
                out.push(
                    object
                        .props
                        .get(&index.to_string())
                        .cloned()
                        .unwrap_or(Value::Undefined),
                );
            }
            Some(out)
        }
    }
}

fn array_proto_lastindexof(
    rt: &mut Runtime,
    args: &[Value],
    this: Value,
    _new: bool,
) -> Result<Value, Signal> {
    let elements = array_like_elements(rt, &this).unwrap_or_default();
    let search = args.first().cloned().unwrap_or(Value::Undefined);
    let start = args
        .get(1)
        .map(|v| {
            let n = to_number(v);
            if n.is_nan() {
                elements.len() as isize - 1
            } else if n < 0.0 {
                (elements.len() as isize + n as isize).max(-1)
            } else {
                (n as isize).min(elements.len() as isize - 1)
            }
        })
        .unwrap_or(elements.len() as isize - 1);
    if start < 0 {
        return Ok(Value::Num(-1.0));
    }
    for index in (0..=start as usize).rev() {
        if let Some(value) = elements.get(index) {
            if strict_eq(value, &search) {
                return Ok(Value::Num(index as f64));
            }
        }
    }
    Ok(Value::Num(-1.0))
}

fn flatten_into(rt: &Runtime, elements: &[Value], depth: usize, out: &mut Vec<Value>) {
    for item in elements {
        if depth > 0 {
            if let Value::Obj(id) = item {
                let nested = {
                    let object = rt.heap[id.0].lock().unwrap_or_else(|p| p.into_inner());
                    match &object.kind {
                        ObjKind::Array(items) => Some(items.clone()),
                        _ => None,
                    }
                };
                if let Some(items) = nested {
                    flatten_into(rt, &items, depth - 1, out);
                    continue;
                }
            }
        }
        out.push(item.clone());
    }
}

fn array_proto_flat(
    rt: &mut Runtime,
    args: &[Value],
    this: Value,
    _new: bool,
) -> Result<Value, Signal> {
    let elements = array_like_elements(rt, &this).unwrap_or_default();
    let depth = match args.first() {
        None | Some(Value::Undefined) => 1usize,
        Some(v) => {
            let n = to_number(v);
            if n.is_infinite() && n > 0.0 {
                100usize
            } else if !n.is_finite() || n <= 0.0 {
                0
            } else {
                n as usize
            }
        }
    };
    let mut out = Vec::new();
    flatten_into(rt, &elements, depth, &mut out);
    let id = rt.alloc(ObjKind::Array(out));
    Ok(Value::Obj(id))
}

fn array_proto_flat_map(
    rt: &mut Runtime,
    args: &[Value],
    this: Value,
    _new: bool,
) -> Result<Value, Signal> {
    let elements = array_like_elements(rt, &this).unwrap_or_default();
    let callback = args.first().cloned().unwrap_or(Value::Undefined);
    let this_arg = args.get(1).cloned().unwrap_or(Value::Undefined);
    let mut mapped = Vec::with_capacity(elements.len());
    for (index, item) in elements.iter().enumerate() {
        let result = rt.call_value(
            callback.clone(),
            this_arg.clone(),
            &[item.clone(), Value::Num(index as f64), this.clone()],
            false,
        )?;
        if let Value::Obj(id) = result {
            let nested = {
                let object = rt.heap[id.0].lock().unwrap_or_else(|p| p.into_inner());
                match &object.kind {
                    ObjKind::Array(items) => Some(items.clone()),
                    _ => None,
                }
            };
            if let Some(items) = nested {
                mapped.extend(items);
                continue;
            }
        }
        mapped.push(result);
    }
    let id = rt.alloc(ObjKind::Array(mapped));
    Ok(Value::Obj(id))
}

fn array_proto_to_reversed(
    rt: &mut Runtime,
    _args: &[Value],
    this: Value,
    _new: bool,
) -> Result<Value, Signal> {
    let mut elements = array_like_elements(rt, &this).unwrap_or_default();
    elements.reverse();
    let id = rt.alloc(ObjKind::Array(elements));
    Ok(Value::Obj(id))
}

fn array_proto_find_last(
    rt: &mut Runtime,
    args: &[Value],
    this: Value,
    _new: bool,
) -> Result<Value, Signal> {
    let elements = array_like_elements(rt, &this).unwrap_or_default();
    let callback = args.first().cloned().unwrap_or(Value::Undefined);
    let this_arg = args.get(1).cloned().unwrap_or(Value::Undefined);
    for index in (0..elements.len()).rev() {
        let result = rt.call_value(
            callback.clone(),
            this_arg.clone(),
            &[
                elements[index].clone(),
                Value::Num(index as f64),
                this.clone(),
            ],
            false,
        )?;
        if truthy(&result) {
            return Ok(elements[index].clone());
        }
    }
    Ok(Value::Undefined)
}

fn array_proto_find_last_index(
    rt: &mut Runtime,
    args: &[Value],
    this: Value,
    _new: bool,
) -> Result<Value, Signal> {
    let elements = array_like_elements(rt, &this).unwrap_or_default();
    let callback = args.first().cloned().unwrap_or(Value::Undefined);
    let this_arg = args.get(1).cloned().unwrap_or(Value::Undefined);
    for index in (0..elements.len()).rev() {
        let result = rt.call_value(
            callback.clone(),
            this_arg.clone(),
            &[
                elements[index].clone(),
                Value::Num(index as f64),
                this.clone(),
            ],
            false,
        )?;
        if truthy(&result) {
            return Ok(Value::Num(index as f64));
        }
    }
    Ok(Value::Num(-1.0))
}

fn array_proto_values(
    rt: &mut Runtime,
    _args: &[Value],
    this: Value,
    _new: bool,
) -> Result<Value, Signal> {
    let elements = array_like_elements(rt, &this).unwrap_or_default();
    let id = rt.alloc(ObjKind::Array(elements));
    Ok(Value::Obj(id))
}

fn string_proto_code_point_at(
    _rt: &mut Runtime,
    args: &[Value],
    this: Value,
    _new: bool,
) -> Result<Value, Signal> {
    let text = match this {
        Value::Str(text) => text,
        other => to_string_value(&other),
    };
    let index = args.first().map(to_number).unwrap_or(f64::NAN);
    if !index.is_finite() || index < 0.0 {
        return Ok(Value::Undefined);
    }
    let Some(ch) = text.chars().nth(index as usize) else {
        return Ok(Value::Undefined);
    };
    // Surrogate pair in the JS UTF-16 view: decode the pair when a low
    // surrogate follows a high one.
    let code = ch as u32;
    if (0xD800..=0xDBFF).contains(&code) {
        if let Some(low) = text.chars().nth(index as usize + 1) {
            let low_code = low as u32;
            if (0xDC00..=0xDFFF).contains(&low_code) {
                return Ok(Value::Num(
                    (0x10000 + ((code - 0xD800) << 10) + (low_code - 0xDC00)) as f64,
                ));
            }
        }
    }
    Ok(Value::Num(ch as u32 as f64))
}

fn string_proto_replace_all(
    rt: &mut Runtime,
    args: &[Value],
    this: Value,
    _new: bool,
) -> Result<Value, Signal> {
    let text = match this {
        Value::Str(text) => text,
        other => to_string_value(&other),
    };
    let needle = args.first().map(to_string_value).unwrap_or_default();
    let replacement = args.get(1).map(to_string_value).unwrap_or_default();
    if needle.is_empty() {
        let mut out = String::new();
        for ch in text.chars() {
            out.push_str(&replacement);
            out.push(ch);
        }
        out.push_str(&replacement);
        return Ok(Value::Str(out));
    }
    let _ = rt;
    Ok(Value::Str(text.replace(&needle, &replacement)))
}

fn string_proto_match_all(
    rt: &mut Runtime,
    args: &[Value],
    this: Value,
    _new: bool,
) -> Result<Value, Signal> {
    let text = match this {
        Value::Str(text) => text,
        other => to_string_value(&other),
    };
    let regex = rt.regex_arg(args, "")?;
    let chars: Vec<char> = text.chars().collect();
    let matches = regex.find_all(&text);
    let mut rows = Vec::with_capacity(matches.len());
    for found in matches {
        let mut items = vec![Value::Str(found.group_text(&chars, 0).unwrap_or_default())];
        for group in 1..=found.groups.len() {
            items.push(match found.group_text(&chars, group) {
                Some(text) => Value::Str(text),
                None => Value::Undefined,
            });
        }
        let row = rt.alloc(ObjKind::Array(items));
        rt.set_prop(row, "index", Value::Num(found.start as f64));
        rt.set_prop(row, "input", Value::Str(text.clone()));
        rows.push(Value::Obj(row));
    }
    let array = rt.alloc(ObjKind::Array(rows));
    Ok(Value::Obj(array))
}

fn number_is_integer(
    _rt: &mut Runtime,
    args: &[Value],
    _this: Value,
    _new: bool,
) -> Result<Value, Signal> {
    let ok = match args.first() {
        Some(Value::Num(n)) => n.is_finite() && n.fract() == 0.0,
        _ => false,
    };
    Ok(Value::Bool(ok))
}

fn number_is_safe_integer(
    _rt: &mut Runtime,
    args: &[Value],
    _this: Value,
    _new: bool,
) -> Result<Value, Signal> {
    let ok = match args.first() {
        Some(Value::Num(n)) => {
            n.is_finite() && n.fract() == 0.0 && n.abs() <= 9_007_199_254_740_991.0
        }
        _ => false,
    };
    Ok(Value::Bool(ok))
}

fn number_proto_to_fixed(
    _rt: &mut Runtime,
    args: &[Value],
    this: Value,
    _new: bool,
) -> Result<Value, Signal> {
    let n = to_number(&this);
    let digits = args.first().map(to_number).unwrap_or(0.0);
    let digits = if digits.is_finite() && digits >= 0.0 && digits <= 100.0 {
        digits as usize
    } else {
        0
    };
    if !n.is_finite() {
        return Ok(Value::Str(format_num(n)));
    }
    Ok(Value::Str(format!("{:.*}", digits, n)))
}

fn number_proto_to_string(
    _rt: &mut Runtime,
    args: &[Value],
    this: Value,
    _new: bool,
) -> Result<Value, Signal> {
    let n = to_number(&this);
    let radix = args.first().map(to_number).unwrap_or(10.0);
    if radix.is_finite() && radix >= 2.0 && radix <= 36.0 {
        let radix = radix as u32;
        if radix != 10 && n.is_finite() && n.fract() == 0.0 && radix != 0 {
            let negative = n < 0.0;
            let mut value = (n.abs()) as u64;
            let digits = "0123456789abcdefghijklmnopqrstuvwxyz";
            let mut out = String::new();
            if value == 0 {
                out.push('0');
            }
            while value > 0 {
                out.push(digits.as_bytes()[(value % radix as u64) as usize] as char);
                value /= radix as u64;
            }
            let mut out: String = out.chars().rev().collect();
            if negative {
                out.insert(0, '-');
            }
            return Ok(Value::Str(out));
        }
    }
    Ok(Value::Str(format_num(n)))
}

fn array_proto_join(
    rt: &mut Runtime,
    args: &[Value],
    this: Value,
    _new: bool,
) -> Result<Value, Signal> {
    let elements = array_like_elements(rt, &this).unwrap_or_default();
    let separator = args
        .first()
        .map(to_string_value)
        .unwrap_or_else(|| ",".to_string());
    let parts: Vec<String> = elements.iter().map(to_string_value).collect();
    Ok(Value::Str(parts.join(&separator)))
}

fn array_proto_push(
    rt: &mut Runtime,
    args: &[Value],
    this: Value,
    _new: bool,
) -> Result<Value, Signal> {
    if let Value::Obj(id) = this {
        let mut object = rt.heap[id.0].lock().unwrap_or_else(|p| p.into_inner());
        if let ObjKind::Array(elements) = &mut object.kind {
            elements.extend_from_slice(args);
            return Ok(Value::Num(elements.len() as f64));
        }
        // Array.prototype.push is intentionally generic over array-like objects.
        let mut index = match object.props.get("length") {
            Some(Value::Num(n)) if n.is_finite() && *n > 0.0 => *n as usize,
            _ => 0,
        };
        for value in args {
            object.props.insert(index.to_string(), value.clone());
            index += 1;
        }
        object
            .props
            .insert("length".to_string(), Value::Num(index as f64));
        return Ok(Value::Num(index as f64));
    }
    Err(Signal::Throw(
        rt.error_value("TypeError", "Array.prototype.push requires an array"),
    ))
}

fn array_proto_slice(
    rt: &mut Runtime,
    args: &[Value],
    this: Value,
    _new: bool,
) -> Result<Value, Signal> {
    let elements = array_like_elements(rt, &this).unwrap_or_default();
    let len = elements.len() as isize;
    let start = args.first().map(to_number).unwrap_or(0.0) as isize;
    let begin = if start < 0 {
        (len + start).max(0) as usize
    } else {
        start.min(len) as usize
    };
    let end = match args.get(1) {
        Some(value) => {
            let e = to_number(value) as isize;
            if e < 0 {
                (len + e).max(0) as usize
            } else {
                e.min(len) as usize
            }
        }
        None => elements.len(),
    }
    .max(begin);
    let id = rt.alloc(ObjKind::Array(elements[begin..end].to_vec()));
    Ok(Value::Obj(id))
}

fn array_proto_indexof(
    rt: &mut Runtime,
    args: &[Value],
    this: Value,
    _new: bool,
) -> Result<Value, Signal> {
    let elements = array_like_elements(rt, &this).unwrap_or_default();
    let needle = args.first().cloned().unwrap_or(Value::Undefined);
    let position = elements.iter().position(|value| strict_eq(value, &needle));
    Ok(Value::Num(position.map(|i| i as f64).unwrap_or(-1.0)))
}

fn sort_array_values(
    rt: &mut Runtime,
    elements: &mut Vec<Value>,
    comparator: Value,
) -> Result<(), Signal> {
    if rt.is_function(&comparator) {
        let mut sorted: Vec<Value> = Vec::with_capacity(elements.len());
        for item in elements.drain(..) {
            let mut pos = sorted.len();
            while pos > 0 {
                let order = rt.call_value(
                    comparator.clone(),
                    Value::Undefined,
                    &[sorted[pos - 1].clone(), item.clone()],
                    false,
                )?;
                if to_number(&order) > 0.0 {
                    pos -= 1;
                } else {
                    break;
                }
            }
            sorted.insert(pos, item);
        }
        *elements = sorted;
    } else {
        elements.sort_by(|a, b| to_string_value(a).cmp(&to_string_value(b)));
    }
    Ok(())
}

fn write_array_like(rt: &mut Runtime, this: &Value, elements: Vec<Value>) {
    let Value::Obj(id) = this else {
        return;
    };
    let mut object = rt.heap[id.0].lock().unwrap_or_else(|p| p.into_inner());
    if let ObjKind::Array(existing) = &mut object.kind {
        *existing = elements;
        return;
    }
    let old_len = match object.props.get("length") {
        Some(Value::Num(n)) if n.is_finite() && *n > 0.0 => *n as usize,
        _ => 0,
    };
    for index in elements.len()..old_len {
        object.props.remove(&index.to_string());
    }
    for (index, value) in elements.iter().enumerate() {
        object.props.insert(index.to_string(), value.clone());
    }
    object
        .props
        .insert("length".to_string(), Value::Num(elements.len() as f64));
}

fn array_proto_sort(
    rt: &mut Runtime,
    args: &[Value],
    this: Value,
    _new: bool,
) -> Result<Value, Signal> {
    let mut elements = match array_like_elements(rt, &this) {
        Some(elements) => elements,
        None => {
            return Err(Signal::Throw(
                rt.error_value("TypeError", "Array.prototype.sort requires an array"),
            ))
        }
    };
    let comparator = args.first().cloned().unwrap_or(Value::Undefined);
    sort_array_values(rt, &mut elements, comparator)?;
    write_array_like(rt, &this, elements);
    Ok(this)
}

fn array_proto_splice(
    rt: &mut Runtime,
    args: &[Value],
    this: Value,
    _new: bool,
) -> Result<Value, Signal> {
    let mut elements = match array_like_elements(rt, &this) {
        Some(elements) => elements,
        None => {
            return Err(Signal::Throw(
                rt.error_value("TypeError", "Array.prototype.splice requires an array"),
            ))
        }
    };
    let len = elements.len() as isize;
    let start = args.first().map(to_number).unwrap_or(0.0) as isize;
    let begin = if start < 0 {
        (len + start).max(0) as usize
    } else {
        start.min(len) as usize
    };
    let delete_count = match args.get(1) {
        Some(value) => {
            let n = to_number(value);
            if n.is_nan() {
                0
            } else {
                n.max(0.0) as usize
            }
        }
        None => elements.len().saturating_sub(begin),
    }
    .min(elements.len().saturating_sub(begin));
    let removed: Vec<Value> = elements.drain(begin..begin + delete_count).collect();
    for (offset, item) in args.iter().skip(2).cloned().enumerate() {
        elements.insert(begin + offset, item);
    }
    write_array_like(rt, &this, elements);
    let id = rt.alloc(ObjKind::Array(removed));
    Ok(Value::Obj(id))
}

fn promise_constructor(
    rt: &mut Runtime,
    args: &[Value],
    _this: Value,
    _new: bool,
) -> Result<Value, Signal> {
    let executor = args.first().cloned().unwrap_or(Value::Undefined);
    if !rt.is_function(&executor) {
        return Err(Signal::Throw(
            rt.error_value("TypeError", "Promise resolver is not a function"),
        ));
    }
    let promise = rt.pending_promise();
    let resolve = rt.concrete_resolve(promise, true);
    let reject = rt.concrete_resolve(promise, false);
    match rt.call_value(executor, Value::Undefined, &[resolve, reject], false) {
        Ok(_) => {}
        Err(Signal::Throw(reason)) => rt.settle_promise(promise, false, reason),
        Err(other) => return Err(other),
    }
    Ok(Value::Obj(promise))
}

fn promise_resolve(
    rt: &mut Runtime,
    args: &[Value],
    _this: Value,
    _new: bool,
) -> Result<Value, Signal> {
    let value = args.first().cloned().unwrap_or(Value::Undefined);
    if rt.is_promise(&value).is_some() {
        return Ok(value);
    }
    let id = rt.pending_promise();
    rt.settle_promise(id, true, value);
    Ok(Value::Obj(id))
}

fn promise_reject(
    rt: &mut Runtime,
    args: &[Value],
    _this: Value,
    _new: bool,
) -> Result<Value, Signal> {
    let value = args.first().cloned().unwrap_or(Value::Undefined);
    let id = rt.pending_promise();
    rt.settle_promise(id, false, value);
    Ok(Value::Obj(id))
}

fn promise_proto_then(
    rt: &mut Runtime,
    args: &[Value],
    this: Value,
    _new: bool,
) -> Result<Value, Signal> {
    let Some(id) = rt.is_promise(&this) else {
        return Err(Signal::Throw(
            rt.error_value("TypeError", "Promise.prototype.then called on non-promise"),
        ));
    };
    rt.call_promise_method(id, "then", args)
}

fn promise_proto_catch(
    rt: &mut Runtime,
    args: &[Value],
    this: Value,
    _new: bool,
) -> Result<Value, Signal> {
    let Some(id) = rt.is_promise(&this) else {
        return Err(Signal::Throw(
            rt.error_value("TypeError", "Promise.prototype.catch called on non-promise"),
        ));
    };
    rt.call_promise_method(id, "catch", args)
}

fn promise_proto_finally(
    rt: &mut Runtime,
    args: &[Value],
    this: Value,
    _new: bool,
) -> Result<Value, Signal> {
    let Some(id) = rt.is_promise(&this) else {
        return Err(Signal::Throw(
            rt.error_value("TypeError", "Promise.prototype.finally called on non-promise"),
        ));
    };
    rt.call_promise_method(id, "finally", args)
}

struct AllState {
    remaining: usize,
    results: Vec<Value>,
    done: bool,
    /// Handler object ids for this aggregate (job 00000636 (a)): each pending
    /// handler records every settled result in its `native_captures`, so the
    /// collector traces results that live only in this Rust state.
    handlers: Arc<Mutex<Vec<ObjId>>>,
}

fn push_capture_to_all(rt: &mut Runtime, handlers: &Arc<Mutex<Vec<ObjId>>>, value: &Value) {
    let ids = handlers.lock().unwrap_or_else(|p| p.into_inner()).clone();
    for id in ids {
        rt.push_native_capture(id, value);
    }
}

/// (job 00000636 (a)) A result settled before a later item's handler was
/// created was never pushed to that handler; re-push every stored result to
/// every handler once all handlers exist.
fn backfill_all_captures(rt: &mut Runtime, state: &Arc<Mutex<AllState>>) {
    let (handlers, results) = {
        let current = state.lock().unwrap_or_else(|p| p.into_inner());
        (current.handlers.clone(), current.results.clone())
    };
    for value in &results {
        push_capture_to_all(rt, &handlers, value);
    }
}

fn promise_iterable_elements(rt: &mut Runtime, value: &Value) -> Vec<Value> {
    if let Value::Str(text) = value {
        return text
            .chars()
            .map(|ch| Value::Str(ch.to_string()))
            .collect();
    }
    if let Value::Obj(id) = value {
        enum Extracted {
            Set(Vec<Value>),
            Map(Vec<(Value, Value)>),
        }
        let extracted = {
            let object = rt.heap[id.0].lock().unwrap_or_else(|p| p.into_inner());
            match &object.kind {
                ObjKind::Set(items) => Some(Extracted::Set(items.clone())),
                ObjKind::Map(entries) => Some(Extracted::Map(entries.clone())),
                _ => None,
            }
        };
        match extracted {
            Some(Extracted::Set(items)) => return items,
            Some(Extracted::Map(entries)) => {
                let mut out = Vec::with_capacity(entries.len());
                for (key, item) in entries {
                    let pair = rt.alloc(ObjKind::Array(vec![key, item]));
                    out.push(Value::Obj(pair));
                }
                return out;
            }
            None => {}
        }
    }
    array_like_elements(rt, value).unwrap_or_default()
}

fn promise_all(
    rt: &mut Runtime,
    args: &[Value],
    _this: Value,
    _new: bool,
) -> Result<Value, Signal> {
    let items = promise_iterable_elements(rt, args.first().unwrap_or(&Value::Undefined));
    let result = rt.pending_promise();
    if items.is_empty() {
        let empty = rt.alloc(ObjKind::Array(Vec::new()));
        rt.settle_promise(result, true, Value::Obj(empty));
        return Ok(Value::Obj(result));
    }
    let resolve_fn = rt.concrete_resolve(result, true);
    let reject_fn = rt.concrete_resolve(result, false);
    let count = items.len();
    let state = Arc::new(Mutex::new(AllState {
        remaining: count,
        results: vec![Value::Undefined; count],
        done: false,
        handlers: Arc::new(Mutex::new(Vec::new())),
    }));
    for (index, item) in items.into_iter().enumerate() {
        if let Some(pid) = rt.is_promise(&item) {
            let on_ok = rt.all_fulfill_handler(state.clone(), index, resolve_fn.clone());
            let state_err = state.clone();
            let reject = reject_fn.clone();
            let reject_captures = vec![reject.clone()];
            let reject_handlers = state.lock().unwrap_or_else(|p| p.into_inner()).handlers.clone();
            let on_err = rt.native_closure_rooted("allRejected", &reject_captures, move |rt, args, _this, _new| {
                let mut current = state_err.lock().unwrap_or_else(|p| p.into_inner());
                if current.done {
                    return Ok(Value::Undefined);
                }
                current.done = true;
                let reason = args.first().cloned().unwrap_or(Value::Undefined);
                drop(current);
                let _ = rt.call_value(reject.clone(), Value::Undefined, &[reason], false);
                for sibling in reject_handlers.lock().unwrap_or_else(|p| p.into_inner()).iter() {
                    rt.release_native_root(*sibling);
                }
                Ok(Value::Undefined)
            });
            if let Value::Obj(eid) = on_err {
                state.lock().unwrap_or_else(|p| p.into_inner()).handlers.lock().unwrap_or_else(|p| p.into_inner()).push(eid);
            }
            rt.attach_reaction(
                pid,
                Reaction {
                    on_fulfilled: on_ok,
                    on_rejected: on_err,
                    derived: None,
                },
            );
        } else {
            let stored = item.clone();
            {
                let mut current = state.lock().unwrap_or_else(|p| p.into_inner());
                if !current.done {
                    current.results[index] = item;
                    current.remaining = current.remaining.saturating_sub(1);
                }
            }
            let handlers = state.lock().unwrap_or_else(|p| p.into_inner()).handlers.clone();
            push_capture_to_all(rt, &handlers, &stored);
        }
    }
    backfill_all_captures(rt, &state);
    let finished = {
        let mut current = state.lock().unwrap_or_else(|p| p.into_inner());
        if current.remaining == 0 && !current.done {
            current.done = true;
            Some(std::mem::take(&mut current.results))
        } else {
            None
        }
    };
    if let Some(results) = finished {
        let array = rt.alloc(ObjKind::Array(results));
        rt.settle_promise(result, true, Value::Obj(array));
    }
    Ok(Value::Obj(result))
}

fn promise_race(
    rt: &mut Runtime,
    args: &[Value],
    _this: Value,
    _new: bool,
) -> Result<Value, Signal> {
    let items = promise_iterable_elements(rt, args.first().unwrap_or(&Value::Undefined));
    let result = rt.pending_promise();
    if items.is_empty() {
        return Ok(Value::Obj(result));
    }
    let resolve_fn = rt.concrete_resolve(result, true);
    let reject_fn = rt.concrete_resolve(result, false);
    for item in items {
        if let Some(pid) = rt.is_promise(&item) {
            rt.attach_reaction(
                pid,
                Reaction {
                    on_fulfilled: resolve_fn.clone(),
                    on_rejected: reject_fn.clone(),
                    derived: None,
                },
            );
        } else {
            rt.settle_promise(result, true, item);
            break;
        }
    }
    Ok(Value::Obj(result))
}

fn promise_all_settled(
    rt: &mut Runtime,
    args: &[Value],
    _this: Value,
    _new: bool,
) -> Result<Value, Signal> {
    let items = promise_iterable_elements(rt, args.first().unwrap_or(&Value::Undefined));
    let result = rt.pending_promise();
    if items.is_empty() {
        let empty = rt.alloc(ObjKind::Array(Vec::new()));
        rt.settle_promise(result, true, Value::Obj(empty));
        return Ok(Value::Obj(result));
    }
    let resolve_fn = rt.concrete_resolve(result, true);
    let count = items.len();
    let state = Arc::new(Mutex::new(AllState {
        remaining: count,
        results: vec![Value::Undefined; count],
        done: false,
        handlers: Arc::new(Mutex::new(Vec::new())),
    }));
    for (index, item) in items.into_iter().enumerate() {
        if let Some(pid) = rt.is_promise(&item) {
            let on_ok = rt.all_settle_handler(state.clone(), index, true, resolve_fn.clone());
            let on_err = rt.all_settle_handler(state.clone(), index, false, resolve_fn.clone());
            rt.attach_reaction(
                pid,
                Reaction {
                    on_fulfilled: on_ok,
                    on_rejected: on_err,
                    derived: None,
                },
            );
        } else {
            let entry = rt.alloc(ObjKind::Object);
            rt.set_prop(entry, "status", Value::Str("fulfilled".to_string()));
            rt.set_prop(entry, "value", item.clone());
            {
                let mut current = state.lock().unwrap_or_else(|p| p.into_inner());
                if !current.done {
                    current.results[index] = Value::Obj(entry);
                    current.remaining = current.remaining.saturating_sub(1);
                }
            }
            let handlers = state.lock().unwrap_or_else(|p| p.into_inner()).handlers.clone();
            push_capture_to_all(rt, &handlers, &Value::Obj(entry));
            push_capture_to_all(rt, &handlers, &item);
        }
    }
    backfill_all_captures(rt, &state);
    let finished = {
        let mut current = state.lock().unwrap_or_else(|p| p.into_inner());
        if current.remaining == 0 && !current.done {
            current.done = true;
            Some(std::mem::take(&mut current.results))
        } else {
            None
        }
    };
    if let Some(results) = finished {
        let array = rt.alloc(ObjKind::Array(results));
        rt.settle_promise(result, true, Value::Obj(array));
    }
    Ok(Value::Obj(result))
}

fn console_method(
    level: ConsoleLevel,
) -> impl Fn(&mut Runtime, &[Value], Value, bool) -> Result<Value, Signal> + 'static {
    move |rt, args, _this, _new| console_write(rt, args, level)
}

fn console_write(
    rt: &mut Runtime,
    args: &[Value],
    level: ConsoleLevel,
) -> Result<Value, Signal> {
    let line = args.iter().map(to_string_value).collect::<Vec<_>>().join(" ");
    rt.push_console_line(level, line);
    Ok(Value::Undefined)
}

/// Input cap for one pending console statement (A4.10.3).
const CONSOLE_MAX_INPUT_BYTES: usize = 64 * 1024;

fn console_eval_host(
    rt: &mut Runtime,
    args: &[Value],
    _this: Value,
    _new: bool,
) -> Result<Value, Signal> {
    if !rt.console_admitted {
        return Ok(Value::Str(console_result_json(
            false,
            false,
            None,
            &[],
            0,
            Some((
                "SecurityError",
                "the JS console is not admitted for this page",
                None,
                None,
            )),
        )));
    }
    let line = args.first().map(to_string_value).unwrap_or_default();
    Ok(Value::Str(rt.console_eval_line(&line)))
}

fn console_reset_host(
    rt: &mut Runtime,
    _args: &[Value],
    _this: Value,
    _new: bool,
) -> Result<Value, Signal> {
    rt.console_buffer.clear();
    Ok(Value::Undefined)
}

fn console_json_quote(text: &str) -> String {
    let mut out = String::with_capacity(text.len() + 2);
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
    out
}

fn console_result_json(
    ok: bool,
    incomplete: bool,
    value: Option<&str>,
    console: &[ConsoleLine],
    dropped: usize,
    error: Option<(&str, &str, Option<usize>, Option<usize>)>,
) -> String {
    let mut out = String::from("{");
    out.push_str(&format!("\"ok\":{ok},\"incomplete\":{incomplete},\"value\":"));
    match value {
        Some(value) => out.push_str(&console_json_quote(value)),
        None => out.push_str("null"),
    }
    out.push_str(",\"console\":[");
    for (index, line) in console.iter().enumerate() {
        if index > 0 {
            out.push(',');
        }
        out.push_str(&format!(
            "{{\"level\":{},\"text\":{}}}",
            console_json_quote(line.level.as_str()),
            console_json_quote(&line.text)
        ));
    }
    out.push_str(&format!("],\"dropped\":{dropped},\"error\":"));
    match error {
        Some((name, message, line, column)) => {
            out.push_str(&format!(
                "{{\"name\":{},\"message\":{},\"line\":{},\"column\":{}}}",
                console_json_quote(name),
                console_json_quote(message),
                line.map(|value| value.to_string())
                    .unwrap_or_else(|| "null".to_string()),
                column
                    .map(|value| value.to_string())
                    .unwrap_or_else(|| "null".to_string())
            ));
        }
        None => out.push_str("null"),
    }
    out.push('}');
    out
}

struct InspectState {
    seen: HashSet<usize>,
    max_depth: usize,
    max_items: usize,
    max_chars: usize,
    truncated: bool,
}

fn inspect_append(state: &mut InspectState, out: &mut String, text: &str) {
    if state.truncated || text.is_empty() {
        return;
    }
    if out.len() + text.len() <= state.max_chars {
        out.push_str(text);
        return;
    }
    let remaining = state.max_chars.saturating_sub(out.len());
    let mut end = remaining.min(text.len());
    while end > 0 && !text.is_char_boundary(end) {
        end -= 1;
    }
    out.push_str(&text[..end]);
    state.truncated = true;
}

fn truncate_text(text: &str, max_bytes: usize) -> String {
    if text.len() <= max_bytes {
        return text.to_string();
    }
    let budget = max_bytes.saturating_sub(3);
    let mut end = budget.min(text.len());
    while end > 0 && !text.is_char_boundary(end) {
        end -= 1;
    }
    let mut out = text[..end].to_string();
    if out.len() + 3 <= max_bytes {
        out.push('…');
    }
    out
}

fn quote_string(text: &str) -> String {
    let mut out = String::with_capacity(text.len() + 2);
    out.push('"');
    for ch in text.chars() {
        match ch {
            '"' => out.push_str("\\\""),
            '\\' => out.push_str("\\\\"),
            '\n' => out.push_str("\\n"),
            '\r' => out.push_str("\\r"),
            '\t' => out.push_str("\\t"),
            ch if (ch as u32) < 0x20 => out.push_str(&format!("\\u{:04x}", ch as u32)),
            ch => out.push(ch),
        }
    }
    out.push('"');
    out
}

fn property_label(key: &str) -> String {
    let mut chars = key.chars();
    let valid = match chars.next() {
        Some(ch) if ch.is_ascii_alphabetic() || ch == '_' || ch == '$' => {
            chars.all(|c| c.is_ascii_alphanumeric() || c == '_' || c == '$')
        }
        _ => false,
    };
    if valid {
        key.to_string()
    } else {
        quote_string(key)
    }
}

// ----- value helpers ----------------------------------------------------

fn value_heap_bytes(value: &Value) -> usize {
    match value {
        Value::Str(text) => text.len(),
        _ => 0,
    }
}

fn object_has_own_property(
    rt: &mut Runtime,
    args: &[Value],
    this: Value,
    _new: bool,
) -> Result<Value, Signal> {
    let key = args.first().map(to_property_key).unwrap_or_default();
    let found = match this {
        Value::Obj(id) => rt.has_own_property(id, &key),
        Value::Str(text) => {
            key == "length"
                || key
                    .parse::<usize>()
                    .map(|index| index < text.chars().count())
                    .unwrap_or(false)
        }
        _ => false,
    };
    Ok(Value::Bool(found))
}

fn object_has_own(
    rt: &mut Runtime,
    args: &[Value],
    _this: Value,
    _new: bool,
) -> Result<Value, Signal> {
    let object = args.first().cloned().unwrap_or(Value::Undefined);
    let key = args.get(1).map(to_property_key).unwrap_or_default();
    let found = match object {
        Value::Null | Value::Undefined => {
            return Err(Signal::Throw(rt.error_value(
                "TypeError",
                "Object.hasOwn called on null or undefined",
            )));
        }
        Value::Obj(id) => rt.has_own_property(id, &key),
        Value::Str(text) => {
            key == "length"
                || key
                    .parse::<usize>()
                    .map(|index| index < text.chars().count())
                    .unwrap_or(false)
        }
        _ => false,
    };
    Ok(Value::Bool(found))
}

fn object_is_prototype_of(
    rt: &mut Runtime,
    args: &[Value],
    this: Value,
    _new: bool,
) -> Result<Value, Signal> {
    let proto = match this {
        Value::Obj(id) => id,
        _ => return Ok(Value::Bool(false)),
    };
    let mut current = match args.first() {
        Some(Value::Obj(id)) => rt.heap[id.0].lock().unwrap_or_else(|p| p.into_inner()).prototype,
        _ => None,
    };
    while let Some(id) = current {
        if id == proto {
            return Ok(Value::Bool(true));
        }
        current = rt.heap[id.0].lock().unwrap_or_else(|p| p.into_inner()).prototype;
    }
    Ok(Value::Bool(false))
}

fn object_property_is_enumerable(
    rt: &mut Runtime,
    args: &[Value],
    this: Value,
    _new: bool,
) -> Result<Value, Signal> {
    let key = args.first().map(to_property_key).unwrap_or_default();
    let Value::Obj(id) = this else {
        return Ok(Value::Bool(false));
    };
    let enumerable = {
        let object = rt.heap[id.0].lock().unwrap_or_else(|p| p.into_inner());
        if object.props.contains_key(&key) || object.accessors.contains_key(&key) {
            true
        } else if let ObjKind::Array(elements) = &object.kind {
            key.parse::<usize>()
                .map(|index| index < elements.len())
                .unwrap_or(false)
        } else {
            false
        }
    };
    Ok(Value::Bool(enumerable))
}

fn object_proto_to_string(
    rt: &mut Runtime,
    _args: &[Value],
    this: Value,
    _new: bool,
) -> Result<Value, Signal> {
    let tag = match this {
        Value::Undefined => "Undefined",
        Value::Null => "Null",
        Value::Bool(_) => "Boolean",
        Value::Num(_) => "Number",
        Value::BigInt(_) => "BigInt",
        Value::Symbol(_, _) => "Symbol",
        Value::Str(_) => "String",
        Value::Obj(id) => match rt.heap[id.0].lock().unwrap_or_else(|p| p.into_inner()).kind {
            ObjKind::Array(_) => "Array",
            ObjKind::Function { .. } => "Function",
            ObjKind::Error => "Error",
            ObjKind::Promise(_) => "Promise",
            ObjKind::RegExp(_) => "RegExp",
            ObjKind::Map(_) => "Map",
            ObjKind::Set(_) => "Set",
            ObjKind::WeakMap(_) => "WeakMap",
            ObjKind::WeakSet(_) => "WeakSet",
            ObjKind::Date(_) => "Date",
            // The global object is the window: `[object Window]` keeps
            // jQuery.isPlainObject(window) false (jQuery UI's widget options
            // carry `position.of = window`; deep-extending it recursed through
            // window.window forever — job 00000483).
            ObjKind::Global => "Window",
            _ => "Object",
        },
    };
    Ok(Value::Str(format!("[object {tag}]")))
}

fn object_proto_value_of(
    _rt: &mut Runtime,
    _args: &[Value],
    this: Value,
    _new: bool,
) -> Result<Value, Signal> {
    Ok(this)
}

fn object_values(
    rt: &mut Runtime,
    args: &[Value],
    _this: Value,
    _new: bool,
) -> Result<Value, Signal> {
    let id = match args.first() {
        Some(Value::Obj(id)) => *id,
        _ => {
            return Err(Signal::Throw(
                rt.error_value("TypeError", "Object.values called on non-object"),
            ))
        }
    };
    let keys = object_key_list(rt, id, false);
    let mut values = Vec::with_capacity(keys.len());
    for key in keys {
        values.push(rt.read_member(Value::Obj(id), &key)?);
    }
    let array = rt.alloc(ObjKind::Array(values));
    Ok(Value::Obj(array))
}

fn object_entries(
    rt: &mut Runtime,
    args: &[Value],
    _this: Value,
    _new: bool,
) -> Result<Value, Signal> {
    let id = match args.first() {
        Some(Value::Obj(id)) => *id,
        _ => {
            return Err(Signal::Throw(
                rt.error_value("TypeError", "Object.entries called on non-object"),
            ))
        }
    };
    let keys = object_key_list(rt, id, false);
    let mut entries = Vec::with_capacity(keys.len());
    for key in keys {
        let value = rt.read_member(Value::Obj(id), &key)?;
        let pair = rt.alloc(ObjKind::Array(vec![Value::Str(key), value]));
        entries.push(Value::Obj(pair));
    }
    let array = rt.alloc(ObjKind::Array(entries));
    Ok(Value::Obj(array))
}

fn object_from_entries(
    rt: &mut Runtime,
    args: &[Value],
    _this: Value,
    _new: bool,
) -> Result<Value, Signal> {
    let target = rt.alloc(ObjKind::Object);
    if let Some(iterable) = args.first() {
        let items = match iterable {
            Value::Obj(id) => match &rt.heap[id.0].lock().unwrap_or_else(|p| p.into_inner()).kind {
                ObjKind::Array(elements) => elements.clone(),
                ObjKind::Set(items) => items.clone(),
                _ => Vec::new(),
            },
            _ => Vec::new(),
        };
        for item in items {
            if let Some(pair) = array_like_elements(rt, &item) {
                if pair.len() >= 2 {
                    rt.write_member(
                        Value::Obj(target),
                        &to_property_key(&pair[0]),
                        pair[1].clone(),
                    )?;
                }
            }
        }
    }
    Ok(Value::Obj(target))
}

fn object_group_by(
    rt: &mut Runtime,
    args: &[Value],
    _this: Value,
    _new: bool,
) -> Result<Value, Signal> {
    let items = args.first().cloned().unwrap_or(Value::Undefined);
    let callback = args.get(1).cloned().unwrap_or(Value::Undefined);
    if !rt.is_function(&callback) {
        return Err(Signal::Throw(rt.error_value(
            "TypeError",
            "Object.groupBy callback is not a function",
        )));
    }
    let elements = array_like_elements(rt, &items).unwrap_or_default();
    let target = rt.alloc(ObjKind::Object);
    let mut groups: std::collections::BTreeMap<String, Vec<Value>> =
        std::collections::BTreeMap::new();
    for (index, item) in elements.iter().enumerate() {
        let key_value = rt.call_value(
            callback.clone(),
            Value::Undefined,
            &[item.clone(), Value::Num(index as f64)],
            false,
        )?;
        let key = to_property_key(&key_value);
        groups.entry(key).or_default().push(item.clone());
    }
    for (key, values) in groups {
        let array_id = rt.alloc(ObjKind::Array(values));
        rt.write_member(Value::Obj(target), &key, Value::Obj(array_id))?;
    }
    Ok(Value::Obj(target))
}

fn object_is(
    _rt: &mut Runtime,
    args: &[Value],
    _this: Value,
    _new: bool,
) -> Result<Value, Signal> {
    let left = args.first().cloned().unwrap_or(Value::Undefined);
    let right = args.get(1).cloned().unwrap_or(Value::Undefined);
    let same = match (&left, &right) {
        (Value::Num(a), Value::Num(b)) => {
            if a.is_nan() && b.is_nan() {
                true
            } else if *a == 0.0 && *b == 0.0 {
                a.is_sign_positive() == b.is_sign_positive()
            } else {
                a == b
            }
        }
        _ => strict_eq(&left, &right),
    };
    Ok(Value::Bool(same))
}

fn object_get_prototype_of(
    rt: &mut Runtime,
    args: &[Value],
    _this: Value,
    _new: bool,
) -> Result<Value, Signal> {
    let proto = match args.first() {
        Some(Value::Obj(id)) => rt.heap[id.0].lock().unwrap_or_else(|p| p.into_inner()).prototype,
        _ => None,
    };
    Ok(proto.map(Value::Obj).unwrap_or(Value::Null))
}

fn object_set_prototype_of(
    rt: &mut Runtime,
    args: &[Value],
    _this: Value,
    _new: bool,
) -> Result<Value, Signal> {
    let Some(Value::Obj(id)) = args.first().cloned() else {
        return Err(Signal::Throw(
            rt.error_value("TypeError", "Object.setPrototypeOf target must be an object"),
        ));
    };
    let proto = match args.get(1) {
        Some(Value::Obj(pid)) => Some(*pid),
        Some(Value::Null) | None => None,
        _ => {
            return Err(Signal::Throw(rt.error_value(
                "TypeError",
                "Object.setPrototypeOf prototype must be an object or null",
            )))
        }
    };
    rt.heap[id.0].lock().unwrap_or_else(|p| p.into_inner()).prototype = proto;
    Ok(Value::Obj(id))
}

fn array_from(
    rt: &mut Runtime,
    args: &[Value],
    _this: Value,
    _new: bool,
) -> Result<Value, Signal> {
    let source = args.first().cloned().unwrap_or(Value::Undefined);
    let items: Vec<Value> = match &source {
        Value::Str(text) => text.chars().map(|ch| Value::Str(ch.to_string())).collect(),
        Value::Obj(id) => {
            let snapshot: Option<(Vec<Value>, Vec<(Value, Value)>)> = {
                let object = rt.heap[id.0].lock().unwrap_or_else(|p| p.into_inner());
                match &object.kind {
                    ObjKind::Array(elements) => Some((elements.clone(), Vec::new())),
                    ObjKind::Set(items) => Some((items.clone(), Vec::new())),
                    ObjKind::Map(entries) => Some((Vec::new(), entries.clone())),
                    _ => None,
                }
            };
            if let Some((mut items, entries)) = snapshot {
                for (key, value) in entries {
                    let pair = rt.alloc(ObjKind::Array(vec![key, value]));
                    items.push(Value::Obj(pair));
                }
                items
            } else {
                let length = rt
                    .read_member(source.clone(), "length")
                    .ok()
                    .map(|value| to_number(&value))
                    .unwrap_or(0.0);
                if !length.is_finite() || length < 0.0 {
                    Vec::new()
                } else {
                    let count = (length as usize).min(100_000);
                    let mut out = Vec::with_capacity(count);
                    for index in 0..count {
                        out.push(
                            rt.read_member(source.clone(), &index.to_string())
                                .unwrap_or(Value::Undefined),
                        );
                    }
                    out
                }
            }
        }
        _ => {
            return Err(Signal::Throw(
                rt.error_value("TypeError", "Array.from source is not iterable"),
            ))
        }
    };
    let mapper = args.get(1).cloned().unwrap_or(Value::Undefined);
    let this_arg = args.get(2).cloned().unwrap_or(Value::Undefined);
    let mut result = Vec::with_capacity(items.len());
    if !matches!(mapper, Value::Undefined) && !rt.is_function(&mapper) {
        return Err(Signal::Throw(
            rt.error_value("TypeError", "Array.from mapper is not a function"),
        ));
    }
    for (index, item) in items.into_iter().enumerate() {
        if rt.is_function(&mapper) {
            let mapped = rt.call_value(
                mapper.clone(),
                this_arg.clone(),
                &[item, Value::Num(index as f64)],
                false,
            )?;
            result.push(mapped);
        } else {
            result.push(item);
        }
    }
    let array = rt.alloc(ObjKind::Array(result));
    Ok(Value::Obj(array))
}

fn array_of(
    rt: &mut Runtime,
    args: &[Value],
    _this: Value,
    _new: bool,
) -> Result<Value, Signal> {
    let array = rt.alloc(ObjKind::Array(args.to_vec()));
    Ok(Value::Obj(array))
}

fn system_now_ms() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|duration| duration.as_millis() as u64)
        .unwrap_or(0)
}

fn days_from_civil(year: i64, month: u32, day: u32) -> i64 {
    let year = if month <= 2 { year - 1 } else { year };
    let era = if year >= 0 { year } else { year - 399 } / 400;
    let yoe = year - era * 400;
    let mp = if month > 2 { month - 3 } else { month + 9 } as i64;
    let doy = (153 * mp + 2) / 5 + day as i64 - 1;
    let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy;
    era * 146_097 + doe - 719_468
}

fn civil_from_days(days: i64) -> (i64, u32, u32) {
    let z = days + 719_468;
    let era = if z >= 0 { z } else { z - 146_096 } / 146_097;
    let doe = z - era * 146_097;
    let yoe = (doe - doe / 1460 + doe / 36_524 - doe / 146_096) / 365;
    let year = yoe + era * 400;
    let doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
    let mp = (5 * doy + 2) / 153;
    let day = doy - (153 * mp + 2) / 5 + 1;
    let month = if mp < 10 { mp + 3 } else { mp - 9 };
    let year = if month <= 2 { year + 1 } else { year };
    (year, month as u32, day as u32)
}

fn iso_from_ms(ms: i64) -> String {
    let days = ms.div_euclid(86_400_000);
    let rem = ms.rem_euclid(86_400_000);
    let (year, month, day) = civil_from_days(days);
    let hour = rem / 3_600_000;
    let minute = (rem % 3_600_000) / 60_000;
    let second = (rem % 60_000) / 1000;
    let milli = rem % 1000;
    format!(
        "{:04}-{:02}-{:02}T{:02}:{:02}:{:02}.{:03}Z",
        year, month, day, hour, minute, second, milli
    )
}

fn parse_date_string(text: &str) -> Option<i64> {
    let trimmed = text.trim();
    let body = trimmed.strip_suffix('Z').unwrap_or(trimmed);
    let (date_part, time_part) = match body.find(['T', ' ']) {
        Some(index) => (&body[..index], Some(&body[index + 1..])),
        None => (body, None),
    };
    let mut date_fields = date_part.split('-');
    let year: i64 = date_fields.next()?.parse().ok()?;
    let month: u32 = date_fields.next()?.parse().ok()?;
    let day: u32 = date_fields.next()?.parse().ok()?;
    let mut hour = 0i64;
    let mut minute = 0i64;
    let mut second = 0i64;
    let mut milli = 0i64;
    if let Some(time) = time_part {
        let mut time_fields = time.split(':');
        hour = time_fields.next()?.parse().ok()?;
        minute = time_fields.next().map(|v| v.parse().ok()).unwrap_or(Some(0))?;
        if let Some(seconds) = time_fields.next() {
            if let Some((whole, frac)) = seconds.split_once('.') {
                second = whole.parse().ok()?;
                let mut frac_digits = frac.chars().take(3).collect::<String>();
                while frac_digits.len() < 3 {
                    frac_digits.push('0');
                }
                milli = frac_digits.parse().ok()?;
            } else {
                second = seconds.parse().ok()?;
            }
        }
    }
    let days = days_from_civil(year, month, day);
    Some(days * 86_400_000 + hour * 3_600_000 + minute * 60_000 + second * 1000 + milli)
}

fn date_constructor(
    rt: &mut Runtime,
    args: &[Value],
    _this: Value,
    _new: bool,
) -> Result<Value, Signal> {
    let ms = match args.first() {
        None => rt.clock_now_ms() as i64,
        Some(Value::Num(value)) => {
            if value.is_finite() {
                *value as i64
            } else {
                0
            }
        }
        Some(Value::Str(text)) => parse_date_string(text).unwrap_or(0),
        Some(Value::Obj(id)) => match &rt.heap[id.0].lock().unwrap_or_else(|p| p.into_inner()).kind {
            ObjKind::Date(existing) => *existing,
            _ => 0,
        },
        _ => 0,
    };
    let id = rt.alloc(ObjKind::Date(ms));
    Ok(Value::Obj(id))
}

fn date_now(
    rt: &mut Runtime,
    _args: &[Value],
    _this: Value,
    _new: bool,
) -> Result<Value, Signal> {
    Ok(Value::Num(rt.clock_now_ms() as f64))
}

fn date_parse(
    _rt: &mut Runtime,
    args: &[Value],
    _this: Value,
    _new: bool,
) -> Result<Value, Signal> {
    let text = args.first().map(to_string_value).unwrap_or_default();
    Ok(Value::Num(match parse_date_string(&text) {
        Some(ms) => ms as f64,
        None => f64::NAN,
    }))
}

fn date_utc(
    _rt: &mut Runtime,
    args: &[Value],
    _this: Value,
    _new: bool,
) -> Result<Value, Signal> {
    if args.is_empty() {
        return Ok(Value::Num(f64::NAN));
    }
    let numbers: Vec<f64> = args.iter().map(to_number).collect();
    if numbers.iter().any(|value| value.is_nan()) {
        return Ok(Value::Num(f64::NAN));
    }
    let mut year = numbers[0] as i64;
    if (0..=99).contains(&year) {
        year += 1900;
    }
    let month_total = year * 12 + numbers.get(1).copied().unwrap_or(0.0) as i64;
    let year = month_total.div_euclid(12);
    let month = month_total.rem_euclid(12) as u32 + 1;
    let day = numbers.get(2).copied().unwrap_or(1.0) as u32;
    let hour = numbers.get(3).copied().unwrap_or(0.0) as i64;
    let minute = numbers.get(4).copied().unwrap_or(0.0) as i64;
    let second = numbers.get(5).copied().unwrap_or(0.0) as i64;
    let milli = numbers.get(6).copied().unwrap_or(0.0) as i64;
    let ms = days_from_civil(year, month, day) * 86_400_000
        + hour * 3_600_000
        + minute * 60_000
        + second * 1000
        + milli;
    Ok(Value::Num(ms as f64))
}

fn date_get_time(
    rt: &mut Runtime,
    _args: &[Value],
    this: Value,
    _new: bool,
) -> Result<Value, Signal> {
    if let Value::Obj(id) = this {
        if let ObjKind::Date(ms) = &rt.heap[id.0].lock().unwrap_or_else(|p| p.into_inner()).kind {
            return Ok(Value::Num(*ms as f64));
        }
    }
    Ok(Value::Num(f64::NAN))
}

fn date_to_iso_string(
    rt: &mut Runtime,
    _args: &[Value],
    this: Value,
    _new: bool,
) -> Result<Value, Signal> {
    if let Value::Obj(id) = this {
        let ms = match &rt.heap[id.0].lock().unwrap_or_else(|p| p.into_inner()).kind {
            ObjKind::Date(ms) => Some(*ms),
            _ => None,
        };
        if let Some(ms) = ms {
            return Ok(Value::Str(iso_from_ms(ms)));
        }
    }
    Err(Signal::Throw(
        rt.error_value("TypeError", "Date method called on a non-Date"),
    ))
}

fn object_define_property(
    rt: &mut Runtime,
    args: &[Value],
    _this: Value,
    _new: bool,
) -> Result<Value, Signal> {
    let obj = args.first().cloned().unwrap_or(Value::Undefined);
    let key = args.get(1).map(to_property_key).unwrap_or_default();
    let desc = args.get(2).cloned().unwrap_or(Value::Undefined);
    let oid = match obj {
        Value::Obj(id) => id,
        _ => {
            return Err(Signal::Throw(
                rt.error_value("TypeError", "Object.defineProperty called on non-object"),
            ))
        }
    };
    let did = match desc {
        Value::Obj(id) => Some(id),
        _ => None,
    };
    let value = did.map(|d| rt.get_prop(d, "value")).unwrap_or(Value::Undefined);
    let get = did.and_then(|d| match rt.get_prop(d, "get") {
        Value::Obj(g) => Some(g),
        _ => None,
    });
    let set = did.and_then(|d| match rt.get_prop(d, "set") {
        Value::Obj(s) => Some(s),
        _ => None,
    });
    let has_value = did
        .map(|d| !matches!(rt.get_prop(d, "value"), Value::Undefined))
        .unwrap_or(false);

    if get.is_some() || set.is_some() {
        let mut object = rt.heap[oid.0].lock().unwrap_or_else(|p| p.into_inner());
        object.accessors.insert(key.clone(), Accessor { get, set });
    }
    if has_value {
        rt.set_prop(oid, &key, value);
    }
    Ok(Value::Obj(oid))
}

fn object_define_properties(
    rt: &mut Runtime,
    args: &[Value],
    _this: Value,
    _new: bool,
) -> Result<Value, Signal> {
    let obj = args.first().cloned().unwrap_or(Value::Undefined);
    let oid = match obj {
        Value::Obj(id) => id,
        other => return Ok(other),
    };
    if let Some(Value::Obj(mid)) = args.get(1).cloned() {
        let pairs: Vec<(String, Value)> = {
            let map = rt.heap[mid.0].lock().unwrap_or_else(|p| p.into_inner());
            map.props.iter().map(|(k, v)| (k.clone(), v.clone())).collect()
        };
        for (key, descriptor) in pairs {
            object_define_property(
                rt,
                &[Value::Obj(oid), Value::Str(key), descriptor],
                Value::Undefined,
                false,
            )?;
        }
    }
    Ok(Value::Obj(oid))
}

fn object_create(
    rt: &mut Runtime,
    args: &[Value],
    _this: Value,
    _new: bool,
) -> Result<Value, Signal> {
    let proto = args.first().cloned().unwrap_or(Value::Null);
    let id = rt.alloc(ObjKind::Object);
    if let Value::Obj(pid) = proto {
        rt.heap[id.0].lock().unwrap_or_else(|p| p.into_inner()).prototype = Some(pid);
    }
    Ok(Value::Obj(id))
}

fn object_key_list(rt: &Runtime, id: ObjId, names: bool) -> Vec<String> {
    let mut keys: Vec<String> = Vec::new();
    let object = rt.heap[id.0].lock().unwrap_or_else(|p| p.into_inner());
    match &object.kind {
        ObjKind::Array(elements) => {
            for index in 0..elements.len() {
                keys.push(index.to_string());
            }
            if names {
                keys.push("length".to_string());
            }
        }
        _ => {}
    }
    for key in object.props.keys() {
        keys.push(key.clone());
    }
    for key in object.accessors.keys() {
        keys.push(key.clone());
    }
    keys.sort();
    keys.dedup();
    keys
}

fn object_keys(
    rt: &mut Runtime,
    args: &[Value],
    _this: Value,
    _new: bool,
) -> Result<Value, Signal> {
    let id = match args.first() {
        Some(Value::Obj(id)) => *id,
        _ => {
            return Err(Signal::Throw(
                rt.error_value("TypeError", "Object.keys called on non-object"),
            ))
        }
    };
    let keys = object_key_list(rt, id, false);
    let array = rt.alloc(ObjKind::Array(keys.into_iter().map(Value::Str).collect()));
    Ok(Value::Obj(array))
}

fn object_assign(
    rt: &mut Runtime,
    args: &[Value],
    _this: Value,
    _new: bool,
) -> Result<Value, Signal> {
    let target = match args.first() {
        Some(Value::Obj(id)) => *id,
        _ => {
            return Err(Signal::Throw(
                rt.error_value("TypeError", "Object.assign target must be an object"),
            ))
        }
    };
    for source in args.iter().skip(1) {
        let Value::Obj(source_id) = source else {
            continue;
        };
        let keys = object_key_list(rt, *source_id, false);
        for key in keys {
            let value = rt.read_member(Value::Obj(*source_id), &key)?;
            rt.write_member(Value::Obj(target), &key, value)?;
        }
    }
    Ok(Value::Obj(target))
}

fn object_get_own_names(
    rt: &mut Runtime,
    args: &[Value],
    _this: Value,
    _new: bool,
) -> Result<Value, Signal> {
    let id = match args.first() {
        Some(Value::Obj(id)) => *id,
        _ => {
            return Err(Signal::Throw(
                rt.error_value("TypeError", "Object.getOwnPropertyNames called on non-object"),
            ))
        }
    };
    let names = object_key_list(rt, id, true);
    let array = rt.alloc(ObjKind::Array(names.into_iter().map(Value::Str).collect()));
    Ok(Value::Obj(array))
}

fn object_get_own_descriptor(
    rt: &mut Runtime,
    args: &[Value],
    _this: Value,
    _new: bool,
) -> Result<Value, Signal> {
    let obj = args.first().cloned().unwrap_or(Value::Undefined);
    let key = args.get(1).map(to_property_key).unwrap_or_default();
    let oid = match obj {
        Value::Obj(id) => id,
        _ => return Ok(Value::Undefined),
    };
    let (data, accessor) = {
        let object = rt.heap[oid.0].lock().unwrap_or_else(|p| p.into_inner());
        (
            object.props.get(&key).cloned(),
            object.accessors.get(&key).cloned(),
        )
    };
    if data.is_none() && accessor.is_none() {
        return Ok(Value::Undefined);
    }
    let desc = rt.alloc(ObjKind::Object);
    rt.set_prop(desc, "configurable", Value::Bool(true));
    rt.set_prop(desc, "enumerable", Value::Bool(true));
    if let Some(acc) = accessor {
        rt.set_prop(
            desc,
            "get",
            acc.get.map(Value::Obj).unwrap_or(Value::Undefined),
        );
        rt.set_prop(
            desc,
            "set",
            acc.set.map(Value::Obj).unwrap_or(Value::Undefined),
        );
    } else if let Some(value) = data {
        rt.set_prop(desc, "value", value);
        rt.set_prop(desc, "writable", Value::Bool(true));
    }
    Ok(Value::Obj(desc))
}

fn object_freeze(
    rt: &mut Runtime,
    args: &[Value],
    _this: Value,
    _new: bool,
) -> Result<Value, Signal> {
    if let Some(Value::Obj(id)) = args.first() {
        let mut object = rt.heap[id.0].lock().unwrap_or_else(|p| p.into_inner());
        object.frozen = true;
        object.sealed = true;
    }
    Ok(args.first().cloned().unwrap_or(Value::Undefined))
}

fn object_is_frozen(
    rt: &mut Runtime,
    args: &[Value],
    _this: Value,
    _new: bool,
) -> Result<Value, Signal> {
    let frozen = match args.first() {
        Some(Value::Obj(id)) => rt.heap[id.0].lock().unwrap_or_else(|p| p.into_inner()).frozen,
        Some(_) => true,
        None => true,
    };
    Ok(Value::Bool(frozen))
}

fn object_seal(
    rt: &mut Runtime,
    args: &[Value],
    _this: Value,
    _new: bool,
) -> Result<Value, Signal> {
    if let Some(Value::Obj(id)) = args.first() {
        rt.heap[id.0].lock().unwrap_or_else(|p| p.into_inner()).sealed = true;
    }
    Ok(args.first().cloned().unwrap_or(Value::Undefined))
}

fn object_is_sealed(
    rt: &mut Runtime,
    args: &[Value],
    _this: Value,
    _new: bool,
) -> Result<Value, Signal> {
    let sealed = match args.first() {
        Some(Value::Obj(id)) => {
            let object = rt.heap[id.0].lock().unwrap_or_else(|p| p.into_inner());
            object.sealed || object.frozen
        }
        Some(_) => true,
        None => true,
    };
    Ok(Value::Bool(sealed))
}

fn object_prevent_extensions(
    rt: &mut Runtime,
    args: &[Value],
    _this: Value,
    _new: bool,
) -> Result<Value, Signal> {
    if let Some(Value::Obj(id)) = args.first() {
        rt.heap[id.0].lock().unwrap_or_else(|p| p.into_inner()).sealed = true;
    }
    Ok(args.first().cloned().unwrap_or(Value::Undefined))
}

fn object_is_extensible(
    rt: &mut Runtime,
    args: &[Value],
    _this: Value,
    _new: bool,
) -> Result<Value, Signal> {
    let extensible = match args.first() {
        Some(Value::Obj(id)) => {
            let object = rt.heap[id.0].lock().unwrap_or_else(|p| p.into_inner());
            !object.sealed && !object.frozen
        }
        _ => false,
    };
    Ok(Value::Bool(extensible))
}

fn json_parse(
    rt: &mut Runtime,
    args: &[Value],
    _this: Value,
    _new: bool,
) -> Result<Value, Signal> {
    let text = args.first().map(to_string_value).unwrap_or_default();
    let tokens = match tokenize(&text) {
        Ok(tokens) => tokens,
        Err(error) => {
            return Err(Signal::Throw(rt.error_value("SyntaxError", &error.message)))
        }
    };
    let mut pos = 0;
    match json_value(rt, &tokens, &mut pos) {
        Ok(value) => Ok(value),
        Err(message) => Err(Signal::Throw(rt.error_value("SyntaxError", &message))),
    }
}

fn json_expect(tokens: &[Tok], pos: &mut usize, wanted: &str) -> Result<(), String> {
    match tokens.get(*pos).cloned() {
        Some(Tok::Punct(p)) if p == wanted => {
            *pos += 1;
            Ok(())
        }
        other => Err(format!("expected {wanted}, got {other:?}")),
    }
}

fn json_value(rt: &mut Runtime, tokens: &[Tok], pos: &mut usize) -> Result<Value, String> {
    let token = tokens.get(*pos).cloned().ok_or("unexpected end of JSON")?;
    *pos += 1;
    match token {
        // `tokenize` yields `-` as a separate Punct before a numeric literal,
        // so a negative number arrives as Punct("-") + Num(n).
        Tok::Punct(p) if p == "-" => match tokens.get(*pos).cloned() {
            Some(Tok::Num(n)) => {
                *pos += 1;
                Ok(Value::Num(-n))
            }
            other => Err(format!("unexpected JSON token {other:?}")),
        },
        Tok::Num(n) => Ok(Value::Num(n)),
        Tok::Str(s) => Ok(Value::Str(s)),
        Tok::Kw(Kw::True) => Ok(Value::Bool(true)),
        Tok::Kw(Kw::False) => Ok(Value::Bool(false)),
        Tok::Kw(Kw::Null) => Ok(Value::Null),
        Tok::Punct(p) if p == "{" => {
            let id = rt.alloc(ObjKind::Object);
            if matches!(tokens.get(*pos), Some(Tok::Punct(c)) if c == "}") {
                *pos += 1;
                return Ok(Value::Obj(id));
            }
            loop {
                let key_token = tokens.get(*pos).cloned().ok_or("expected object key")?;
                *pos += 1;
                let key = match key_token {
                    Tok::Str(s) => s,
                    other => return Err(format!("expected string key, got {other:?}")),
                };
                json_expect(tokens, pos, ":")?;
                let value = json_value(rt, tokens, pos)?;
                rt.set_prop(id, &key, value);
                match tokens.get(*pos).cloned() {
                    Some(Tok::Punct(c)) if c == "," => {
                        *pos += 1;
                    }
                    Some(Tok::Punct(c)) if c == "}" => {
                        *pos += 1;
                        break;
                    }
                    other => return Err(format!("expected , or }} got {other:?}")),
                }
            }
            Ok(Value::Obj(id))
        }
        Tok::Punct(p) if p == "[" => {
            let id = rt.alloc(ObjKind::Array(Vec::new()));
            if matches!(tokens.get(*pos), Some(Tok::Punct(c)) if c == "]") {
                *pos += 1;
                return Ok(Value::Obj(id));
            }
            let mut index = 0usize;
            loop {
                let value = json_value(rt, tokens, pos)?;
                rt.set_prop(id, &index.to_string(), value);
                index += 1;
                match tokens.get(*pos).cloned() {
                    Some(Tok::Punct(c)) if c == "," => {
                        *pos += 1;
                    }
                    Some(Tok::Punct(c)) if c == "]" => {
                        *pos += 1;
                        break;
                    }
                    other => return Err(format!("expected , or ] got {other:?}")),
                }
            }
            Ok(Value::Obj(id))
        }
        other => Err(format!("unexpected JSON token {other:?}")),
    }
}

fn json_stringify(
    rt: &mut Runtime,
    args: &[Value],
    _this: Value,
    _new: bool,
) -> Result<Value, Signal> {
    let value = args.first().cloned().unwrap_or(Value::Undefined);
    // Replacer (array of keys) and space (number or string) per job 00000073.
    let replacer_keys: Option<Vec<String>> = match args.get(1) {
        Some(Value::Obj(id)) => {
            let object = rt.heap[id.0].lock().unwrap_or_else(|p| p.into_inner());
            match &object.kind {
                ObjKind::Array(items) => Some(
                    items
                        .iter()
                        .map(|item| to_property_key(item))
                        .collect(),
                ),
                _ => None,
            }
        }
        _ => None,
    };
    let indent: Option<String> = match args.get(2) {
        None | Some(Value::Undefined) | Some(Value::Null) => None,
        Some(Value::Num(n)) => {
            let count = if !n.is_finite() || *n <= 0.0 {
                0
            } else {
                (*n as usize).min(10)
            };
            if count == 0 {
                None
            } else {
                Some(" ".repeat(count))
            }
        }
        Some(Value::Str(s)) => {
            if s.is_empty() {
                None
            } else {
                Some(s.chars().take(10).collect())
            }
        }
        Some(other) => {
            let s = to_string_value(other);
            if s.is_empty() { None } else { Some(s.chars().take(10).collect()) }
        }
    };
    if args.get(1).map(|v| rt.is_function(v)).unwrap_or(false) {
        return Err(Signal::Throw(
            rt.error_value("TypeError", "JSON.stringify replacer functions are not supported"),
        ));
    }
    let mut out = String::new();
    json_write_with(rt, &value, &mut out, replacer_keys.as_deref(), indent.as_deref(), 0);
    Ok(Value::Str(out))
}

fn json_write_with(
    rt: &Runtime,
    value: &Value,
    out: &mut String,
    replacer: Option<&[String]>,
    indent: Option<&str>,
    depth: usize,
) {
    let pad = |out: &mut String, level: usize| {
        if let Some(unit) = indent {
            out.push('\n');
            for _ in 0..level {
                out.push_str(unit);
            }
        }
    };
    match value {
        Value::Undefined | Value::Null => out.push_str("null"),
        Value::Bool(b) => out.push_str(if *b { "true" } else { "false" }),
        Value::Num(n) => out.push_str(&format_num(*n)),
        Value::BigInt(n) => out.push_str(&n.to_string()),
        Value::Symbol(_, _) => out.push_str("null"),
        Value::Str(s) => {
            out.push('"');
            for c in s.chars() {
                match c {
                    '"' => out.push_str("\\\""),
                    '\\' => out.push_str("\\\\"),
                    '\n' => out.push_str("\\n"),
                    '\r' => out.push_str("\\r"),
                    '\t' => out.push_str("\\t"),
                    '\u{0008}' => out.push_str("\\b"),
                    '\u{000C}' => out.push_str("\\f"),
                    c if (c as u32) < 0x20 => out.push_str(&format!("\\u{:04x}", c as u32)),
                    c => out.push(c),
                }
            }
            out.push('"');
        }
        Value::Obj(id) => {
            let (is_array, items, pairs) = {
                let object = rt.heap[id.0].lock().unwrap_or_else(|p| p.into_inner());
                match &object.kind {
                    ObjKind::Array(elements) => (true, elements.clone(), Vec::new()),
                    _ => {
                        let mut pairs: Vec<(String, Value)> = object
                            .props
                            .iter()
                            .map(|(k, v)| (k.clone(), v.clone()))
                            .collect::<Vec<_>>();
                        if let Some(keys) = replacer {
                            let filtered: Vec<(String, Value)> = keys
                                .iter()
                                .filter_map(|key| {
                                    pairs
                                        .iter()
                                        .find(|(k, _)| k == key)
                                        .cloned()
                                })
                                .collect();
                            pairs = filtered;
                        }
                        (false, Vec::new(), pairs)
                    }
                }
            };
            if is_array {
                if items.is_empty() {
                    out.push_str("[]");
                } else {
                    out.push('[');
                    for (i, item) in items.iter().enumerate() {
                        if i > 0 {
                            out.push(',');
                        }
                        pad(out, depth + 1);
                        json_write_with(rt, item, out, replacer, indent, depth + 1);
                    }
                    pad(out, depth);
                    out.push(']');
                }
            } else if pairs.is_empty() {
                out.push_str("{}");
            } else {
                out.push('{');
                for (i, (key, val)) in pairs.iter().enumerate() {
                    if i > 0 {
                        out.push(',');
                    }
                    pad(out, depth + 1);
                    out.push('"');
                    out.push_str(key);
                    out.push_str("\":");
                    if indent.is_some() {
                        out.push(' ');
                    }
                    json_write_with(rt, val, out, replacer, indent, depth + 1);
                }
                pad(out, depth);
                out.push('}');
            }
        }
    }
}

fn expand_replacement(template: &str, matched: &str, groups: &[Option<String>]) -> String {
    let mut out = String::new();
    let chars: Vec<char> = template.chars().collect();
    let mut i = 0usize;
    while i < chars.len() {
        if chars[i] == '$' && i + 1 < chars.len() {
            match chars[i + 1] {
                '$' => {
                    out.push('$');
                    i += 2;
                    continue;
                }
                '&' => {
                    out.push_str(matched);
                    i += 2;
                    continue;
                }
                digit @ '1'..='9' => {
                    let index = (digit as u8 - b'0') as usize;
                    if let Some(Some(text)) = groups.get(index) {
                        out.push_str(text);
                    }
                    i += 2;
                    continue;
                }
                _ => {}
            }
        }
        out.push(chars[i]);
        i += 1;
    }
    out
}

fn to_int32(value: &Value) -> i32 {
    let n = to_number(value);
    if !n.is_finite() || n == 0.0 {
        return 0;
    }
    let truncated = n.trunc() % 4_294_967_296.0;
    let wrapped = if truncated < 0.0 {
        truncated + 4_294_967_296.0
    } else {
        truncated
    };
    (wrapped as u32) as i32
}

fn to_uint32(value: &Value) -> u32 {
    to_int32(value) as u32
}

fn truthy(value: &Value) -> bool {
    match value {
        Value::Undefined | Value::Null => false,
        Value::Bool(b) => *b,
        Value::Num(n) => *n != 0.0 && !n.is_nan(),
        Value::BigInt(n) => *n != 0,
        Value::Symbol(_, _) => true,
        Value::Str(s) => !s.is_empty(),
        Value::Obj(_) => true,
    }
}

fn to_number(value: &Value) -> f64 {
    match value {
        Value::Undefined => f64::NAN,
        Value::Null => 0.0,
        Value::Bool(true) => 1.0,
        Value::Bool(false) => 0.0,
        Value::Num(n) => *n,
        Value::BigInt(n) => *n as f64,
        Value::Symbol(_, _) => f64::NAN,
        Value::Str(s) => s.trim().parse::<f64>().unwrap_or(f64::NAN),
        Value::Obj(_) => f64::NAN,
    }
}

fn to_string_value(value: &Value) -> String {
    display_value(value)
}

fn display_value(value: &Value) -> String {
    match value {
        Value::Undefined => "undefined".to_string(),
        Value::Null => "null".to_string(),
        Value::Bool(true) => "true".to_string(),
        Value::Bool(false) => "false".to_string(),
        Value::Num(n) => format_num(*n),
        Value::BigInt(n) => n.to_string(),
        Value::Symbol(_, description) => format!("Symbol({description})"),
        Value::Str(s) => s.clone(),
        Value::Obj(_) => "[object Object]".to_string(),
    }
}

fn to_property_key(value: &Value) -> String {
    match value {
        Value::Str(s) => s.clone(),
        other => display_value(other),
    }
}

fn format_num(n: f64) -> String {
    if n.is_nan() {
        "NaN".to_string()
    } else if n.is_infinite() {
        if n > 0.0 { "Infinity".to_string() } else { "-Infinity".to_string() }
    } else if n == 0.0 {
        "0".to_string()
    } else if n.fract() == 0.0 && n.abs() < 1e15 {
        format!("{}", n as i64)
    } else {
        format!("{n}")
    }
}

fn type_of(value: &Value) -> &'static str {
    match value {
        Value::Undefined => "undefined",
        Value::Null => "object",
        Value::Bool(_) => "boolean",
        Value::Num(_) => "number",
        Value::BigInt(_) => "bigint",
        Value::Symbol(_, _) => "symbol",
        Value::Str(_) => "string",
        Value::Obj(id) => {
            // Functions report "function"; everything else is an object.
            // We cannot borrow the heap here, so callers needing function
            // detection use Runtime::type_of_value; this fallback covers
            // primitives and objects.
            let _ = id;
            "object"
        }
    }
}

fn strict_eq(a: &Value, b: &Value) -> bool {
    match (a, b) {
        (Value::Undefined, Value::Undefined) | (Value::Null, Value::Null) => true,
        (Value::Bool(x), Value::Bool(y)) => x == y,
        (Value::Num(x), Value::Num(y)) => x == y,
        (Value::BigInt(x), Value::BigInt(y)) => x == y,
        (Value::Symbol(x, _), Value::Symbol(y, _)) => x == y,
        (Value::Str(x), Value::Str(y)) => x == y,
        (Value::Obj(x), Value::Obj(y)) => x == y,
        _ => false,
    }
}

fn loose_eq(a: &Value, b: &Value) -> bool {
    if strict_eq(a, b) {
        return true;
    }
    match (a, b) {
        (Value::Null, Value::Undefined) | (Value::Undefined, Value::Null) => true,
        (Value::Num(x), Value::Str(y)) => y.trim().parse::<f64>().map(|n| x == &n).unwrap_or(false),
        (Value::Str(x), Value::Num(y)) => x.trim().parse::<f64>().map(|n| &n == y).unwrap_or(false),
        (Value::Bool(_), Value::Num(_)) | (Value::Num(_), Value::Bool(_)) => {
            to_number(a) == to_number(b)
        }
        (Value::Bool(_), Value::Str(_)) | (Value::Str(_), Value::Bool(_)) => {
            to_number(a) == to_number(b)
        }
        (Value::BigInt(x), Value::Num(y)) | (Value::Num(y), Value::BigInt(x)) => {
            *y == *x as f64
        }
        (Value::BigInt(x), Value::Str(y)) | (Value::Str(y), Value::BigInt(x)) => {
            y.trim().parse::<i128>().map(|n| n == *x).unwrap_or(false)
        }
        _ => false,
    }
}

fn binary_add(l: Value, r: Value) -> Result<Value, Signal> {
    if let (Value::BigInt(a), Value::BigInt(b)) = (&l, &r) {
        return Ok(Value::BigInt(a.wrapping_add(*b)));
    }
    if matches!(l, Value::Str(_)) || matches!(r, Value::Str(_)) {
        Ok(Value::Str(format!(
            "{}{}",
            to_string_value(&l),
            to_string_value(&r)
        )))
    } else {
        Ok(Value::Num(to_number(&l) + to_number(&r)))
    }
}

fn binary_num<F>(l: Value, r: Value, op: F) -> Value
where
    F: Fn(f64, f64) -> f64,
{
    Value::Num(op(to_number(&l), to_number(&r)))
}

fn compare_values(op: BinOp, l: Value, r: Value) -> Result<Value, Signal> {
    if matches!(l, Value::Str(_)) && matches!(r, Value::Str(_)) {
        let ls = to_string_value(&l);
        let rs = to_string_value(&r);
        let ordering = ls.cmp(&rs);
        let result = match op {
            BinOp::Lt => ordering.is_lt(),
            BinOp::Le => ordering.is_le(),
            BinOp::Gt => ordering.is_gt(),
            BinOp::Ge => ordering.is_ge(),
            _ => false,
        };
        return Ok(Value::Bool(result));
    }
    let a = to_number(&l);
    let b = to_number(&r);
    let result = match op {
        BinOp::Lt => a < b,
        BinOp::Le => a <= b,
        BinOp::Gt => a > b,
        BinOp::Ge => a >= b,
        _ => false,
    };
    Ok(Value::Bool(result))
}

/// The shared conformance corpus (A4.0/A4.6). Mirrors the `jawn-web`
/// `CONFORMANCE_SCRIPTS` until the A4.7 adapter runs one list across backends.
pub const CONFORMANCE_SCRIPTS: &[&str] = &[
    "1 + 1",
    "'a' + 'b'",
    "[1, 2, 3].join('-')",
    "({ answer: 42 }).answer",
    "(function (x) { return x * 2; })(21)",
    "(function () { try { throw new Error('x'); } catch (e) { return e.message; } })()",
    "Promise.resolve(7).then(function (value) { globalThis.__jawn_c = value; }); globalThis.__jawn_c",
    "typeof document === 'undefined' ? 'no-document' : 'document'",
];

/// Run the conformance corpus, draining jobs after each script.
pub fn run_conformance_scripts(rt: &mut Runtime) -> Result<Vec<Value>, JsError> {
    let mut values = Vec::with_capacity(CONFORMANCE_SCRIPTS.len());
    for script in CONFORMANCE_SCRIPTS {
        let value = rt.eval(script)?;
        rt.drain_jobs()?;
        values.push(value);
    }
    Ok(values)
}

fn is_direct_super_call(stmt: &Stmt) -> bool {
    matches!(stmt, Stmt::Expr(Expr::Call { callee, .. }) if matches!(callee.as_ref(), Expr::Super))
}

fn rewrite_member_prop(prop: &mut MemberProp, map: &BTreeMap<String, String>) {
    match prop {
        MemberProp::Named(name) => {
            if let Some(qualified) = map.get(name.as_str()) {
                *name = qualified.clone();
            }
        }
        MemberProp::Computed(expr) => rewrite_expr_private(expr, map),
    }
}

fn rewrite_params_private(params: &mut [Param], map: &BTreeMap<String, String>) {
    for param in params {
        match param {
            Param::Name(_) | Param::Rest(_) => {}
            Param::Default(_, expr) => rewrite_expr_private(expr, map),
            Param::Pattern(pattern, default) => {
                rewrite_pattern_private(pattern, map);
                if let Some(expr) = default {
                    rewrite_expr_private(expr, map);
                }
            }
        }
    }
}

fn rewrite_pattern_private(pattern: &mut Pattern, map: &BTreeMap<String, String>) {
    match pattern {
        Pattern::Ident(_) => {}
        Pattern::Hole => {}
        Pattern::Rest(inner) => rewrite_pattern_private(inner, map),
        Pattern::Default(inner, expr) => {
            rewrite_pattern_private(inner, map);
            rewrite_expr_private(expr, map);
        }
        Pattern::Array(items) => {
            for item in items {
                rewrite_pattern_private(item, map);
            }
        }
        Pattern::Object(entries) => {
            for (_, pat) in entries {
                rewrite_pattern_private(pat, map);
            }
        }
    }
}

fn rewrite_expr_private(expr: &mut Expr, map: &BTreeMap<String, String>) {
    match expr {
        Expr::Lit(_) | Expr::Regex { .. } | Expr::Ident(_) | Expr::This | Expr::Super => {}
        Expr::Template(parts) => {
            for part in parts {
                if let TemplatePart::Expr(inner) = part {
                    rewrite_expr_private(inner, map);
                }
            }
        }
        Expr::Array(items) => {
            for item in items {
                rewrite_expr_private(item, map);
            }
        }
        Expr::Object(entries) => {
            for entry in entries {
                match entry {
                    ObjectEntry::Property(_, value)
                    | ObjectEntry::Getter(_, value)
                    | ObjectEntry::Setter(_, value) => rewrite_expr_private(value, map),
                    ObjectEntry::ComputedProperty(key, value)
                    | ObjectEntry::ComputedMethod(key, value)
                    | ObjectEntry::ComputedGetter(key, value)
                    | ObjectEntry::ComputedSetter(key, value) => {
                        rewrite_expr_private(key, map);
                        rewrite_expr_private(value, map);
                    }
                    ObjectEntry::Spread(inner) => rewrite_expr_private(inner, map),
                }
            }
        }
        Expr::Function { params, body, .. } => {
            rewrite_params_private(Arc::make_mut(params).as_mut_slice(), map);
            rewrite_stmts_private(Arc::make_mut(body).as_mut_slice(), map);
        }
        Expr::Arrow { params, body, .. } => {
            rewrite_params_private(Arc::make_mut(params).as_mut_slice(), map);
            match body {
                ArrowBody::Expr(inner) => rewrite_expr_private(inner, map),
                ArrowBody::Block(stmts) => {
                    rewrite_stmts_private(Arc::make_mut(stmts).as_mut_slice(), map)
                }
            }
        }
        Expr::Await(inner)
        | Expr::Spread(inner)
        | Expr::DynamicImport(inner)
        | Expr::YieldStar(inner) => rewrite_expr_private(inner, map),
        Expr::Yield(Some(inner)) => rewrite_expr_private(inner, map),
        Expr::Yield(None) => {}
        Expr::Class { .. } => {}
        Expr::Call { callee, args, .. } | Expr::OptionalCall { callee, args } => {
            rewrite_expr_private(callee, map);
            for arg in args {
                rewrite_expr_private(arg, map);
            }
        }
        Expr::Member { object, prop } | Expr::OptionalMember { object, prop } => {
            rewrite_expr_private(object, map);
            rewrite_member_prop(prop, map);
        }
        Expr::Unary { expr: inner, .. } | Expr::Update { target: inner, .. } => {
            rewrite_expr_private(inner, map)
        }
        Expr::Binary { left, right, .. }
        | Expr::Logical { left, right, .. }
        | Expr::Assign {
            target: left,
            value: right,
            ..
        } => {
            rewrite_expr_private(left, map);
            rewrite_expr_private(right, map);
        }
        Expr::Conditional { test, then, els } => {
            rewrite_expr_private(test, map);
            rewrite_expr_private(then, map);
            rewrite_expr_private(els, map);
        }
        Expr::Sequence(items) => {
            for item in items {
                rewrite_expr_private(item, map);
            }
        }
    }
}

fn rewrite_stmts_private(stmts: &mut [Stmt], map: &BTreeMap<String, String>) {
    for stmt in stmts {
        rewrite_stmt_private(stmt, map);
    }
}

fn rewrite_stmt_private(stmt: &mut Stmt, map: &BTreeMap<String, String>) {
    match stmt {
        Stmt::Empty | Stmt::Break | Stmt::Continue => {}
        Stmt::Block(body) => rewrite_stmts_private(body, map),
        Stmt::Var(_, decls) => {
            for (_, init) in decls {
                if let Some(expr) = init {
                    rewrite_expr_private(expr, map);
                }
            }
        }
        Stmt::Function { params, body, .. } => {
            rewrite_params_private(Arc::make_mut(params).as_mut_slice(), map);
            rewrite_stmts_private(Arc::make_mut(body).as_mut_slice(), map);
        }
        Stmt::Class { .. } | Stmt::Import { .. } | Stmt::ExportNamed { .. } | Stmt::ExportAll { .. } => {}
        Stmt::ExportDecl { decl, .. } | Stmt::ExportDefaultDecl(decl) => {
            rewrite_stmt_private(decl, map)
        }
        Stmt::ExportDefaultExpr(expr) => rewrite_expr_private(expr, map),
        Stmt::Expr(expr) => rewrite_expr_private(expr, map),
        Stmt::Return(value) => {
            if let Some(expr) = value {
                rewrite_expr_private(expr, map);
            }
        }
        Stmt::If { test, then, els } => {
            rewrite_expr_private(test, map);
            rewrite_stmt_private(then, map);
            if let Some(els) = els {
                rewrite_stmt_private(els, map);
            }
        }
        Stmt::While { test, body } => {
            rewrite_expr_private(test, map);
            rewrite_stmt_private(body, map);
        }
        Stmt::DoWhile { body, test } => {
            rewrite_stmt_private(body, map);
            rewrite_expr_private(test, map);
        }
        Stmt::For {
            init,
            test,
            update,
            body,
        } => {
            if let Some(init) = init {
                match init {
                    ForInit::Var(_, decls) => {
                        for (_, expr) in decls {
                            if let Some(expr) = expr {
                                rewrite_expr_private(expr, map);
                            }
                        }
                    }
                    ForInit::Expr(expr) => rewrite_expr_private(expr, map),
                }
            }
            if let Some(test) = test {
                rewrite_expr_private(test, map);
            }
            if let Some(update) = update {
                rewrite_expr_private(update, map);
            }
            rewrite_stmt_private(body, map);
        }
        Stmt::Switch { test, cases } => {
            rewrite_expr_private(test, map);
            for case in cases {
                if let Some(test) = &mut case.test {
                    rewrite_expr_private(test, map);
                }
                rewrite_stmts_private(&mut case.body, map);
            }
        }
        Stmt::ForEach {
            target,
            iterable,
            body,
            ..
        } => {
            rewrite_pattern_private(target, map);
            rewrite_expr_private(iterable, map);
            rewrite_stmt_private(body, map);
        }
        Stmt::Destructure {
            pattern, init, ..
        } => {
            rewrite_pattern_private(pattern, map);
            rewrite_expr_private(init, map);
        }
        Stmt::Label(_, body) => rewrite_stmt_private(body, map),
        Stmt::Throw(expr) => rewrite_expr_private(expr, map),
        Stmt::Try {
            body,
            catch,
            finally,
        } => {
            rewrite_stmts_private(body, map);
            if let Some((_, catch_body)) = catch {
                rewrite_stmts_private(catch_body, map);
            }
            if let Some(finally) = finally {
                rewrite_stmts_private(finally, map);
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::parser::{parse_with_options, ParseOptions};

    #[test]
    fn error_stack_names_the_calling_functions() {
        let mut rt = Runtime::new();
        let error = rt
            .eval("function inner() { missing.method(); } function outer() { inner(); } outer();")
            .unwrap_err();
        let stack = error.stack.unwrap_or_default();
        assert!(
            stack.contains("TypeError: method call 'method' on a non-object"),
            "{stack}"
        );
        assert!(stack.contains("at inner"), "{stack}");
        assert!(stack.contains("at outer"), "{stack}");
    }

    #[test]
    fn user_function_clone_shares_the_ast_between_calls() {
        let env = Arc::new(Mutex::new(Env {
            vars: BTreeMap::new(),
            parent: None,
            var_scope: true,
            imports: BTreeMap::new(),
            export_targets: BTreeMap::new(),
        }));
        let user = UserFn {
            params: Arc::new(Vec::<Param>::new()),
            body: Arc::new(vec![Stmt::Empty]),
            env,
            arrow: false,
            is_async: false,
            generator: false,
            uses_arguments: false,
        };
        let func = Func::User(user.clone());
        let Func::User(called) = func.clone() else {
            panic!("expected a user function");
        };
        assert!(
            Arc::ptr_eq(&user.body, &called.body),
            "a call's Func clone shares the body AST"
        );
        assert!(
            Arc::ptr_eq(&user.params, &called.params),
            "and its parameter list"
        );
    }

    struct MapLoader {
        files: BTreeMap<String, String>,
    }

    impl MapLoader {
        fn new(files: &[(&str, &str)]) -> MapLoader {
            MapLoader {
                files: files
                    .iter()
                    .map(|(name, source)| (name.to_string(), source.to_string()))
                    .collect(),
            }
        }
    }

    impl ModuleLoader for MapLoader {
        fn load(
            &mut self,
            specifier: &str,
            referrer: Option<&str>,
        ) -> Result<(String, String), JsError> {
            let id = if specifier.starts_with('.') {
                let base = referrer.unwrap_or("");
                let dir = base.rsplit_once('/').map(|(dir, _)| dir).unwrap_or("");
                let joined = if dir.is_empty() {
                    specifier.to_string()
                } else {
                    format!("{dir}/{specifier}")
                };
                let mut parts: Vec<&str> = Vec::new();
                for part in joined.split('/') {
                    match part {
                        "" | "." => {}
                        ".." => {
                            parts.pop();
                        }
                        other => parts.push(other),
                    }
                }
                parts.join("/")
            } else {
                specifier.to_string()
            };
            match self.files.get(&id) {
                Some(source) => Ok((id, source.clone())),
                None => Err(JsError::new(format!("module not found: {id}"))),
            }
        }
    }

    #[test]
    fn logical_assignments_short_circuit() {
        let mut rt = Runtime::new();
        assert_eq!(
            rt.eval(
                "var a = 0; a ||= 5; var b = 1; b ||= 9; var c = null; c ??= 3; \
                 var d = 2; d &&= 7; a + ':' + b + ':' + c + ':' + d"
            )
            .unwrap(),
            Value::Str("5:1:3:7".to_string())
        );
        assert_eq!(
            rt.eval("var hits = 0; var x = 1; x ||= (hits++, 2); hits").unwrap(),
            Value::Num(0.0),
            "RHS is not evaluated when the target short-circuits"
        );
    }

    #[test]
    fn class_private_fields_methods_and_getters_are_isolated_per_class() {
        let mut rt = Runtime::new();
        let result = rt
            .eval(
                "class A { #x = 1; #hidden(v) { this.#x = v; return this.#x; } \
                 get #double() { return this.#x * 2; } \
                 read() { return this.#double + this.#hidden(4); } } \
                 class B { #x = 10; read() { return this.#x; } } \
                 var a = new A(); var b = new B(); \
                 [a.read(), b.read(), Object.keys(a).join(',')].join('|')",
            )
            .unwrap();
        assert_eq!(result, Value::Str("6|10|".to_string()));
        assert!(
            rt.eval("a.#x").is_err(),
            "private field is inaccessible outside the class"
        );
        assert_eq!(
            rt.eval("b['#x'] = 5; b.read()").unwrap(),
            Value::Num(10.0),
            "a computed '#' string key is an ordinary property, not the private field"
        );
        assert_eq!(
            rt.eval("var o = {}; o['#thejawn_companion'] = 7; o['#thejawn_companion']")
                .unwrap(),
            Value::Num(7.0),
            "string keys starting with '#' are legal computed properties"
        );
    }

    #[test]
    fn class_field_init_order_and_generators_use_private_brands() {
        let mut rt = Runtime::new();
        let order = rt
            .eval(
                "var log = []; \
                 class Base { setBase() { log.push('baseMethod'); } \
                   base = (log.push('baseField'), 1); \
                   constructor() { log.push('baseCtor'); } } \
                 class Sub extends Base { sub = (log.push('subField'), 2); \
                   constructor() { log.push('pre'); super(); log.push('post'); } } \
                 var s = new Sub(); log.join(',')",
            )
            .unwrap();
        assert_eq!(
            order,
            Value::Str("pre,baseField,baseCtor,subField,post".to_string())
        );
        let generated = rt
            .eval(
                "class G { #v = 7; *values() { yield this.#v; yield this.#v + 1; } } \
                 var g = new G(); var it = g.values(); \
                 var one = it.next(); var two = it.next(); \
                 one.value + ':' + one.done + '|' + two.value + ':' + two.done",
            )
            .unwrap();
        assert_eq!(generated, Value::Str("7:false|8:false".to_string()));
    }

    #[test]
    fn computed_object_methods_and_accessors_work() {
        let mut rt = Runtime::new();
        let result = rt
            .eval(
                "var k = 'dyn'; var v = 0; \
                 var o = { [k]() { return 1; }, get [k + 'V']() { return v; }, \
                           set [k + 'V'](x) { v = x * 2; } }; \
                 o.dynV = 3; o.dyn() + ':' + o.dynV",
            )
            .unwrap();
        assert_eq!(result, Value::Str("1:6".to_string()));
    }

    #[test]
    fn computed_class_member_names_are_evaluated_once() {
        let mut rt = Runtime::new();
        let result = rt
            .eval(
                "var k = 'dyn'; var set = 0; \
                 class C { [k]() { return 1; } get [k + 'V']() { return 7; } \
                           set [k + 'V'](x) { set = x; } \
                           static [k + 'M']() { return 5; } \
                           static [k + 'S'] = 9; [k + 'F'] = 3; } \
                 var c = new C(); c.dynV = 4; k = 'changed'; \
                 c.dyn() + ':' + c.dynV + ':' + set + ':' + C.dynM() + ':' + C.dynS \
                   + ':' + c.dynF + ':' + typeof c.changed",
            )
            .unwrap();
        assert_eq!(result, Value::Str("1:7:4:5:9:3:undefined".to_string()));
    }

    #[test]
    fn destructuring_assignment_expressions_assign_slots() {
        let mut rt = Runtime::new();
        let result = rt
            .eval(
                "var a = 0, b = 0, c = 0, rest = [], o = {}; \
                 [a, , b = 5, ...rest] = [2, 9, undefined, 4, 5]; \
                 ({ x: o.x, y: c, ...o.rest } = { x: 1, y: 2, z: 3 }); \
                 a + ':' + b + ':' + rest.join(',') + ':' + o.x + ':' + c + ':' + o.rest.z",
            )
            .unwrap();
        assert_eq!(result, Value::Str("2:5:4,5:1:2:3".to_string()));
        rt.eval("let [, t, s] = [1, 2, 3];").unwrap();
        assert_eq!(rt.eval("t + s").unwrap(), Value::Num(5.0));
    }

    #[test]
    fn modules_import_export_live_bindings_and_namespaces() {
        let mut rt = Runtime::new();
        let loader = MapLoader::new(&[
            (
                "math.js",
                "export const two = 2; export function add(a, b) { return a + b; } export default 40;",
            ),
            (
                "count.js",
                "export let count = 0; export function bump() { count += 1; } export default function named() { return 'named'; }",
            ),
            (
                "app.js",
                "import fallback, { add, two } from './math.js'; \
                 import * as math from './math.js'; \
                 import { count, bump } from './count.js'; \
                 import named from './count.js'; \
                 bump(); \
                 export const result = [fallback, add(two, 3), math.two, count, named()].join('|');",
            ),
        ]);
        let ns = rt
            .eval_module_with_loader("app.js", Box::new(loader))
            .unwrap();
        assert_eq!(
            rt.get_property(&ns, "result").unwrap(),
            Value::Str("40|5|2|1|named".to_string())
        );
    }

    #[test]
    fn modules_reexports_cycles_dynamic_import_and_containment() {
        let mut rt = Runtime::new();
        let loader = MapLoader::new(&[
            (
                "inner.js",
                "export const a = 1; export const b = 2; export default 9;",
            ),
            (
                "hub.js",
                "export { a as alpha } from './inner.js'; export * from './inner.js';",
            ),
            (
                "cyc_a.js",
                "import { b } from './cyc_b.js'; export const a = 'A' + b; export const fromA = 'a';",
            ),
            (
                "cyc_b.js",
                "import { fromA } from './cyc_a.js'; export const b = 'B'; export function readA() { return fromA; }",
            ),
            (
                "lazy.js",
                "export const value = 21; export default 'lazy';",
            ),
            (
                "app.js",
                "import { alpha, b } from './hub.js'; \
                 import { a as ca } from './cyc_a.js'; \
                 import { readA } from './cyc_b.js'; \
                 import('./lazy.js').then(function (ns) { globalThis.__lazy = ns.default + ':' + ns.value; }); \
                 export const out = [alpha, b, ca, readA()].join('|');",
            ),
        ]);
        let ns = rt
            .eval_module_with_loader("app.js", Box::new(loader))
            .unwrap();
        assert_eq!(
            rt.get_property(&ns, "out").unwrap(),
            Value::Str("1|2|AB|a".to_string())
        );
        rt.drain_jobs().unwrap();
        assert_eq!(
            rt.eval("globalThis.__lazy").unwrap(),
            Value::Str("lazy:21".to_string())
        );

        let missing = MapLoader::new(&[("bad.js", "import { nope } from './missing.js';")]);
        let error = rt
            .eval_module_with_loader("bad.js", Box::new(missing))
            .unwrap_err();
        assert!(error.message.contains("module not found"), "{}", error.message);
        assert_eq!(rt.eval("1 + 1").unwrap(), Value::Num(2.0));
        let retry = MapLoader::new(&[("bad.js", "export const ok = 7;")]);
        let ns = rt
            .eval_module_with_loader("bad.js", Box::new(retry))
            .unwrap();
        assert_eq!(rt.get_property(&ns, "ok").unwrap(), Value::Num(7.0));
    }

    #[test]
    fn conformance_corpus_runs_through_the_seam() {
        let mut rt = Runtime::new();
        let values = run_conformance_scripts(&mut rt).unwrap();
        assert_eq!(values[0], Value::Num(2.0));
        assert_eq!(values[1], Value::Str("ab".to_string()));
        assert_eq!(values[2], Value::Str("1-2-3".to_string()));
        assert_eq!(values[3], Value::Num(42.0));
        assert_eq!(values[4], Value::Num(42.0));
        assert_eq!(values[5], Value::Str("x".to_string()));
        // The promise callback settles on drain; the completion value before
        // the microtask runs is undefined.
        assert_eq!(values[6], Value::Undefined);
        assert_eq!(values[7], Value::Str("no-document".to_string()));
        assert_eq!(
            rt.get_prop(rt.global_obj, "__jawn_c"),
            Value::Num(7.0),
            "promise microtask set the global after drain"
        );
        assert_eq!(rt.name(), "jawnjs");
        assert!(rt.features().contains(&"promises"));
    }

    #[test]
    fn closures_objects_arrays_and_methods_work() {
        let mut rt = Runtime::new();
        let value = rt
            .eval(
                "var a = [3, 1, 2]; a.push(4); \
                 var o = { n: a.length, label: 'nums' }; \
                 (function () { return o.label + ':' + o.n + ':' + a.join('+'); })()",
            )
            .unwrap();
        assert_eq!(value, Value::Str("nums:4:3+1+2+4".to_string()));
    }

    #[test]
    fn host_functions_cross_the_abi() {
        let mut rt = Runtime::new();
        rt.define_host_function(
            "__jawn_test_add",
            Box::new(|args| {
                let total: f64 = args.iter().filter_map(|v| match v {
                    Value::Num(n) => Some(*n),
                    _ => None,
                }).sum();
                Ok(Value::Num(total))
            }),
        )
        .unwrap();
        let result = rt.eval("__jawn_test_add(20, 22)").unwrap();
        assert_eq!(result, Value::Num(42.0));
        let error = rt.eval("__jawn_test_add('x')").unwrap();
        // Non-numbers contribute 0 rather than throwing; the host cb succeeded.
        assert_eq!(error, Value::Num(0.0));
    }

    #[test]
    fn thrown_host_errors_are_catchable() {
        let mut rt = Runtime::new();
        rt.define_host_function(
            "__jawn_boom",
            Box::new(|_| Err(JsError::new("host refused"))),
        )
        .unwrap();
        let value = rt
            .eval("try { __jawn_boom(); 'no' } catch (e) { e.message }")
            .unwrap();
        assert_eq!(value, Value::Str("host refused".to_string()));
    }

    #[test]
    fn instruction_budget_stops_an_endless_loop() {
        let mut rt = Runtime::new();
        rt.set_max_steps(1_000);
        let error = rt.eval("while (true) {}").unwrap_err();
        assert!(error.message.contains("budget"), "{}", error.message);
    }

    #[test]
    fn parser_depth_and_source_bounds_are_enforced() {
        let options = ParseOptions {
            max_source_bytes: 4,
            ..ParseOptions::default()
        };
        assert!(parse_with_options("1 + 1 + 1", &options).is_err());

        // Statement/block nesting is depth-bounded; deeply nested blocks
        // exceed the budget even when the source byte cap does not.
        let deep = format!("{}1{}", "{".repeat(10), "}".repeat(10));
        let options = ParseOptions {
            max_depth: 3,
            ..ParseOptions::default()
        };
        assert!(parse_with_options(&deep, &options).is_err());
    }

    #[test]
    fn try_finally_and_loops_complete() {
        let mut rt = Runtime::new();
        let value = rt
            .eval(
                "var s = 0; for (var i = 0; i < 5; i++) { if (i === 2) { continue; } s += i; } \
                 try { throw 'e'; } catch (x) { s += 10; } finally { s += 100; } s",
            )
            .unwrap();
        // 0+1+3+4 = 8, plus 10 catch, plus 100 finally.
        assert_eq!(value, Value::Num(118.0));
    }

    #[test]
    fn each_top_level_turn_gets_a_fresh_step_budget() {
        let mut rt = Runtime::new();
        rt.eval("globalThis.__turn = function () { var x = 0; for (var i = 0; i < 300; i++) x += i; return x; };")
            .unwrap();
        rt.set_max_steps(500);
        for _ in 0..6 {
            assert_eq!(rt.call_global("__turn", &[]).unwrap(), Value::Num(44850.0));
        }
        rt.set_max_steps(500);
        for _ in 0..3 {
            rt.eval("Promise.resolve(1).then(function () { return 2; });")
                .unwrap();
            rt.drain_jobs().unwrap();
        }
    }

    #[test]
    fn json_parse_and_stringify_round_trip() {
        let mut rt = Runtime::new();
        let value = rt
            .eval("JSON.stringify(JSON.parse('{\"a\":[1,2,\"x\"],\"b\":true,\"n\":null}'))")
            .unwrap();
        assert_eq!(
            value,
            Value::Str("{\"a\":[1,2,\"x\"],\"b\":true,\"n\":null}".to_string())
        );
        let index = rt.eval("JSON.parse('[10,20,30]')[1]").unwrap();
        assert_eq!(index, Value::Num(20.0));
        let parsed = rt.eval("JSON.parse('{\"ok\":true}').ok").unwrap();
        assert_eq!(parsed, Value::Bool(true));
        // Negative numbers (the companion's layout report carries negative
        // viewport offsets, job 00000283).
        assert_eq!(
            rt.eval("JSON.parse('{\"y\":-234,\"f\":-0.5,\"e\":-1e3}').y").unwrap(),
            Value::Num(-234.0)
        );
        assert_eq!(
            rt.eval("JSON.parse('[-2,-1.5,0]').join(',')").unwrap(),
            Value::Str("-2,-1.5,0".to_string())
        );
    }

    #[test]
    fn object_define_property_create_keys_and_freeze() {
        let mut rt = Runtime::new();
        let keys = rt
            .eval("var o={}; Object.defineProperty(o,'x',{value:42,writable:true,enumerable:true}); Object.keys(o).join(',')")
            .unwrap();
        assert_eq!(keys, Value::Str("x".to_string()));
        let x = rt.eval("o.x").unwrap();
        assert_eq!(x, Value::Num(42.0));
        let names = rt
            .eval("var m=Object.create(null); m.a=1; Object.getOwnPropertyNames(m).join(',')")
            .unwrap();
        assert_eq!(names, Value::Str("a".to_string()));
        // Accessor descriptors are accepted without throwing; getter invocation
        // on read is a later A4.6 increment.
        rt.eval("var d={}; Object.defineProperty(d,'g',{get:function(){return 7;}});")
            .unwrap();
        assert_eq!(rt.eval("typeof d").unwrap(), Value::Str("object".to_string()));
        assert_eq!(
            rt.eval("d.g").unwrap(),
            Value::Num(7.0),
            "accessor getter is invoked on read"
        );
        assert!(rt.eval("Object.freeze(o)").is_ok());
        assert!(rt.eval("Object.getOwnPropertyDescriptor(o,'x')").is_ok());
    }

    #[test]
    fn function_instances_share_the_ast_body() {
        // Evaluating a function expression used to deep-clone its body AST into
        // every instance; the DOM shim's wrap() makes ~100 closures per node, so
        // sharing the Arc keeps the Manager page's memory near the single parse
        // (job 00000418).
        let mut rt = Runtime::new();
        rt.eval(
            "function make(){ return function inner(x){ return x + 1; }; } var a = make(); var b = make();",
        )
        .unwrap();
        let id_of = |rt: &mut Runtime, name: &str| match rt.eval(name).unwrap() {
            Value::Obj(id) => id,
            other => panic!("{name} is not an object: {other:?}"),
        };
        let a = id_of(&mut rt, "a");
        let b = id_of(&mut rt, "b");
        let body = |rt: &Runtime, id: ObjId| {
            let object = rt.heap[id.0].lock().unwrap();
            match &object.kind {
                ObjKind::Function {
                    f: Func::User(user), ..
                } => user.body.clone(),
                _ => panic!("not a user function"),
            }
        };
        let (ba, bb) = (body(&rt, a), body(&rt, b));
        assert!(
            Arc::ptr_eq(&ba, &bb),
            "two instances of the same function literal share the AST body"
        );
        assert_eq!(rt.eval("a(1) + b(2)").unwrap(), Value::Num(5.0));
    }

    #[test]
    fn object_constructor_passes_objects_through() {
        let mut rt = Runtime::new();
        // ToObject(Obj) is identity: jQuery's makeArray calls Object(e) to test
        // array-likeness, and a fresh empty object made $(collection) double-wrap
        // the jQuery object itself (job 00000447).
        let same = rt.eval("var o={a:1}; Object(o) === o").unwrap();
        assert_eq!(same, Value::Bool(true));
        let arr = rt
            .eval("var a=[1,2]; Object(a) === a && Object(a).length === 2 && Object(a)[1] === 2")
            .unwrap();
        assert_eq!(arr, Value::Bool(true));
        let like = rt
            .eval("var c={0:'x',length:1}; var w=Object(c); w === c && w.length === 1 && w[0] === 'x'")
            .unwrap();
        assert_eq!(like, Value::Bool(true));
        let fresh = rt.eval("var x=Object(); x.a=1; Object(x) === x && Object() !== x").unwrap();
        assert_eq!(fresh, Value::Bool(true));
    }

    #[test]
    fn array_map_filter_foreach_indexof() {
        let mut rt = Runtime::new();
        let mapped = rt
            .eval("[1,2,3].map(function(x){return x*2;}).join('-')")
            .unwrap();
        assert_eq!(mapped, Value::Str("2-4-6".to_string()));
        let filtered = rt
            .eval("[1,2,3,4].filter(function(x){return x>2;}).join(',')")
            .unwrap();
        assert_eq!(filtered, Value::Str("3,4".to_string()));
        let index = rt.eval("['a','b','c'].indexOf('b')").unwrap();
        assert_eq!(index, Value::Num(1.0));
        let missing = rt.eval("['a'].indexOf('z')").unwrap();
        assert_eq!(missing, Value::Num(-1.0));
        let each = rt
            .eval("var s=0; [1,2,3].forEach(function(x){ s=s+x; }); s")
            .unwrap();
        assert_eq!(each, Value::Num(6.0));
    }

    #[test]
    fn accessor_setter_and_getter_invoke_descriptors() {
        let mut rt = Runtime::new();
        rt.eval("var got=0; var o={}; Object.defineProperty(o,'p',{get:function(){ return got+1; }, set:function(x){ got=x; }});").unwrap();
        rt.eval("o.p=41;").unwrap();
        assert_eq!(rt.eval("got").unwrap(), Value::Num(41.0));
        assert_eq!(rt.eval("o.p").unwrap(), Value::Num(42.0));
    }

    #[test]
    fn array_push_is_generic_over_array_like_objects() {
        let mut rt = Runtime::new();
        assert_eq!(
            rt.eval(
                "var o = { length: 1, 0: 'a' }; o.push = Array.prototype.push; \
                 var n = o.push('b'); n + ':' + o.length + ':' + o[0] + o[1]"
            )
            .unwrap(),
            Value::Str("2:2:ab".to_string())
        );
    }

    #[test]
    fn named_function_expression_binds_its_own_name() {
        let mut rt = Runtime::new();
        assert_eq!(
            rt.eval("var f = function recur(n){ return n <= 1 ? 1 : n * recur(n - 1); }; f(5)")
                .unwrap(),
            Value::Num(120.0)
        );
        assert_eq!(
            rt.eval("typeof recur").unwrap(),
            Value::Str("undefined".to_string())
        );
        // An immediately-invoked named function expression sees its own name:
        // jQuery's Callbacks.add calls function n(e){...}(arguments) and its
        // recursion must not resolve to an enclosing var n object (job 00000458).
        assert_eq!(
            rt.eval("var n = {a:1}; var f = function n(x){ return x > 0 ? n(x - 1) + 1 : 0; }(3); f")
                .unwrap(),
            Value::Num(3.0)
        );
        // A same-named parameter still shadows the function name.
        assert_eq!(
            rt.eval("var g = function m(m){ return typeof m; }; g(7)")
                .unwrap(),
            Value::Str("number".to_string())
        );
        // A closure created inside the named expression still sees itself.
        assert_eq!(
            rt.eval("var g = function twice(fn){ return function(){ return fn(); }; }; var h = g(function(){ return 7; }); h()").unwrap(),
            Value::Num(7.0)
        );
    }

    #[test]
    fn string_concat_joins_arguments() {
        let mut rt = Runtime::new();
        assert_eq!(
            rt.eval("'a'.concat('b', 1, true)").unwrap(),
            Value::Str("ab1true".to_string())
        );
        assert_eq!(rt.eval("''.concat()").unwrap(), Value::Str(String::new()));
    }

    #[test]
    fn assignment_evaluates_target_before_right_hand_side() {
        let mut rt = Runtime::new();
        rt.eval(
            "var a = {}; var outer = (a.p = { q: 1 }).scrollTop = a.p.scrollLeft = { set: 5 };",
        )
        .unwrap();
        assert_eq!(rt.eval("a.p.q").unwrap(), Value::Num(1.0));
        assert_eq!(rt.eval("a.p.scrollLeft.set").unwrap(), Value::Num(5.0));
        assert_eq!(rt.eval("a.p.scrollTop.set").unwrap(), Value::Num(5.0));
        assert_eq!(rt.eval("outer.set").unwrap(), Value::Num(5.0));
        // Compound assignment reads the target before evaluating the RHS.
        let order = rt
            .eval("var box = { n: 1 }; box.n += (box.n = 10, 2); box.n")
            .unwrap();
        assert_eq!(order, Value::Num(3.0));
    }

    #[test]
    fn map_and_set_builtins() {
        let mut rt = Runtime::new();
        let map = rt
            .eval(
                "var m = new Map(); m.set('a', 1); m.set('b', 2); m.set('a', 3); \
                 m.get('a') + ':' + m.size + ':' + m.has('b') + ':' + m.delete('b') + ':' + m.size",
            )
            .unwrap();
        assert_eq!(map, Value::Str("3:2:true:true:1".to_string()));
        let each = rt
            .eval("var out=[]; new Map([['x',10],['y',20]]).forEach(function(v,k){ out.push(k+'='+v); }); out.join(',')")
            .unwrap();
        assert_eq!(each, Value::Str("x=10,y=20".to_string()));
        let keys = rt
            .eval("new Map([['x',1],['y',2]]).keys().join(',')")
            .unwrap();
        assert_eq!(keys, Value::Str("x,y".to_string()));
        let set = rt
            .eval(
                "var s = new Set(); s.add(1); s.add(2); s.add(1); \
                 s.has(2) + ':' + s.size + ':' + s.delete(1) + ':' + s.values().join(',')",
            )
            .unwrap();
        assert_eq!(set, Value::Str("true:2:true:2".to_string()));
        // Object keys compare by identity, like JavaScript.
        assert_eq!(
            rt.eval("var key={}; var m2=new Map(); m2.set(key,'ok'); m2.get(key)")
                .unwrap(),
            Value::Str("ok".to_string())
        );
        assert_eq!(
            rt.eval("new Set([1,1,2]).size").unwrap(),
            Value::Num(2.0)
        );
    }

    #[test]
    fn string_number_math_and_array_builtins() {
        let mut rt = Runtime::new();
        assert_eq!(rt.eval("String(42)").unwrap(), Value::Str("42".to_string()));
        assert_eq!(rt.eval("String()").unwrap(), Value::Str(String::new()));
        assert_eq!(rt.eval("Number('42') + 1").unwrap(), Value::Num(43.0));
        assert_eq!(rt.eval("Math.floor(3.9)").unwrap(), Value::Num(3.0));
        assert_eq!(rt.eval("Math.max(2, 9, 4)").unwrap(), Value::Num(9.0));
        assert_eq!(
            rt.eval("isFinite(1) && !isFinite(Infinity)").unwrap(),
            Value::Bool(true)
        );
        assert_eq!(rt.eval("isNaN('x')").unwrap(), Value::Bool(true));
        assert_eq!(
            rt.eval("Array.isArray([1]) && !Array.isArray({})").unwrap(),
            Value::Bool(true)
        );
        let parts = rt
            .eval("' a;b ; c '.split(';').map(function(x){return x.trim();}).join('|')")
            .unwrap();
        assert_eq!(parts, Value::Str("a|b|c".to_string()));
        let spliced = rt
            .eval("var a=[1,2,3,4]; var r=a.splice(1,2,9); a.join(',') + '/' + r.join(',')")
            .unwrap();
        assert_eq!(spliced, Value::Str("1,9,4/2,3".to_string()));
        assert_eq!(
            rt.eval("typeof [].sort + ':' + typeof [].splice").unwrap(),
            Value::Str("function:function".to_string()),
            "sort and splice are real Array.prototype properties"
        );
        assert_eq!(
            rt.eval("var like = { 0: 'b', 1: 'a', length: 2, sort: Array.prototype.sort }; like.sort(); like[0] + like[1]")
                .unwrap(),
            Value::Str("ab".to_string()),
            "Array.prototype.sort is generic over array-like objects"
        );
        assert_eq!(
            rt.eval("var like2 = { 0: 'a', 1: 'b', length: 2, splice: Array.prototype.splice }; like2.splice(0, 1).join('') + ':' + like2.length + ':' + like2[0]")
                .unwrap(),
            Value::Str("a:1:b".to_string()),
            "Array.prototype.splice is generic over array-like objects"
        );
        let shifted = rt
            .eval("var b=[2,3]; b.unshift(1); b.push(4); b.shift(); b.join(',')")
            .unwrap();
        assert_eq!(shifted, Value::Str("2,3,4".to_string()));
        assert_eq!(
            rt.eval("[1,2,3,4].slice(1,-1).join(',')").unwrap(),
            Value::Str("2,3".to_string())
        );
        // Function call/apply and Array.prototype.join on an array-like.
        assert_eq!(
            rt.eval("(function(x){return this.base+x;}).call({base:40}, 2)")
                .unwrap(),
            Value::Num(42.0)
        );
        assert_eq!(
            rt.eval("(function(a,b){return a-b;}).apply(null, [10, 4])")
                .unwrap(),
            Value::Num(6.0)
        );
        assert_eq!(
            rt.eval("Array.prototype.join.call({0:'x',1:'y',length:2}, '-')")
                .unwrap(),
            Value::Str("x-y".to_string())
        );
        // Function.prototype.apply.call, the form the DOM shim uses.
        assert_eq!(
            rt.eval("Function.prototype.apply.call(function(a,b){return a+b;}, null, [3,4])")
                .unwrap(),
            Value::Num(7.0)
        );
        // typeof reports functions, `in` checks properties, arguments is bound.
        assert_eq!(
            rt.eval("typeof function(){}").unwrap(),
            Value::Str("function".to_string())
        );
        assert_eq!(
            rt.eval("'a' in {a:1} && !('b' in {a:1})").unwrap(),
            Value::Bool(true)
        );
        assert_eq!(
            rt.eval("(function(){ return arguments.length + ':' + arguments[1]; })(7,'ok')")
                .unwrap(),
            Value::Str("2:ok".to_string())
        );
        // Bitwise and shift operators (base64 encoders in the XHR/WebSocket
        // shims rely on them).
        assert_eq!(
            rt.eval("(1 << 3) + (16 >> 2) + (240 & 15)").unwrap(),
            Value::Num(12.0)
        );
        assert_eq!(rt.eval("5 | 2").unwrap(), Value::Num(7.0));
        assert_eq!(rt.eval("6 ^ 3").unwrap(), Value::Num(5.0));
        assert_eq!(rt.eval("-16 >>> 28").unwrap(), Value::Num(15.0));
    }

    #[test]
    fn string_locale_compare_orders_case_insensitively() {
        let mut rt = Runtime::new();
        assert_eq!(rt.eval("'a'.localeCompare('a')").unwrap(), Value::Num(0.0));
        assert_eq!(rt.eval("'a'.localeCompare('B')").unwrap(), Value::Num(-1.0));
        assert_eq!(rt.eval("'B'.localeCompare('a')").unwrap(), Value::Num(1.0));
        assert_eq!(rt.eval("'10'.localeCompare('2')").unwrap(), Value::Num(-1.0));
        assert_eq!(
            rt.eval("'alpha'.localeCompare('beta')").unwrap(),
            Value::Num(-1.0)
        );
    }

    #[test]
    fn function_prototype_to_string_and_prototype_constructors() {
        let mut rt = Runtime::new();
        assert_eq!(
            rt.eval("Function.prototype.toString.call(Object)").unwrap(),
            Value::Str("function Object() { [native code] }".to_string())
        );
        assert_eq!(
            rt.eval("Function.prototype.toString.call(Array)").unwrap(),
            Value::Str("function Array() { [native code] }".to_string())
        );
        assert_eq!(
            rt.eval("Function.prototype.toString.call(function foo(){})")
                .unwrap(),
            Value::Str("function foo() { [code] }".to_string())
        );
        // jQuery's isPlainObject needs an own `constructor` on the prototype
        // and a native Function.prototype.toString distinct from user code.
        assert_eq!(
            rt.eval(
                "Object.prototype.hasOwnProperty('constructor')\n\
                 && Object.prototype.constructor === Object\n\
                 && Array.prototype.constructor === Array\n\
                 && Function.prototype.constructor === Function\n\
                 && String.prototype.constructor === String\n\
                 && Number.prototype.constructor === Number"
            )
            .unwrap(),
            Value::Bool(true)
        );
        assert_eq!(
            rt.eval(
                "var fnToString = Function.prototype.toString;\n\
                 fnToString.call(function Foo(){}) !== fnToString.call(Object)"
            )
            .unwrap(),
            Value::Bool(true)
        );
    }

    #[test]
    fn global_object_is_window_and_the_plain_object_shape_holds() {
        let mut rt = Runtime::new();
        assert_eq!(
            rt.eval("Object.prototype.toString.call(globalThis)")
                .unwrap(),
            Value::Str("[object Window]".to_string())
        );
        // The exact predicate jQuery.isPlainObject runs: an object literal is
        // plain, the window is not and a user-built constructor's instance is
        // not (jQuery UI's widget.extend deep-cloned `position.of = window` and
        // recursed through window.window forever without these — job 00000483).
        let script = "(function() {\n\
            var fnToString = Function.prototype.toString;\n\
            var hasOwn = Object.prototype.hasOwnProperty;\n\
            function isPlain(o) {\n\
              if (!o || Object.prototype.toString.call(o) !== '[object Object]') return false;\n\
              var p = Object.getPrototypeOf(o);\n\
              if (!p) return true;\n\
              var C = hasOwn.call(p, 'constructor') && p.constructor;\n\
              return typeof C === 'function' && fnToString.call(C) === fnToString.call(Object);\n\
            }\n\
            function Foo() {}\n\
            return [isPlain({}), isPlain(globalThis), isPlain([]), isPlain(new Foo())].join(',');\n\
          })()";
        assert_eq!(
            rt.eval(script).unwrap(),
            Value::Str("true,false,false,false".to_string())
        );
    }

    #[test]
    fn object_literal_accessors_methods_and_this_binding() {
        let mut rt = Runtime::new();
        rt.eval(
            "var o = {\n\
               first: 'ada',\n\
               get upper() { return this.first.toUpperCase(); },\n\
               set upper(v) { this.first = v.toLowerCase(); },\n\
               greet() { return 'hi ' + this.first; },\n\
               get: function () { return 'plain get'; }\n\
             };",
        )
        .unwrap();
        assert_eq!(
            rt.eval("o.upper").unwrap(),
            Value::Str("ADA".to_string()),
            "getter runs with the receiver as this"
        );
        assert_eq!(
            rt.eval("o.greet()").unwrap(),
            Value::Str("hi ada".to_string()),
            "method shorthand binds this"
        );
        rt.eval("o.upper = 'BOB';").unwrap();
        assert_eq!(rt.eval("o.first").unwrap(), Value::Str("bob".to_string()));
        assert_eq!(
            rt.eval("o.get()").unwrap(),
            Value::Str("plain get".to_string()),
            "a property named get still parses"
        );
        // `{ get: 1 }` and `{ get() {} }` are ordinary members, not accessors.
        assert_eq!(rt.eval("({ get: 7 }).get").unwrap(), Value::Num(7.0));
        assert_eq!(rt.eval("({ get() { return 8; } }).get()").unwrap(), Value::Num(8.0));
        assert_eq!(
            rt.eval("this === globalThis").unwrap(),
            Value::Bool(true),
            "top-level this is the global object"
        );
    }

    #[test]
    fn regex_literals_match_and_replace() {
        let mut rt = Runtime::new();
        // Literal regex, .test and .exec with a capture group.
        assert_eq!(rt.eval("/[A-Z]/.test('abC')").unwrap(), Value::Bool(true));
        assert_eq!(rt.eval("/[A-Z]/.test('abc')").unwrap(), Value::Bool(false));
        let matched = rt.eval("/([a-z]+)-(\\d+)/.exec('id-42')[2]").unwrap();
        assert_eq!(matched, Value::Str("42".to_string()));
        let source = rt.eval("/ab+/gi.source").unwrap();
        assert_eq!(source, Value::Str("ab+".to_string()));
        let flags = rt.eval("/ab+/gi.flags").unwrap();
        assert_eq!(flags, Value::Str("gi".to_string()));
        // The DOM shim replaces camelCase with data-meta spellings via a
        // callback and a global regex.
        let key = rt
            .eval("'fooBarBaz'.replace(/[A-Z]/g, function (ch) { return '-' + ch.toLowerCase(); })")
            .unwrap();
        assert_eq!(key, Value::Str("foo-bar-baz".to_string()));
        let meta = rt
            .eval("'data-foo-bar'.slice(5).replace(/-([a-z])/g, function (_m, ch) { return ch.toUpperCase(); })")
            .unwrap();
        assert_eq!(meta, Value::Str("fooBar".to_string()));
        // String replacement (first match) with capture expansion.
        let expanded = rt.eval("'a-b-c'.replace('b', '[$&]')").unwrap();
        assert_eq!(expanded, Value::Str("a-[b]-c".to_string()));
        let captures = rt.eval("'x=1'.replace(/(\\w+)=(\\d+)/, '$1:$2')").unwrap();
        assert_eq!(captures, Value::Str("x:1".to_string()));
        // The RegExp constructor and a non-looping zero-length global replace.
        let ctor = rt.eval("new RegExp('a+', 'i').test('BAA')").unwrap();
        assert_eq!(ctor, Value::Bool(true));
        let empty = rt.eval("'bbb'.replace(/a*/g, '-').length").unwrap();
        assert_eq!(empty, Value::Num(7.0));
    }

    #[test]
    fn string_to_string_and_value_of_return_the_string() {
        let mut rt = Runtime::new();
        assert_eq!(
            rt.eval("'abc'.toString()").unwrap(),
            Value::Str("abc".to_string())
        );
        assert_eq!(
            rt.eval("('x' + 1).valueOf()").unwrap(),
            Value::Str("x1".to_string())
        );
    }

    #[test]
    fn global_regexp_exec_and_test_advance_last_index() {
        let mut rt = Runtime::new();
        // persona_canvas.js scans SVG path data with `while ((m = re.exec(d)))`;
        // a global regex that never advances lastIndex spins until the budget
        // stops it (job 00000283).
        let out = rt
            .eval(
                "var re = /[-+]?(?:\\d*\\.\\d+|\\d+\\.?)(?:[eE][-+]?\\d+)?/g; \
                 var d = 'M 145.9 4.0'; var out = []; var m; \
                 while ((m = re.exec(d))) out.push(m[0] + '@' + m.index + ':' + re.lastIndex); \
                 out.join(',')",
            )
            .unwrap();
        assert_eq!(out, Value::Str("145.9@2:7,4.0@8:11".to_string()));
        assert_eq!(
            rt.eval("var g = /\\d+/g; g.exec('a12b345c') && g.lastIndex").unwrap(),
            Value::Num(3.0)
        );
        assert_eq!(
            rt.eval("g.exec('a12b345c')[0] + ':' + g.lastIndex").unwrap(),
            Value::Str("345:7".to_string())
        );
        assert_eq!(rt.eval("g.exec('a12b345c')").unwrap(), Value::Null);
        assert_eq!(rt.eval("g.lastIndex").unwrap(), Value::Num(0.0));
        // A non-global regex ignores and keeps lastIndex at 0.
        assert_eq!(
            rt.eval("var ng = /a/; ng.exec('ba') && ng.lastIndex").unwrap(),
            Value::Num(0.0)
        );
        // Sticky matches only at lastIndex.
        assert_eq!(
            rt.eval("var y = /a/y; y.lastIndex = 1; y.test('ba') + ':' + y.lastIndex").unwrap(),
            Value::Str("true:2".to_string())
        );
    }

    #[test]
    fn template_literals_interpolate_and_nest() {
        let mut rt = Runtime::new();
        let value = rt
            .eval("var who = 'world'; `hello ${who}!`")
            .unwrap();
        assert_eq!(value, Value::Str("hello world!".to_string()));
        let math = rt.eval("`${2 + 3} = ${'a' + 'b'}`").unwrap();
        assert_eq!(math, Value::Str("5 = ab".to_string()));
        rt.eval("var box = { name: 'jawn' };").unwrap();
        let prop = rt.eval("`<${box.name}>`").unwrap();
        assert_eq!(prop, Value::Str("<jawn>".to_string()));
        // Escaped delimiters are literal, and nested templates keep their own
        // interpolation.
        let escaped = rt.eval("`a\\`b \\${c}`").unwrap();
        assert_eq!(escaped, Value::Str("a`b ${c}".to_string()));
        let nested = rt.eval("`outer ${`inner ${1 + 1}`}`").unwrap();
        assert_eq!(nested, Value::Str("outer inner 2".to_string()));
        // A statement object literal inside an interpolation exercises brace
        // matching in the lexer.
        let brace = rt.eval("`${({ a: 1 }).a}`").unwrap();
        assert_eq!(brace, Value::Str("1".to_string()));
    }

    #[test]
    fn prototype_chain_methods_and_new_constructors() {
        let mut rt = Runtime::new();
        rt.eval("function Animal(){} Animal.prototype.speak=function(){ return 'ok'; }; var a=new Animal();").unwrap();
        let spoken = rt.eval("a.speak()").unwrap();
        assert_eq!(spoken, Value::Str("ok".to_string()));
        let created = rt.eval("var b=Object.create(Animal.prototype); b.speak()").unwrap();
        assert_eq!(created, Value::Str("ok".to_string()));
        // The default function prototype carries a constructor back-reference.
        let ctor = rt.eval("Animal.prototype.constructor === Animal").unwrap();
        assert_eq!(ctor, Value::Bool(true));
    }

    #[test]
    fn object_assign_string_and_array_builtins_for_shims() {
        let mut rt = Runtime::new();
        rt.eval("var target = { a: 1 }; Object.assign(target, { b: 2 }, { a: 3, c: 4 });")
            .unwrap();
        assert_eq!(rt.eval("target.a + target.b + target.c").unwrap(), Value::Num(9.0));
        rt.eval("var t2 = {}; Object.assign(t2, { x: 'y' });").unwrap();
        assert_eq!(rt.eval("t2.x").unwrap(), Value::Str("y".to_string()));

        assert_eq!(
            rt.eval("'abcdef'.substring(1, 4)").unwrap(),
            Value::Str("bcd".to_string())
        );
        assert_eq!(
            rt.eval("'abcdef'.substring(4, 1)").unwrap(),
            Value::Str("bcd".to_string()),
            "substring swaps reversed bounds"
        );
        assert_eq!(rt.eval("'A'.charCodeAt(0)").unwrap(), Value::Num(65.0));
        assert!(matches!(rt.eval("'A'.charCodeAt(5)").unwrap(), Value::Num(n) if n.is_nan()));
        assert_eq!(
            rt.eval("String.fromCharCode(65, 66, 67)").unwrap(),
            Value::Str("ABC".to_string())
        );
        assert_eq!(
            rt.eval("'abcabc'.lastIndexOf('b')").unwrap(),
            Value::Num(4.0)
        );
        assert_eq!(rt.eval("'abc'.lastIndexOf('z')").unwrap(), Value::Num(-1.0));

        assert_eq!(
            rt.eval("var arr = [3, 1, 2]; arr.sort(); arr.join(',')").unwrap(),
            Value::Str("1,2,3".to_string())
        );
        assert_eq!(
            rt.eval("var nums = [10, 2, 1]; nums.sort(function(a, b) { return a - b; }); nums.join(',')")
                .unwrap(),
            Value::Str("1,2,10".to_string())
        );
    }

    #[test]
    fn switch_matches_cases_falls_through_and_runs_default() {
        let mut rt = Runtime::new();
        rt.eval("var out = ''; var n = 2; switch (n) { case 1: out += 'a'; break; case 2: out += 'b'; case 3: out += 'c'; break; default: out += 'd'; }")
            .unwrap();
        assert_eq!(rt.eval("out").unwrap(), Value::Str("bc".to_string()));
        rt.eval("var other = ''; switch (9) { case 1: other = 'x'; break; default: other = 'fallback'; }")
            .unwrap();
        assert_eq!(rt.eval("other").unwrap(), Value::Str("fallback".to_string()));
        rt.eval("var idle = 'keep'; switch (7) { case 1: idle = 'no'; }")
            .unwrap();
        assert_eq!(rt.eval("idle").unwrap(), Value::Str("keep".to_string()));
        rt.eval("var label = ''; switch ('two') { case 'one': label = '1'; break; case 'two': label = '2'; break; }")
            .unwrap();
        assert_eq!(rt.eval("label").unwrap(), Value::Str("2".to_string()));
    }

    #[test]
    fn for_in_and_for_of_iterate_keys_and_values() {
        let mut rt = Runtime::new();
        rt.eval("var keys = ''; for (var k in { a: 1, b: 2 }) { keys += k; }")
            .unwrap();
        assert_eq!(rt.eval("keys").unwrap(), Value::Str("ab".to_string()));
        rt.eval("var sum = 0; for (var n of [1, 2, 3]) { sum += n; }")
            .unwrap();
        assert_eq!(rt.eval("sum").unwrap(), Value::Num(6.0));
        rt.eval("var chars = ''; for (var ch of 'abc') { chars += ch; }")
            .unwrap();
        assert_eq!(rt.eval("chars").unwrap(), Value::Str("abc".to_string()));
        rt.eval("var set = new Set([4, 5]); var total = 0; for (var s of set) { total += s; }")
            .unwrap();
        assert_eq!(rt.eval("total").unwrap(), Value::Num(9.0));
        rt.eval("var map = new Map([['x', 1], ['y', 2]]); var pair = ''; for (var e of map) { pair += e[0]; }")
            .unwrap();
        assert_eq!(rt.eval("pair").unwrap(), Value::Str("xy".to_string()));
        rt.eval("var stop = ''; for (var ch of 'abcd') { if (ch === 'c') { break; } stop += ch; }")
            .unwrap();
        assert_eq!(rt.eval("stop").unwrap(), Value::Str("ab".to_string()));
        rt.eval("var skip = ''; for (var n2 of [1, 2, 3]) { if (n2 === 2) { continue; } skip += n2; }")
            .unwrap();
        assert_eq!(rt.eval("skip").unwrap(), Value::Str("13".to_string()));
    }

    #[test]
    fn thrown_errors_carry_name_message_and_stack() {
        let mut rt = Runtime::new();
        let error = rt
            .eval("var e = new Error('boom'); e.name = 'RangeError'; e.stack = 'at line 2'; throw e;")
            .unwrap_err();
        assert_eq!(error.name, "RangeError");
        assert_eq!(error.message, "boom");
        assert_eq!(error.stack.as_deref(), Some("at line 2"));
        assert_eq!(format!("{error}"), "RangeError: boom");
        let plain = rt.eval("throw 'oops'").unwrap_err();
        assert_eq!(plain.name, "Error");
        assert_eq!(plain.message, "oops");
        assert_eq!(plain.stack, None);
    }

    #[test]
    fn promise_constructor_chains_and_combinators() {
        let mut rt = Runtime::new();
        rt.eval("var out = ''; new Promise(function (resolve) { resolve(41); }).then(function (v) { out += v + 1; });")
            .unwrap();
        rt.drain_jobs().unwrap();
        assert_eq!(rt.eval("out").unwrap(), Value::Str("42".to_string()));

        rt.eval("var chained = ''; Promise.resolve(2).then(function (v) { return v * 3; }).then(function (v) { chained += v; });")
            .unwrap();
        rt.drain_jobs().unwrap();
        assert_eq!(rt.eval("chained").unwrap(), Value::Str("6".to_string()));

        rt.eval("var caught = ''; Promise.reject('bad').catch(function (e) { caught += e; return 'ok'; }).then(function (v) { caught += v; });")
            .unwrap();
        rt.drain_jobs().unwrap();
        assert_eq!(rt.eval("caught").unwrap(), Value::Str("badok".to_string()));

        rt.eval("var fin = ''; Promise.resolve('v').finally(function () { fin += 'f'; }).then(function (v) { fin += v; });")
            .unwrap();
        rt.drain_jobs().unwrap();
        assert_eq!(rt.eval("fin").unwrap(), Value::Str("fv".to_string()));

        rt.eval("var all = ''; Promise.all([Promise.resolve(1), 2, Promise.resolve(3)]).then(function (vs) { all += vs.join('-'); });")
            .unwrap();
        rt.drain_jobs().unwrap();
        assert_eq!(rt.eval("all").unwrap(), Value::Str("1-2-3".to_string()));

        rt.eval("var raced = ''; Promise.race([Promise.resolve('first'), Promise.resolve('second')]).then(function (v) { raced += v; });")
            .unwrap();
        rt.drain_jobs().unwrap();
        assert_eq!(rt.eval("raced").unwrap(), Value::Str("first".to_string()));

        rt.eval("var settled = ''; Promise.allSettled([Promise.resolve(7), Promise.reject('x')]).then(function (rs) { settled += rs[0].status + ':' + rs[0].value + ',' + rs[1].status + ':' + rs[1].reason; });")
            .unwrap();
        rt.drain_jobs().unwrap();
        assert_eq!(
            rt.eval("settled").unwrap(),
            Value::Str("fulfilled:7,rejected:x".to_string())
        );

        assert!(matches!(
            rt.eval("Promise.resolve(1) instanceof Promise").unwrap(),
            Value::Bool(true)
        ));
    }

    #[test]
    fn unhandled_rejections_are_tracked_once_and_handled_ones_are_not() {
        let mut rt = Runtime::new();
        rt.eval("Promise.reject('boom');").unwrap();
        rt.drain_jobs().unwrap();
        assert_eq!(
            rt.take_unhandled_rejections(),
            vec!["boom".to_string()]
        );
        rt.drain_jobs().unwrap();
        assert!(
            rt.take_unhandled_rejections().is_empty(),
            "an unhandled rejection is reported once"
        );
        rt.eval("Promise.reject('handled').catch(function () {});")
            .unwrap();
        rt.drain_jobs().unwrap();
        assert!(rt.take_unhandled_rejections().is_empty());
        rt.eval("Promise.reject(new Error('bad'));").unwrap();
        rt.drain_jobs().unwrap();
        assert_eq!(
            rt.take_unhandled_rejections(),
            vec!["bad".to_string()]
        );
        rt.eval("Promise.reject('caught').then(function () {});")
            .unwrap();
        rt.drain_jobs().unwrap();
        assert_eq!(
            rt.take_unhandled_rejections(),
            vec!["caught".to_string()]
        );
    }

    #[test]
    fn arrow_functions_parse_expressions_blocks_and_lexical_this() {
        let mut rt = Runtime::new();
        assert_eq!(
            rt.eval("var add = (a, b) => a + b; add(2, 3)").unwrap(),
            Value::Num(5.0)
        );
        assert_eq!(
            rt.eval("var square = x => x * x; square(4)").unwrap(),
            Value::Num(16.0)
        );
        assert_eq!(
            rt.eval("var zero = () => 7; zero()").unwrap(),
            Value::Num(7.0)
        );
        rt.eval("var block = (n) => { var t = n * 2; return t + 1; };")
            .unwrap();
        assert_eq!(rt.eval("block(3)").unwrap(), Value::Num(7.0));
        rt.eval("var box = { v: 10, f: function () { var g = () => this.v + 1; return g(); } };")
            .unwrap();
        assert_eq!(rt.eval("box.f()").unwrap(), Value::Num(11.0));
        rt.eval("var outer = function () { var inner = () => arguments[0]; return inner('ignored'); };")
            .unwrap();
        assert_eq!(
            rt.eval("outer('arg')").unwrap(),
            Value::Str("arg".to_string())
        );
        rt.eval("var obj = { v: 2, f: function () { return (function () { return this.v; }).call({ v: 9 }); } };")
            .unwrap();
        assert_eq!(rt.eval("obj.f()").unwrap(), Value::Num(9.0));
    }

    #[test]
    fn destructuring_binds_arrays_objects_and_loop_targets() {
        let mut rt = Runtime::new();
        rt.eval("var [a, b] = [1, 2];").unwrap();
        assert_eq!(rt.eval("a + b").unwrap(), Value::Num(3.0));
        rt.eval("var { x, y: z } = { x: 4, y: 5 };").unwrap();
        assert_eq!(rt.eval("x * z").unwrap(), Value::Num(20.0));
        rt.eval("var [{ n }] = [{ n: 9 }];").unwrap();
        assert_eq!(rt.eval("n").unwrap(), Value::Num(9.0));
        rt.eval("var out = ''; for (const [k, v] of new Map([['a', 1], ['b', 2]])) { out += k + v; }")
            .unwrap();
        assert_eq!(rt.eval("out").unwrap(), Value::Str("a1b2".to_string()));
        rt.eval("let { missing } = {};").unwrap();
        assert_eq!(
            rt.eval("typeof missing").unwrap(),
            Value::Str("undefined".to_string())
        );
    }

    #[test]
    fn spread_expands_call_args_arrays_and_objects() {
        let mut rt = Runtime::new();
        assert_eq!(
            rt.eval("var add = (a, b, c) => a + b + c; add(...[1, 2, 3])")
                .unwrap(),
            Value::Num(6.0)
        );
        assert_eq!(
            rt.eval("var xs = [1, 2]; var ys = [0, ...xs, 3]; ys.join(',')")
                .unwrap(),
            Value::Str("0,1,2,3".to_string())
        );
        assert_eq!(
            rt.eval("var base = { a: 1, b: 2 }; var copy = { ...base, b: 9, c: 3 }; copy.a + copy.b + copy.c")
                .unwrap(),
            Value::Num(13.0)
        );
        assert_eq!(
            rt.eval("var chars = [...'ab']; chars.join('-')").unwrap(),
            Value::Str("a-b".to_string())
        );
        assert_eq!(
            rt.eval("var set = new Set([4, 5]); Math.max(...set)").unwrap(),
            Value::Num(5.0)
        );
        assert_eq!(
            rt.eval("var g = { get n() { return 7; } }; ({ ...g }).n")
                .unwrap(),
            Value::Num(7.0)
        );
    }

    #[test]
    fn seam_global_property_and_receiver_calls_work() {
        let mut rt = Runtime::new();
        rt.define_global("seed", Value::Num(4.0));
        assert_eq!(rt.get_global("seed"), Value::Num(4.0));
        rt.eval("var obj = { count: 1, bump: function (n) { this.count += n; return this.count; } };")
            .unwrap();
        let obj = rt.get_global("obj");
        assert_eq!(rt.get_property(&obj, "count").unwrap(), Value::Num(1.0));
        assert_eq!(
            rt.call_method(&obj, "bump", &[Value::Num(2.0)]).unwrap(),
            Value::Num(3.0)
        );
        assert_eq!(rt.get_property(&obj, "count").unwrap(), Value::Num(3.0));
        rt.set_property(&obj, "count", Value::Num(9.0)).unwrap();
        assert_eq!(rt.get_property(&obj, "count").unwrap(), Value::Num(9.0));
        let text = Value::Str("abc".to_string());
        assert_eq!(
            rt.call_method(&text, "toUpperCase", &[]).unwrap(),
            Value::Str("ABC".to_string())
        );
        let arr = rt.eval("[1, 2, 3]").unwrap();
        assert_eq!(
            rt.call_method(&arr, "join", &[Value::Str("-".to_string())])
                .unwrap(),
            Value::Str("1-2-3".to_string())
        );
        assert!(rt
            .set_property(&Value::Num(1.0), "x", Value::Num(2.0))
            .is_err());
    }

    #[test]
    fn heap_and_time_budgets_stop_runaway_scripts() {
        let mut rt = Runtime::new();
        let base = rt.heap_objects();
        assert!(base > 0);
        rt.set_max_heap_objects(base + 8);
        assert_eq!(rt.max_heap_objects(), base + 8);
        let error = rt
            .eval("for (var i = 0; i < 100; i++) { var o = { value: i }; }")
            .unwrap_err();
        assert!(
            error.message.contains("heap budget exceeded"),
            "{}",
            error.message
        );
        assert!(rt.heap_objects() >= base + 8);

        let mut rt = Runtime::new();
        rt.set_max_time_ms(1);
        assert_eq!(rt.max_time_ms(), 1);
        let error = rt.eval("while (true) {}").unwrap_err();
        assert!(
            error.message.contains("time budget exceeded"),
            "{}",
            error.message
        );
        rt.set_max_time_ms(0);
        assert_eq!(rt.max_time_ms(), 0);
        assert!(rt.features().contains(&"heap-budget"));
        assert!(rt.features().contains(&"time-budget"));
    }

    #[test]
    fn array_string_number_and_math_builtins_breadth() {
        let mut rt = Runtime::new();
        assert_eq!(
            rt.eval("[1, 2, 3, 4].reduce(function (a, b) { return a + b; }, 0)")
                .unwrap(),
            Value::Num(10.0)
        );
        assert_eq!(
            rt.eval("['a', 'b'].reduce(function (a, b) { return a + b; })")
                .unwrap(),
            Value::Str("ab".to_string())
        );
        assert_eq!(
            rt.eval("[1, 2].concat([3, 4], 5).join('-')").unwrap(),
            Value::Str("1-2-3-4-5".to_string())
        );
        assert_eq!(
            rt.eval("var r = [1, 2, 3]; r.reverse(); r.join(',')").unwrap(),
            Value::Str("3,2,1".to_string())
        );
        assert_eq!(
            rt.eval("[1, 2, 3].every(function (n) { return n > 0; })")
                .unwrap(),
            Value::Bool(true)
        );
        assert_eq!(
            rt.eval("[1, 2, 3].some(function (n) { return n > 5; })")
                .unwrap(),
            Value::Bool(false)
        );
        assert_eq!(
            rt.eval("[1, 2, 3].find(function (n) { return n > 1; })").unwrap(),
            Value::Num(2.0)
        );
        assert_eq!(
            rt.eval("[1, 2, 3].findIndex(function (n) { return n > 1; })")
                .unwrap(),
            Value::Num(1.0)
        );
        assert_eq!(
            rt.eval("[1, 2].includes(2) && ! [1, 2].includes(9)").unwrap(),
            Value::Bool(true)
        );
        assert_eq!(
            rt.eval("'hello world'.includes('world') && 'hello'.startsWith('he') && 'hello'.endsWith('lo')")
                .unwrap(),
            Value::Bool(true)
        );
        assert_eq!(
            rt.eval("'ab'.repeat(3)").unwrap(),
            Value::Str("ababab".to_string())
        );
        assert_eq!(
            rt.eval("'  x  '.trimStart() + '|' + '  x  '.trimEnd()")
                .unwrap(),
            Value::Str("x  |  x".to_string())
        );
        assert_eq!(
            rt.eval("'7'.padStart(3, '0') + '-' + '7'.padEnd(3, '0')")
                .unwrap(),
            Value::Str("007-700".to_string())
        );
        assert_eq!(
            rt.eval("Number.parseInt('0x10') + parseInt('42px') + parseInt('11', 2)")
                .unwrap(),
            Value::Num(61.0)
        );
        assert_eq!(
            rt.eval("parseFloat('3.5rem') + Number.parseFloat('1.5')")
                .unwrap(),
            Value::Num(5.0)
        );
        assert_eq!(
            rt.eval("Number.isNaN(NaN) && Number.isFinite(4) && !Number.isFinite(Infinity)")
                .unwrap(),
            Value::Bool(true)
        );
        assert_eq!(rt.eval("Math.sqrt(16)").unwrap(), Value::Num(4.0));
        assert_eq!(rt.eval("Math.pow(2, 5)").unwrap(), Value::Num(32.0));
        assert_eq!(
            rt.eval("Math.trunc(-2.9) + Math.sign(-3)").unwrap(),
            Value::Num(-3.0)
        );
        assert_eq!(
            rt.eval("Math.abs(Math.cos(0) - 1) < 0.0001 && Math.PI > 3")
                .unwrap(),
            Value::Bool(true)
        );
    }

    #[test]
    fn default_parameters_apply_for_missing_or_undefined_arguments() {
        let mut rt = Runtime::new();
        assert_eq!(
            rt.eval("function add(a, b = 2) { return a + b; } add(1)")
                .unwrap(),
            Value::Num(3.0)
        );
        assert_eq!(
            rt.eval("function add2(a, b = 2) { return a + b; } add2(1, 10)")
                .unwrap(),
            Value::Num(11.0)
        );
        assert_eq!(
            rt.eval("var f = (a = 3) => a * 2; f()").unwrap(),
            Value::Num(6.0)
        );
        assert_eq!(
            rt.eval("var g = (a, b = a + 1) => b; g(4)").unwrap(),
            Value::Num(5.0)
        );
        assert_eq!(
            rt.eval("function h(a = 7) { return a; } h(undefined)")
                .unwrap(),
            Value::Num(7.0)
        );
    }

    #[test]
    fn rest_parameters_collect_remaining_arguments() {
        let mut rt = Runtime::new();
        assert_eq!(
            rt.eval("function collect(first, ...rest) { return first + ':' + rest.join(','); } collect('a', 'b', 'c')")
                .unwrap(),
            Value::Str("a:b,c".to_string())
        );
        assert_eq!(
            rt.eval("function collect2(first, ...rest) { return rest.length; } collect2('a')")
                .unwrap(),
            Value::Num(0.0)
        );
        assert_eq!(
            rt.eval("var tail = (...xs) => xs.length; tail(1, 2, 3)")
                .unwrap(),
            Value::Num(3.0)
        );
        assert_eq!(
            rt.eval("function build(...xs) { return xs; } var built = build(1, 2); built[1]")
                .unwrap(),
            Value::Num(2.0)
        );
    }

    #[test]
    fn delete_removes_object_properties_and_array_elements() {
        let mut rt = Runtime::new();
        assert_eq!(
            rt.eval("var o = { a: 1, b: 2 }; var r1 = delete o.a; var r2 = delete o.missing; r1 && r2 && o.a === undefined && !('a' in o) && o.b === 2")
                .unwrap(),
            Value::Bool(true)
        );
        assert_eq!(
            rt.eval("var arr = [1, 2, 3]; var r = delete arr[1]; r && arr[1] === undefined && arr.length === 3 && arr[0] === 1 && arr[2] === 3")
                .unwrap(),
            Value::Bool(true)
        );
        assert_eq!(
            rt.eval("var declared = 1; delete declared").unwrap(),
            Value::Bool(false)
        );
        assert_eq!(rt.eval("delete (1 + 2)").unwrap(), Value::Bool(true));
    }

    #[test]
    fn function_bind_binds_this_and_partial_arguments() {
        let mut rt = Runtime::new();
        assert_eq!(
            rt.eval("function add(a, b) { return this.x + a + b; } var g = add.bind({ x: 10 }, 1); g(2)")
                .unwrap(),
            Value::Num(13.0)
        );
        assert_eq!(
            rt.eval("function name() { return this.name; } var g = name.bind({ name: 'Ada' }); var o = { name: 'Other', g: g }; o.g()")
                .unwrap(),
            Value::Str("Ada".to_string())
        );
        assert_eq!(
            rt.eval("function Point(x) { this.x = x; } var Bound = Point.bind(null, 5); var p = new Bound(); p.x")
                .unwrap(),
            Value::Num(5.0)
        );
        assert_eq!(
            rt.eval("try { (1).bind(null); 'no' } catch (e) { e.name }")
                .unwrap(),
            Value::Str("TypeError".to_string())
        );
    }

    #[test]
    fn error_subclasses_construct_and_inherit() {
        let mut rt = Runtime::new();
        assert_eq!(
            rt.eval("var e = new TypeError('bad'); e.name + ':' + e.message + ':' + (e instanceof TypeError) + ':' + (e instanceof Error)")
                .unwrap(),
            Value::Str("TypeError:bad:true:true".to_string())
        );
        assert_eq!(
            rt.eval("var r = new RangeError(); r.name + ':' + (r.message === '') + ':' + (r instanceof RangeError)")
                .unwrap(),
            Value::Str("RangeError:true:true".to_string())
        );
        assert_eq!(
            rt.eval("try { throw new SyntaxError('nope'); } catch (e) { e instanceof SyntaxError && e instanceof Error && e.name }")
                .unwrap(),
            Value::Str("SyntaxError".to_string())
        );
        assert_eq!(
            rt.eval("var errors = [ReferenceError, URIError, EvalError]; errors.length")
                .unwrap(),
            Value::Num(3.0)
        );
        let thrown = rt.eval("throw new TypeError('oops')").unwrap_err();
        assert_eq!(thrown.name, "TypeError");
        assert_eq!(thrown.message, "oops");
    }

    #[test]
    fn uri_functions_encode_and_decode_with_uri_error() {
        let mut rt = Runtime::new();
        assert_eq!(
            rt.eval("encodeURIComponent('a b/c?d=e&f')").unwrap(),
            Value::Str("a%20b%2Fc%3Fd%3De%26f".to_string())
        );
        assert_eq!(
            rt.eval("decodeURIComponent('a%20b%2Fc')").unwrap(),
            Value::Str("a b/c".to_string())
        );
        assert_eq!(
            rt.eval("encodeURI('https://x.test/a b?q=1&r=2')").unwrap(),
            Value::Str("https://x.test/a%20b?q=1&r=2".to_string())
        );
        assert_eq!(
            rt.eval("decodeURI('%3F%20')").unwrap(),
            Value::Str("%3F ".to_string())
        );
        assert_eq!(
            rt.eval("encodeURIComponent('é')").unwrap(),
            Value::Str("%C3%A9".to_string())
        );
        assert_eq!(
            rt.eval("decodeURIComponent('%C3%A9')").unwrap(),
            Value::Str("é".to_string())
        );
        assert_eq!(
            rt.eval("try { decodeURIComponent('%ZZ'); 'no' } catch (e) { e.name }")
                .unwrap(),
            Value::Str("URIError".to_string())
        );
    }

    #[test]
    fn do_while_runs_body_before_test_and_honors_break_continue() {
        let mut rt = Runtime::new();
        assert_eq!(
            rt.eval("var i = 0, sum = 0; do { sum += i; i++; } while (i < 4); sum")
                .unwrap(),
            Value::Num(6.0)
        );
        assert_eq!(
            rt.eval("var j = 0; do { j++; if (j === 2) continue; if (j === 4) break; } while (j < 10); j")
                .unwrap(),
            Value::Num(4.0)
        );
        assert_eq!(
            rt.eval("var once = 0; do { once++; } while (false); once")
                .unwrap(),
            Value::Num(1.0)
        );
    }

    #[test]
    fn object_prototype_methods_check_own_properties_and_tags() {
        let mut rt = Runtime::new();
        assert_eq!(
            rt.eval("var o = { a: 1 }; o.hasOwnProperty('a') && !o.hasOwnProperty('toString') && o.propertyIsEnumerable('a')")
                .unwrap(),
            Value::Bool(true)
        );
        assert_eq!(
            rt.eval("var child = Object.create({ inherited: 1 }); !child.hasOwnProperty('inherited') && child.inherited === 1")
                .unwrap(),
            Value::Bool(true)
        );
        assert_eq!(
            rt.eval("Object.prototype.isPrototypeOf(o) && Object.prototype.toString.call([]) === '[object Array]' && Object.prototype.toString.call(o) === '[object Object]'")
                .unwrap(),
            Value::Bool(true)
        );
        assert_eq!(
            rt.eval("function f() {} var value = { x: 1 }; value.valueOf() === value && Object.prototype.toString.call(f) === '[object Function]'")
                .unwrap(),
            Value::Bool(true)
        );
    }

    #[test]
    fn object_static_values_entries_from_entries_is_and_prototype() {
        let mut rt = Runtime::new();
        assert_eq!(
            rt.eval("var o = { a: 1, b: 2 }; Object.values(o).join(',') + ':' + Object.entries(o)[1][0]")
                .unwrap(),
            Value::Str("1,2:b".to_string())
        );
        assert_eq!(
            rt.eval("Object.fromEntries([['x', 3], ['y', 4]]).y")
                .unwrap(),
            Value::Num(4.0)
        );
        assert_eq!(
            rt.eval("Object.is(NaN, NaN) && !Object.is(0, -0) && Object.is('a', 'a')")
                .unwrap(),
            Value::Bool(true)
        );
        assert_eq!(
            rt.eval("var p = { inherited: true }; var child = {}; Object.setPrototypeOf(child, p); child.inherited && Object.getPrototypeOf(child) === p")
                .unwrap(),
            Value::Bool(true)
        );
    }

    #[test]
    fn string_match_search_and_substr_work() {
        let mut rt = Runtime::new();
        assert_eq!(
            rt.eval("var m = 'abc123def'.match(/\\d+/); m[0] + ':' + m.index")
                .unwrap(),
            Value::Str("123:3".to_string())
        );
        assert_eq!(
            rt.eval("'ab12cd34'.match(/\\d+/g).join(',')")
                .unwrap(),
            Value::Str("12,34".to_string())
        );
        assert_eq!(
            rt.eval("'abc'.match(/z/) === null && 'hello world'.search(/world/) === 6 && 'hello'.search(/z/) === -1")
                .unwrap(),
            Value::Bool(true)
        );
        assert_eq!(
            rt.eval("'abcdef'.substr(2, 3) + ':' + 'abcdef'.substr(-2)")
                .unwrap(),
            Value::Str("cde:ef".to_string())
        );
    }

    #[test]
    fn array_from_and_array_of_build_arrays() {
        let mut rt = Runtime::new();
        assert_eq!(
            rt.eval("Array.from('abc').join('-')")
                .unwrap(),
            Value::Str("a-b-c".to_string())
        );
        assert_eq!(
            rt.eval("Array.from([1, 2, 3], function (x) { return x * 2; }).join(',')")
                .unwrap(),
            Value::Str("2,4,6".to_string())
        );
        assert_eq!(
            rt.eval("Array.from({ length: 3, 0: 'x', 1: 'y', 2: 'z' }).join(',')")
                .unwrap(),
            Value::Str("x,y,z".to_string())
        );
        assert_eq!(
            rt.eval("Array.of(1, 2, 3).join(',') + ':' + Array.from(new Set([1, 2])).join(',')")
                .unwrap(),
            Value::Str("1,2,3:1,2".to_string())
        );
    }

    #[test]
    fn date_uses_the_configurable_clock_and_formats_iso() {
        let mut rt = Runtime::new();
        rt.set_clock_ms(1_700_000_000_000);
        assert_eq!(rt.clock_now_ms(), 1_700_000_000_000);
        assert_eq!(
            rt.eval("Date.now()").unwrap(),
            Value::Num(1_700_000_000_000.0)
        );
        assert_eq!(
            rt.eval("new Date().getTime() === Date.now() && typeof new Date(0) === 'object'")
                .unwrap(),
            Value::Bool(true)
        );
        assert_eq!(
            rt.eval("new Date(0).toISOString()")
                .unwrap(),
            Value::Str("1970-01-01T00:00:00.000Z".to_string())
        );
        assert_eq!(
            rt.eval("new Date('2020-02-29T12:34:56.789Z').getTime() === Date.UTC(2020, 1, 29, 12, 34, 56, 789)")
                .unwrap(),
            Value::Bool(true)
        );
        assert_eq!(
            rt.eval("Date.UTC(1970, 0, 1) === 0 && Date.parse('1970-01-02T00:00:00Z') === 86400000 && new Date(0).valueOf() === 0")
                .unwrap(),
            Value::Bool(true)
        );
        assert_eq!(
            rt.eval("Object.prototype.toString.call(new Date(0))")
                .unwrap(),
            Value::Str("[object Date]".to_string())
        );
        rt.clear_clock_ms();
        assert!(rt.clock_now_ms() > 0);
    }

    #[test]
    fn classes_support_methods_statics_getters_inheritance_and_super() {
        let mut rt = Runtime::new();
        assert_eq!(
            rt.eval("class Point { constructor(x, y) { this.x = x; this.y = y; } sum() { return this.x + this.y; } static zero() { return new Point(0, 0); } get mag() { return this.x * this.x + this.y * this.y; } set mag(v) { this.x = v; } } var p = new Point(3, 4); p.sum() + ':' + p.mag + ':' + Point.zero().sum() + ':' + (p instanceof Point)")
                .unwrap(),
            Value::Str("7:25:0:true".to_string())
        );
        assert_eq!(
            rt.eval("p.mag = 10; p.x")
                .unwrap(),
            Value::Num(10.0)
        );
        assert_eq!(
            rt.eval("class Base { constructor(x) { this.x = x; } value() { return this.x; } static kind() { return 'base'; } } class Child extends Base { constructor(x, y) { super(x); this.y = y; } value() { return super.value() + this.y; } static kind() { return 'child'; } } var c = new Child(2, 3); c.value() + ':' + (c instanceof Child) + ':' + (c instanceof Base) + ':' + Child.kind()")
                .unwrap(),
            Value::Str("5:true:true:child".to_string())
        );
        assert_eq!(
            rt.eval("class Wrapper extends Base {} new Wrapper(9).value()")
                .unwrap(),
            Value::Num(9.0)
        );
    }

    #[test]
    fn typed_arrays_and_data_view_share_buffers_and_bounds() {
        let mut rt = Runtime::new();
        assert_eq!(
            rt.eval("var b = new ArrayBuffer(8); b.byteLength")
                .unwrap(),
            Value::Num(8.0)
        );
        assert_eq!(
            rt.eval("var u = new Uint8Array(b); u[0] = 255; u[1] = 300; u[0] + ':' + u[1] + ':' + u.length + ':' + u.byteLength + ':' + u.byteOffset")
                .unwrap(),
            Value::Str("255:44:8:8:0".to_string())
        );
        assert_eq!(
            rt.eval("var i = new Int32Array(2); i[0] = -5; i[1] = 123456; i[0] + ':' + i[1] + ':' + i.byteLength")
                .unwrap(),
            Value::Str("-5:123456:8".to_string())
        );
        assert_eq!(
            rt.eval("var f = new Float64Array([1.5, 2.25]); f[0] + f[1]")
                .unwrap(),
            Value::Num(3.75)
        );
        assert_eq!(
            rt.eval("var s = u.subarray(0, 2); s[0] = 7; var c = u.slice(0, 2); c[0] = 9; u[0] + ':' + s[0] + ':' + c[0] + ':' + s.length")
                .unwrap(),
            Value::Str("7:7:9:2".to_string())
        );
        assert_eq!(
            rt.eval("var t = new Uint8Array(4); t.set([1, 2, 3], 1); t[0] + ':' + t[1] + ':' + t[2] + ':' + t[3]")
                .unwrap(),
            Value::Str("0:1:2:3".to_string())
        );
        assert_eq!(
            rt.eval("var dv = new DataView(b); dv.setUint8(0, 42); dv.setInt32(4, 16909060); dv.getUint8(0) + ':' + dv.getInt32(4) + ':' + dv.getUint8(4) + ':' + dv.getUint8(7)")
                .unwrap(),
            Value::Str("42:16909060:1:4".to_string())
        );
    }

    #[test]
    fn heap_bytes_accounting_and_mark_sweep_reclaim_unreachable_objects() {
        let mut rt = Runtime::new();
        rt.eval("for (var i = 0; i < 100; i++) { var temp = { value: 'x' + i }; }")
            .unwrap();
        let live = rt.heap_objects();
        let bytes = rt.heap_bytes();
        let reclaimed = rt.collect_garbage();
        assert!(reclaimed > 0, "reclaimed {reclaimed}");
        assert!(rt.heap_objects() < live);
        assert!(rt.heap_bytes() < bytes);
        assert_eq!(rt.gc_collections(), 1);
        assert!(rt.gc_reclaimed() >= reclaimed);

        rt.eval("var keep = { value: 42 }; for (var j = 0; j < 20; j++) { var drop = [j, j + 1]; }")
            .unwrap();
        rt.collect_garbage();
        assert_eq!(rt.eval("keep.value").unwrap(), Value::Num(42.0));

        let mut bounded = Runtime::new();
        bounded.set_max_heap_bytes(1024);
        let error = bounded
            .eval("for (var i = 0; i < 100; i++) { var s = 'xxxxxxxxxxxxxxxx'; var o = { a: s }; }")
            .unwrap_err();
        assert!(error.message.contains("heap bytes budget exceeded"), "{}", error.message);
    }

    #[test]
    fn numeric_literals_parse_all_radices_and_separators() {
        let mut rt = Runtime::new();
        assert_eq!(rt.eval("0x10").unwrap(), Value::Num(16.0));
        assert_eq!(rt.eval("0xDEAD_beef").unwrap(), Value::Num(3735928559.0));
        assert_eq!(rt.eval("0b101").unwrap(), Value::Num(5.0));
        assert_eq!(rt.eval("0o17").unwrap(), Value::Num(15.0));
        assert_eq!(rt.eval("1_000").unwrap(), Value::Num(1000.0));
        assert_eq!(rt.eval("1_000.5").unwrap(), Value::Num(1000.5));
        assert_eq!(rt.eval("1e1_0").unwrap(), Value::Num(1e10));
        assert!(rt.eval("0x").is_err());
        assert!(rt.eval("0b2").is_err());
        assert!(rt.eval("0o8").is_err());
        assert!(rt.eval("1_").is_err());
        assert!(rt.eval("1__0").is_err());
    }

    #[test]
    fn operator_and_expression_syntax_gaps_are_closed() {
        let mut rt = Runtime::new();
        assert_eq!(rt.eval("2 ** 3").unwrap(), Value::Num(8.0));
        assert_eq!(rt.eval("2 ** 3 ** 2").unwrap(), Value::Num(512.0));
        assert_eq!(rt.eval("var x = 2; x **= 3; x").unwrap(), Value::Num(8.0));
        assert_eq!(rt.eval("var x = 5; x &= 3; x").unwrap(), Value::Num(1.0));
        assert_eq!(rt.eval("var x = 4; x |= 1; x").unwrap(), Value::Num(5.0));
        assert_eq!(rt.eval("var x = 5; x ^= 3; x").unwrap(), Value::Num(6.0));
        assert_eq!(rt.eval("var x = 1; x <<= 4; x").unwrap(), Value::Num(16.0));
        assert_eq!(rt.eval("var x = 8; x >>= 1; x").unwrap(), Value::Num(4.0));
        assert_eq!(rt.eval("var x = -1; x >>>= 28; x").unwrap(), Value::Num(15.0));
        assert_eq!(rt.eval("var o = { a: { b: 2 } }; o?.a?.b").unwrap(), Value::Num(2.0));
        assert_eq!(rt.eval("var o = {}; o?.a?.b").unwrap(), Value::Undefined);
        assert_eq!(rt.eval("var o = [1, 2]; o?.[1]").unwrap(), Value::Num(2.0));
        assert_eq!(rt.eval("var f = null; f?.()").unwrap(), Value::Undefined);
        assert_eq!(rt.eval("var f = function () { return 7; }; f?.()").unwrap(), Value::Num(7.0));
        assert_eq!(rt.eval("var k = 'x'; var o = { [k]: 4 }; o.x").unwrap(), Value::Num(4.0));
        assert_eq!(rt.eval("var [a, ...b] = [1, 2, 3]; b.join('')").unwrap(), Value::Str("23".into()));
        assert_eq!(rt.eval("var { a, ...r } = { a: 1, b: 2, c: 3 }; r.b + r.c").unwrap(), Value::Num(5.0));
        assert_eq!(rt.eval("var { a = 9 } = {}; var [x = 8] = []; a + x").unwrap(), Value::Num(17.0));
    }

    #[test]
    fn math_random_and_math_breadth_work() {
        let mut rt = Runtime::new();
        let value = rt.eval("Math.random()").unwrap();
        match value {
            Value::Num(n) => assert!((0.0..1.0).contains(&n), "random {n}"),
            other => panic!("expected a number, got {other:?}"),
        }
        assert_eq!(rt.eval("Math.exp(0)").unwrap(), Value::Num(1.0));
        assert_eq!(rt.eval("Math.log2(8)").unwrap(), Value::Num(3.0));
        assert_eq!(rt.eval("Math.log10(100)").unwrap(), Value::Num(2.0));
        assert_eq!(rt.eval("Math.cbrt(8)").unwrap(), Value::Num(2.0));
        assert_eq!(rt.eval("Math.hypot(3, 4)").unwrap(), Value::Num(5.0));
        assert_eq!(rt.eval("Math.imul(3, 4)").unwrap(), Value::Num(12.0));
        assert_eq!(rt.eval("Math.clz32(1)").unwrap(), Value::Num(31.0));
        assert_eq!(rt.eval("Math.atan2(0, 1)").unwrap(), Value::Num(0.0));
        assert_eq!(rt.eval("Math.asin(0)").unwrap(), Value::Num(0.0));
        assert_eq!(rt.eval("Math.acos(1)").unwrap(), Value::Num(0.0));
        assert_eq!(rt.eval("Math.fround(1.5)").unwrap(), Value::Num(1.5));
        assert_eq!(rt.eval("Math.fround(1.1) === 1.1").unwrap(), Value::Bool(false));
        assert!(matches!(rt.eval("Math.E > 2 && Math.LN2 < 1").unwrap(), Value::Bool(true)));
        assert!(matches!(rt.eval("Math.SQRT2 > 1 && Math.LOG10E > 0").unwrap(), Value::Bool(true)));
        assert!(matches!(rt.eval("Math.random() !== Math.random()").unwrap(), Value::Bool(true)));
    }

    #[test]
    fn builtin_methods_and_instanceof_breadth_work() {
        let mut rt = Runtime::new();
        assert_eq!(rt.eval("[] instanceof Array").unwrap(), Value::Bool(true));
        assert_eq!(rt.eval("[1, 2, 3, 2].lastIndexOf(2)").unwrap(), Value::Num(3.0));
        assert_eq!(rt.eval("[1, [2, [3]]].flat(2).join('')").unwrap(), Value::Str("123".into()));
        assert_eq!(rt.eval("[1, 2].flatMap(function (x) { return [x, x]; }).join('')").unwrap(), Value::Str("1122".into()));
        assert_eq!(rt.eval("[1, 2, 3].findLast(function (x) { return x < 3; })").unwrap(), Value::Num(2.0));
        assert_eq!(rt.eval("[1, 2, 3].findLastIndex(function (x) { return x < 3; })").unwrap(), Value::Num(1.0));
        assert_eq!(rt.eval("'abc'.codePointAt(2)").unwrap(), Value::Num(99.0));
        assert_eq!(rt.eval("'a-b-c'.replaceAll('-', '_')").unwrap(), Value::Str("a_b_c".into()));
        assert_eq!(rt.eval("'a1b2'.matchAll(/\\d/g).length").unwrap(), Value::Num(2.0));
        assert_eq!(rt.eval("Number.isInteger(3) + ':' + Number.isInteger(3.5)").unwrap(), Value::Str("true:false".into()));
        assert_eq!(rt.eval("Number.isSafeInteger(3) + ':' + Number.isSafeInteger(1e20)").unwrap(), Value::Str("true:false".into()));
        assert_eq!(rt.eval("(1.2345).toFixed(2)").unwrap(), Value::Str("1.23".into()));
        assert_eq!(rt.eval("(255).toString(16)").unwrap(), Value::Str("ff".into()));
        assert_eq!(rt.eval("var o = Object.freeze({ a: 1 }); o.a = 2; o.a + ':' + Object.isFrozen(o)").unwrap(), Value::Str("1:true".into()));
        assert_eq!(rt.eval("var o = Object.seal({ a: 1 }); Object.isSealed(o) + ':' + Object.isExtensible(o)").unwrap(), Value::Str("true:false".into()));
        assert_eq!(rt.eval("var o = {}; Object.preventExtensions(o); Object.isExtensible(o)").unwrap(), Value::Bool(false));
        assert_eq!(rt.eval("function f(a, b) {} f.length + ':' + f.name").unwrap(), Value::Str("2:f".into()));
        assert_eq!(rt.eval("Object.hasOwn({ a: 1 }, 'a') + ':' + Object.hasOwn({ a: 1 }, 'b')").unwrap(), Value::Str("true:false".into()));
        assert_eq!(rt.eval("var ho = Object.create({ p: 1 }); ho.q = 2; Object.hasOwn(ho, 'p') + ':' + Object.hasOwn(ho, 'q')").unwrap(), Value::Str("false:true".into()));
        assert_eq!(rt.eval("Object.hasOwn([10, 20], '0') + ':' + Object.hasOwn('abc', '1')").unwrap(), Value::Str("true:true".into()));
        assert_eq!(rt.eval("var src = [1, 2, 3]; var rev = src.toReversed(); rev.join(',') + '|' + src.join(',')").unwrap(), Value::Str("3,2,1|1,2,3".into()));
        assert_eq!(rt.eval("var g = Object.groupBy([1, 2, 3, 4], function (x) { return x % 2 ? 'odd' : 'even'; }); g.odd.join(',') + '/' + g.even.join(',')").unwrap(), Value::Str("1,3/2,4".into()));
        assert_eq!(rt.eval("typeof new Error('x').stack").unwrap(), Value::Str("string".into()));
        assert_eq!(rt.eval("JSON.stringify({ a: 1, b: 2 }, ['a'])").unwrap(), Value::Str("{\"a\":1}".into()));
        assert_eq!(rt.eval("JSON.stringify({ a: 1 }, null, 2)").unwrap(), Value::Str("{\n  \"a\": 1\n}".into()));
    }

    #[test]
    fn parse_budgets_are_explicit_for_house_and_vendor_bundles() {
        let house = ParseOptions::house();
        let vendor = ParseOptions::vendor();
        assert!(house.max_tokens >= 250_000, "house cap {}", house.max_tokens);
        assert!(house.max_source_bytes >= 4_000_000);
        assert!(vendor.max_tokens < house.max_tokens);
        assert!(vendor.max_source_bytes < house.max_source_bytes);
        // A large but valid script parses under the house budget.
        let script = "var total = 0;\n".repeat(20_000);
        assert!(crate::parse(&script).is_ok(), "house script should parse");
        // A script past the explicit vendor cap is refused with an actionable message.
        let options = ParseOptions {
            max_tokens: 10,
            ..ParseOptions::house()
        };
        let error = parse_with_options("var a = 1; var b = 2; var c = 3;", &options).unwrap_err();
        assert!(error.message.contains("tokens, limit 10"), "{}", error.message);
        assert!(error.message.contains("raise the script budget"), "{}", error.message);
    }

    #[test]
    fn destructuring_parameters_bind_objects_and_arrays() {
        let mut rt = Runtime::new();
        assert_eq!(
            rt.eval("function nameOf({ name }) { return name; } nameOf({ name: 'Ada' })")
                .unwrap(),
            Value::Str("Ada".to_string())
        );
        assert_eq!(
            rt.eval("function pair([a, b]) { return a + b; } pair([2, 3])")
                .unwrap(),
            Value::Num(5.0)
        );
        assert_eq!(
            rt.eval("var f = ({ x, y: z } = { x: 1, y: 2 }) => x + z; f()")
                .unwrap(),
            Value::Num(3.0)
        );
        assert_eq!(
            rt.eval("function nested({ a: [b] }) { return b; } nested({ a: [9] })")
                .unwrap(),
            Value::Num(9.0)
        );
    }

    #[test]
    fn async_functions_await_values_and_propagate_rejections() {
        let mut rt = Runtime::new();
        rt.eval(
            "var out = ''; async function add(a) { var b = await Promise.resolve(2); return a + b; } add(3).then(function (v) { out = 'sum' + v; });",
        )
        .unwrap();
        rt.drain_jobs().unwrap();
        assert_eq!(rt.eval("out").unwrap(), Value::Str("sum5".into()));

        rt.eval(
            "var err = ''; async function bad() { await Promise.reject('boom'); return 'no'; } bad().catch(function (e) { err = e; });",
        )
        .unwrap();
        rt.drain_jobs().unwrap();
        assert_eq!(rt.eval("err").unwrap(), Value::Str("boom".into()));

        rt.eval(
            "var caught = ''; async function guarded() { try { await Promise.reject('x'); return 'no'; } catch (e) { return 'caught:' + e; } } guarded().then(function (v) { caught = v; });",
        )
        .unwrap();
        rt.drain_jobs().unwrap();
        assert_eq!(rt.eval("caught").unwrap(), Value::Str("caught:x".into()));

        rt.eval(
            "var arrowOut = 0; var af = async (x) => (await Promise.resolve(x)) + 1; af(4).then(function (v) { arrowOut = v; });",
        )
        .unwrap();
        rt.drain_jobs().unwrap();
        assert_eq!(rt.eval("arrowOut").unwrap(), Value::Num(5.0));

        rt.eval(
            "var flow = ''; async function branch(flag) { var v = flag ? await Promise.resolve('y') : 'n'; return v; } branch(true).then(function (v) { flow = v; });",
        )
        .unwrap();
        rt.drain_jobs().unwrap();
        assert_eq!(rt.eval("flow").unwrap(), Value::Str("y".into()));
    }

    #[test]
    fn async_await_suspends_until_a_later_host_turn() {
        let mut rt = Runtime::new();
        rt.eval(
            "var order = ''; var release; var releaseBad; var result; var err; \
             async function wait() { order += 'a'; var v = await new Promise(function (resolve) { release = resolve; }); order += 'b'; return v + 1; } \
             async function rejected() { try { await new Promise(function (resolve, reject) { releaseBad = reject; }); } catch (e) { err = e; } } \
             var pending = wait(); pending.then(function (v) { result = v; }); rejected(); order += 'z';",
        )
        .unwrap();
        // Ran synchronously to the first await; the await did not drain or throw.
        assert_eq!(rt.eval("order").unwrap(), Value::Str("az".into()));
        assert_eq!(rt.eval("typeof result").unwrap(), Value::Str("undefined".into()));
        rt.drain_jobs().unwrap();
        assert_eq!(rt.eval("order").unwrap(), Value::Str("az".into()));
        // The pending promise settles on a later turn, then the drain resumes it.
        rt.eval("release(41)").unwrap();
        assert_eq!(rt.eval("order").unwrap(), Value::Str("az".into()));
        rt.drain_jobs().unwrap();
        assert_eq!(rt.eval("order").unwrap(), Value::Str("azb".into()));
        assert_eq!(rt.eval("result").unwrap(), Value::Num(42.0));
        rt.eval("releaseBad('nope')").unwrap();
        rt.drain_jobs().unwrap();
        assert_eq!(rt.eval("err").unwrap(), Value::Str("nope".into()));
    }

    #[test]
    fn async_await_in_loops_and_budgets_across_turns() {
        let mut rt = Runtime::new();
        rt.eval(
            "var count = 0; var total; async function sum() { for (var i = 0; i < 3; i++) { count += await Promise.resolve(1); } return count; } sum().then(function (v) { total = v; });",
        )
        .unwrap();
        rt.drain_jobs().unwrap();
        assert_eq!(rt.eval("total").unwrap(), Value::Num(3.0));

        let mut rt = Runtime::new();
        rt.eval(
            "var go; async function spin() { await new Promise(function (resolve) { go = resolve; }); while (true) { await Promise.resolve(1); } } spin();",
        )
        .unwrap();
        rt.set_max_steps(800);
        rt.eval("go(1)").unwrap();
        let error = rt.drain_jobs().unwrap_err();
        assert!(
            error.message.contains("instruction budget"),
            "expected an instruction-budget stop, got {}",
            error.message
        );
    }

    #[test]
    fn generators_yield_next_return_and_throw_flow() {
        let mut rt = Runtime::new();
        rt.eval("function* seq() { var x = yield 1; yield x + 1; return 99; } var g = seq();")
            .unwrap();
        assert_eq!(
            rt.eval("var a = g.next(); a.value + ':' + a.done").unwrap(),
            Value::Str("1:false".into())
        );
        assert_eq!(
            rt.eval("var b = g.next(10); b.value + ':' + b.done").unwrap(),
            Value::Str("11:false".into())
        );
        assert_eq!(
            rt.eval("var c = g.next(); c.value + ':' + c.done").unwrap(),
            Value::Str("99:true".into())
        );
        assert_eq!(
            rt.eval("var d = g.next(); d.value + ':' + d.done").unwrap(),
            Value::Str("undefined:true".into())
        );

        assert_eq!(
            rt.eval(
                "function* range(n) { for (var i = 0; i < n; i++) { yield i * 2; } } \
                 var it = range(3); var vals = []; for (var r = it.next(); !r.done; r = it.next()) vals.push(r.value); vals.join(',')"
            )
            .unwrap(),
            Value::Str("0,2,4".into())
        );

        rt.eval(
            "var fin = ''; function* guarded() { try { yield 1; yield 2; } finally { fin = 'done'; } } var h = guarded(); var h1 = h.next(); var h2 = h.return(7);",
        )
        .unwrap();
        assert_eq!(
            rt.eval("h1.value + ':' + h1.done").unwrap(),
            Value::Str("1:false".into())
        );
        assert_eq!(
            rt.eval("h2.value + ':' + h2.done + ':' + fin").unwrap(),
            Value::Str("7:true:done".into())
        );
        assert_eq!(
            rt.eval("var h3 = h.next(); h3.value + ':' + h3.done").unwrap(),
            Value::Str("undefined:true".into())
        );

        rt.eval(
            "function* catchIt() { try { yield 'a'; } catch (e) { yield 'caught:' + e; } return 'end'; } var k = catchIt(); var k1 = k.next(); var k2 = k.throw('x'); var k3 = k.next();",
        )
        .unwrap();
        assert_eq!(
            rt.eval("k1.value + ':' + k1.done").unwrap(),
            Value::Str("a:false".into())
        );
        assert_eq!(
            rt.eval("k2.value + ':' + k2.done").unwrap(),
            Value::Str("caught:x:false".into())
        );
        assert_eq!(
            rt.eval("k3.value + ':' + k3.done").unwrap(),
            Value::Str("end:true".into())
        );

        rt.eval("function* boom() { yield 1; } var b = boom(); b.next();")
            .unwrap();
        let error = rt.eval("b.throw('bad')").unwrap_err();
        assert!(error.message.contains("bad"), "{}", error.message);
        assert_eq!(
            rt.eval("var b2 = b.next(); b2.value + ':' + b2.done").unwrap(),
            Value::Str("undefined:true".into())
        );
    }

    #[test]
    fn generator_loop_budget_is_enforced_across_next_calls() {
        let mut rt = Runtime::new();
        rt.eval("function* spin() { yield 1; while (true) { } } var s = spin(); s.next();")
            .unwrap();
        rt.set_max_steps(500);
        let error = rt.eval("s.next()").unwrap_err();
        assert!(
            error.message.contains("instruction budget"),
            "expected an instruction-budget stop, got {}",
            error.message
        );
    }

    #[test]
    fn async_suspend_covers_expression_and_control_forms() {
        let mut rt = Runtime::new();
        rt.eval(
            "var out = ''; async function forms() { \
             var a = [await Promise.resolve(1), 2]; \
             var o = { k: await Promise.resolve(3), ['x' + (await Promise.resolve(4))]: 5 }; \
             var t = `v=${await Promise.resolve(6)}`; \
             var m = (await Promise.resolve({ f: function (v) { return v + 1; } })).f(await Promise.resolve(7)); \
             var r = 0; r += await Promise.resolve(2); r *= await Promise.resolve(3); r++; \
             var s = false; s = false || (await Promise.resolve('or')); \
             var cond = (await Promise.resolve(true)) ? 'yes' : await Promise.resolve('no'); \
             switch (await Promise.resolve(2)) { case 1: out += 'bad'; break; case 2: out += 'two'; break; } \
             while (await Promise.resolve(r > 0)) { r = -1; out += 'w'; } \
             try { await Promise.reject('e'); } catch (err) { out += ':' + err; } finally { out += ':fin'; } \
             return a.join(',') + ':' + o.k + ':' + o.x4 + ':' + t + ':' + m + ':' + r + ':' + s + ':' + cond; } \
             var res; forms().then(function (v) { res = v; });",
        )
        .unwrap();
        rt.drain_jobs().unwrap();
        assert_eq!(
            rt.eval("out").unwrap(),
            Value::Str("twow:e:fin".into())
        );
        assert_eq!(
            rt.eval("res").unwrap(),
            Value::Str("1,2:3:5:v=6:8:-1:or:yes".into())
        );
    }

    #[test]
    fn generators_yield_in_expressions_and_collections() {
        let mut rt = Runtime::new();
        rt.eval(
            "function* g() { var y = (yield 1) + (yield 2); return y; } var it = g(); var a = it.next(); var b = it.next(10); var c = it.next(20);",
        )
        .unwrap();
        assert_eq!(rt.eval("a.value + ':' + a.done").unwrap(), Value::Str("1:false".into()));
        assert_eq!(rt.eval("b.value + ':' + b.done").unwrap(), Value::Str("2:false".into()));
        assert_eq!(rt.eval("c.value + ':' + c.done").unwrap(), Value::Str("30:true".into()));

        rt.eval(
            "function* h() { var a = [yield 1, yield 2]; var o = { x: yield 3 }; return a.join('') + ':' + o.x; } var ih = h(); ih.next(); var h2 = ih.next('a'); var h3 = ih.next('b'); var h4 = ih.next('z');",
        )
        .unwrap();
        assert_eq!(rt.eval("h2.value + ':' + h2.done").unwrap(), Value::Str("2:false".into()));
        assert_eq!(rt.eval("h3.value + ':' + h3.done").unwrap(), Value::Str("3:false".into()));
        assert_eq!(rt.eval("h4.value + ':' + h4.done").unwrap(), Value::Str("ab:z:true".into()));
    }

    #[test]
    fn yield_star_delegates_values_return_and_throw() {
        let mut rt = Runtime::new();
        rt.eval(
            "function* inner() { var x = yield 1; yield x + 2; return 'innerdone'; } function* outer() { var r = yield* inner(); yield 'after:' + r; return 'outerdone'; } var it = outer();",
        )
        .unwrap();
        assert_eq!(rt.eval("var a = it.next(); a.value + ':' + a.done").unwrap(), Value::Str("1:false".into()));
        assert_eq!(rt.eval("var b = it.next(10); b.value + ':' + b.done").unwrap(), Value::Str("12:false".into()));
        assert_eq!(rt.eval("var c = it.next(); c.value + ':' + c.done").unwrap(), Value::Str("after:innerdone:false".into()));
        assert_eq!(rt.eval("var d = it.next(); d.value + ':' + d.done").unwrap(), Value::Str("outerdone:true".into()));

        rt.eval("function* arr() { var r = yield* [1, 2]; return 'ret:' + r; } var ai = arr();")
            .unwrap();
        assert_eq!(rt.eval("var a1 = ai.next(); a1.value + ':' + a1.done").unwrap(), Value::Str("1:false".into()));
        assert_eq!(rt.eval("var a2 = ai.next(); a2.value + ':' + a2.done").unwrap(), Value::Str("2:false".into()));
        assert_eq!(rt.eval("var a3 = ai.next(); a3.value + ':' + a3.done").unwrap(), Value::Str("ret:undefined:true".into()));

        rt.eval(
            "var fin = ''; function* guarded() { try { yield 1; yield 2; } finally { fin = 'done'; } } function* og() { yield* guarded(); yield 'never'; } var gi = og();",
        )
        .unwrap();
        assert_eq!(rt.eval("var g1 = gi.next(); g1.value + ':' + g1.done").unwrap(), Value::Str("1:false".into()));
        assert_eq!(rt.eval("var g2 = gi.return(9); g2.value + ':' + g2.done + ':' + fin").unwrap(), Value::Str("9:true:done".into()));
        assert_eq!(rt.eval("var g3 = gi.next(); g3.value + ':' + g3.done").unwrap(), Value::Str("undefined:true".into()));

        rt.eval(
            "function* catcher() { try { yield 'a'; } catch (e) { yield 'caught:' + e; } return 'iend'; } function* oc() { var r = yield* catcher(); yield 'after:' + r; } var ci = oc();",
        )
        .unwrap();
        assert_eq!(rt.eval("var c1 = ci.next(); c1.value + ':' + c1.done").unwrap(), Value::Str("a:false".into()));
        assert_eq!(rt.eval("var c2 = ci.throw('X'); c2.value + ':' + c2.done").unwrap(), Value::Str("caught:X:false".into()));
        assert_eq!(rt.eval("var c3 = ci.next(); c3.value + ':' + c3.done").unwrap(), Value::Str("after:iend:false".into()));
        assert_eq!(rt.eval("var c4 = ci.next(); c4.value + ':' + c4.done").unwrap(), Value::Str("undefined:true".into()));
    }

    #[test]
    fn async_generators_await_yield_and_return_promises() {
        let mut rt = Runtime::new();
        rt.eval(
            "var log = ''; var release; async function* ag() { var a = await Promise.resolve(1); yield a; var b = await new Promise(function (resolve) { release = resolve; }); yield b * 2; return 'end'; } var g = ag(); g.next().then(function (r) { log += r.value + ':' + r.done + ';'; return g.next(); }).then(function (r) { log += r.value + ':' + r.done + ';'; return g.next(); }).then(function (r) { log += r.value + ':' + r.done + ';'; });",
        )
        .unwrap();
        rt.drain_jobs().unwrap();
        assert_eq!(rt.eval("log").unwrap(), Value::Str("1:false;".into()));
        rt.eval("release(5)").unwrap();
        rt.drain_jobs().unwrap();
        assert_eq!(
            rt.eval("log").unwrap(),
            Value::Str("1:false;10:false;end:true;".into())
        );

        rt.eval(
            "var pv = ''; async function* pg() { yield Promise.resolve(5); } pg().next().then(function (r) { pv = r.value + ':' + r.done; });",
        )
        .unwrap();
        rt.drain_jobs().unwrap();
        assert_eq!(rt.eval("pv").unwrap(), Value::Str("5:false".into()));

        rt.eval(
            "var fin = ''; var outR = ''; async function* rg() { try { yield 1; } finally { fin = 'done'; } } var rgi = rg(); rgi.next().then(function (r) { outR += r.value + ':' + r.done + ';'; return rgi.return(7); }).then(function (r) { outR += r.value + ':' + r.done + ':' + fin; });",
        )
        .unwrap();
        rt.drain_jobs().unwrap();
        assert_eq!(rt.eval("outR").unwrap(), Value::Str("1:false;7:true:done".into()));

        rt.eval(
            "var tlog = ''; async function* tg() { try { yield 'a'; } catch (e) { yield 'caught:' + e; } return 'tend'; } var tgi = tg(); tgi.next().then(function (r) { tlog += r.value + ':' + r.done + ';'; return tgi.throw('X'); }).then(function (r) { tlog += r.value + ':' + r.done + ';'; return tgi.next(); }).then(function (r) { tlog += r.value + ':' + r.done + ';'; });",
        )
        .unwrap();
        rt.drain_jobs().unwrap();
        assert_eq!(
            rt.eval("tlog").unwrap(),
            Value::Str("a:false;caught:X:false;tend:true;".into())
        );

        rt.eval(
            "var berr = ''; async function* bg() { yield 1; throw new Error('boom'); } var bgi = bg(); bgi.next().then(function (r) { return bgi.next(); }).then(function () { berr = 'no'; }, function (e) { berr = e.message; });",
        )
        .unwrap();
        rt.drain_jobs().unwrap();
        assert_eq!(rt.eval("berr").unwrap(), Value::Str("boom".into()));
    }

    #[test]
    fn async_generator_yield_star_delegation_and_budget() {
        let mut rt = Runtime::new();
        rt.eval(
            "var l2 = ''; var rel2; async function* gi() { yield await Promise.resolve(1); var v = await new Promise(function (r) { rel2 = r; }); yield v; return 'id'; } async function* go() { var r = yield* gi(); return 'got:' + r; } var ggo = go(); ggo.next().then(function (r) { l2 += r.value + ':' + r.done + ';'; return ggo.next(); }).then(function (r) { l2 += r.value + ':' + r.done + ';'; return ggo.next(); }).then(function (r) { l2 += r.value + ':' + r.done + ';'; });",
        )
        .unwrap();
        rt.drain_jobs().unwrap();
        assert_eq!(rt.eval("l2").unwrap(), Value::Str("1:false;".into()));
        rt.eval("rel2(7)").unwrap();
        rt.drain_jobs().unwrap();
        assert_eq!(
            rt.eval("l2").unwrap(),
            Value::Str("1:false;7:false;got:id:true;".into())
        );

        let mut rt = Runtime::new();
        rt.eval("async function* spin() { yield 1; while (true) { } } var sp = spin(); sp.next();")
            .unwrap();
        rt.set_max_steps(500);
        let error = rt.eval("sp.next()").unwrap_err();
        assert!(
            error.message.contains("instruction budget"),
            "expected an instruction-budget stop, got {}",
            error.message
        );
    }

    #[test]
    fn for_await_iterates_async_generators_and_async_iterables() {
        let mut rt = Runtime::new();
        rt.eval(
            "var out = '';\n\
             async function* ag() { yield await Promise.resolve(1); yield 2; }\n\
             async function runGen() { for await (const v of ag()) { out += v; } return out; }\n\
             globalThis.genPromise = runGen();",
        )
        .unwrap();
        rt.drain_jobs().unwrap();
        assert_eq!(rt.eval("out").unwrap(), Value::Str("12".into()));
        assert_eq!(
            rt.eval("var g2 = ag(); g2[Symbol.asyncIterator]() === g2")
                .unwrap(),
            Value::Bool(true)
        );

        rt.eval(
            "var customOut = '';\n\
             var custom = { [Symbol.asyncIterator]: function () { var i = 0; return { next: function () { i++; if (i <= 2) { return Promise.resolve({ value: 'c' + i, done: false }); } return Promise.resolve({ value: undefined, done: true }); } }; } };\n\
             var syncGen = function* () { yield 4; yield 5; };\n\
             async function runCustom() { for await (const v of custom) { customOut += v; } for await (const v of [Promise.resolve(6), 7]) { customOut += v; } for await (const v of syncGen()) { customOut += v; } return customOut; }\n\
             globalThis.customPromise = runCustom();",
        )
        .unwrap();
        rt.drain_jobs().unwrap();
        assert_eq!(
            rt.eval("customOut").unwrap(),
            Value::Str("c1c26745".into())
        );

        rt.eval(
            "var waits = '';\n\
             var release;\n\
             var slow = { [Symbol.asyncIterator]: function () { var i = 0; return { next: function () { i++; if (i === 1) { return new Promise(function (r) { release = r; }); } return Promise.resolve({ value: 'done', done: true }); } }; } };\n\
             async function runSlow() { for await (const v of slow) { waits += v; } }\n\
             globalThis.slowPromise = runSlow();",
        )
        .unwrap();
        rt.drain_jobs().unwrap();
        assert_eq!(rt.eval("waits").unwrap(), Value::Str("".into()));
        rt.eval("release({ value: 'r1', done: false })").unwrap();
        rt.drain_jobs().unwrap();
        assert_eq!(rt.eval("waits").unwrap(), Value::Str("r1".into()));
        rt.eval("release({ value: 'r2', done: true })").unwrap();
        rt.drain_jobs().unwrap();
        assert_eq!(rt.eval("waits").unwrap(), Value::Str("r1".into()));
    }

    #[test]
    fn for_await_closes_iterator_on_break_throw_and_return() {
        let mut rt = Runtime::new();
        rt.eval(
            "var closed = [];\n\
             function makeIter(tag) { return { [Symbol.asyncIterator]: function () { var i = 0; return { next: function () { i++; return Promise.resolve(i <= 3 ? { value: i, done: false } : { value: undefined, done: true }); }, return: function () { closed.push(tag); return Promise.resolve({ value: undefined, done: true }); } }; } }; }\n\
             var broke = '';\n\
             async function runBreak() { for await (const v of makeIter('break')) { broke += v; if (v === 2) { break; } } }\n\
             globalThis.breakPromise = runBreak();",
        )
        .unwrap();
        rt.drain_jobs().unwrap();
        assert_eq!(rt.eval("broke").unwrap(), Value::Str("12".into()));
        assert_eq!(
            rt.eval("closed.join(',')").unwrap(),
            Value::Str("break".into())
        );

        rt.eval(
            "var caught = '';\n\
             async function runThrow() { try { for await (const v of makeIter('throw')) { throw new Error('stop'); } } catch (e) { caught = e.message; } }\n\
             globalThis.throwPromise = runThrow();",
        )
        .unwrap();
        rt.drain_jobs().unwrap();
        assert_eq!(rt.eval("caught").unwrap(), Value::Str("stop".into()));
        assert_eq!(
            rt.eval("closed.join(',')").unwrap(),
            Value::Str("break,throw".into())
        );

        rt.eval(
            "var ret = '';\n\
             async function inner() { for await (const v of makeIter('return')) { return 'early:' + v; } }\n\
             globalThis.returnPromise = inner().then(function (v) { ret = v; });",
        )
        .unwrap();
        rt.drain_jobs().unwrap();
        assert_eq!(rt.eval("ret").unwrap(), Value::Str("early:1".into()));
        assert_eq!(
            rt.eval("closed.join(',')").unwrap(),
            Value::Str("break,throw,return".into())
        );
    }

    #[test]
    fn for_await_parses_only_in_async_and_honours_budgets() {
        let mut rt = Runtime::new();
        let outside = rt.eval("for await (const x of [1]) {}").unwrap_err();
        assert!(
            outside.message.contains("only valid inside an async function"),
            "{}",
            outside.message
        );
        let bad = rt
            .eval("async function bad() { for await (const x in [1]) {} }")
            .unwrap_err();
        assert!(
            bad.message.contains("must iterate with `of`"),
            "{}",
            bad.message
        );

        let mut rt = Runtime::new();
        rt.eval(
            "var spin = { [Symbol.asyncIterator]: function () { return { next: function () { return Promise.resolve({ value: 1, done: false }); } }; } };\n\
             async function forever() { for await (const v of spin) {} }\n\
             globalThis.foreverPromise = forever();",
        )
        .unwrap();
        rt.set_max_steps(500);
        let error = rt.drain_jobs().unwrap_err();
        assert!(
            error.message.contains("instruction budget"),
            "expected an instruction-budget stop, got {}",
            error.message
        );
    }

    #[test]
    fn class_async_fields_expressions_and_generator_syntax() {
        let mut rt = Runtime::new();
        rt.eval(
            "class A { x = 1; #y = 2; async total() { return this.x + this.#y; } static s = 3; *items() { yield 1; } } var a = new A();",
        )
        .unwrap();
        rt.eval("var total = 0; a.total().then(function (v) { total = v; });")
            .unwrap();
        rt.drain_jobs().unwrap();
        assert_eq!(rt.eval("total").unwrap(), Value::Num(3.0));
        assert_eq!(rt.eval("A.s").unwrap(), Value::Num(3.0));
        assert_eq!(
            rt.eval("typeof a.items").unwrap(),
            Value::Str("function".into())
        );
        assert_eq!(
            rt.eval("var B = class C { m() { return 7; } }; new B().m()").unwrap(),
            Value::Num(7.0)
        );
        assert_eq!(
            rt.eval("function* g() { yield 1; } typeof g").unwrap(),
            Value::Str("function".into())
        );
        assert_eq!(
            rt.eval("var o = { async m() { return await Promise.resolve(9); } }; typeof o.m")
                .unwrap(),
            Value::Str("function".into())
        );
        assert_eq!(
            rt.eval("var n = 0; outer: for (;;) { n++; break outer; } n").unwrap(),
            Value::Num(1.0)
        );
    }

    #[test]
    fn symbol_weak_collections_and_bigint_work() {
        let mut rt = Runtime::new();
        assert_eq!(rt.eval("typeof Symbol('x')").unwrap(), Value::Str("symbol".into()));
        assert_eq!(
            rt.eval("Symbol('x') === Symbol('x')").unwrap(),
            Value::Bool(false)
        );
        assert_eq!(
            rt.eval("Symbol.for('k') === Symbol.for('k')").unwrap(),
            Value::Bool(true)
        );
        assert_eq!(
            rt.eval("Symbol.keyFor(Symbol.for('k'))").unwrap(),
            Value::Str("k".into())
        );
        assert_eq!(
            rt.eval("var k = {}; var w = new WeakMap(); w.set(k, 5); w.get(k) + ':' + w.has(k) + ':' + w.delete(k) + ':' + w.has(k)")
                .unwrap(),
            Value::Str("5:true:true:false".into())
        );
        assert_eq!(
            rt.eval("var o = {}; var s = new WeakSet(); s.add(o); s.has(o) + ':' + s.delete(o) + ':' + s.has(o)")
                .unwrap(),
            Value::Str("true:true:false".into())
        );
        assert_eq!(
            rt.eval("new WeakMap().set(1, 2)").is_err(),
            true,
            "non-object WeakMap keys are refused"
        );
        assert_eq!(rt.eval("typeof 10n").unwrap(), Value::Str("bigint".into()));
        assert_eq!(rt.eval("(10n + 5n)").unwrap(), Value::BigInt(15));
        assert_eq!(rt.eval("(10n == 10)").unwrap(), Value::Bool(true));
        assert_eq!(rt.eval("(10n === 10)").unwrap(), Value::Bool(false));
        assert_eq!(rt.eval("BigInt('42')").unwrap(), Value::BigInt(42));
        assert_eq!(rt.eval("typeof BigInt(3)").unwrap(), Value::Str("bigint".into()));
    }

    #[test]
    fn inspect_formats_values_collections_cycles_and_caps() {
        let mut rt = Runtime::new();
        assert_eq!(rt.inspect(&Value::Undefined), "undefined");
        assert_eq!(rt.inspect(&Value::Str("a\n\"b".into())), "\"a\\n\\\"b\"");
        let object = rt
            .eval("var o = { a: 1, list: [2, 'x'], nested: { on: true } }; o")
            .unwrap();
        assert_eq!(
            rt.inspect(&object),
            "{ a: 1, list: [2, \"x\"], nested: { on: true } }"
        );
        let circular = rt.eval("var c = { name: 'c' }; c.self = c; c").unwrap();
        assert_eq!(rt.inspect(&circular), "{ name: \"c\", self: [Circular] }");
        let map = rt.eval("var m = new Map(); m.set('k', 3); m").unwrap();
        assert_eq!(rt.inspect(&map), "Map(1) { \"k\" => 3 }");
        let set = rt.eval("var s = new Set([1, 2]); s").unwrap();
        assert_eq!(rt.inspect(&set), "Set(2) { 1, 2 }");
        let date = rt.eval("new Date(0)").unwrap();
        assert_eq!(rt.inspect(&date), "Date(1970-01-01T00:00:00.000Z)");
        let regex = rt.eval("/ab/gi").unwrap();
        assert_eq!(rt.inspect(&regex), "/ab/gi");
        let function = rt.eval("function named() {}; named").unwrap();
        assert_eq!(rt.inspect(&function), "[Function: named]");
        let pending = rt.eval("new Promise(function () {})").unwrap();
        assert_eq!(rt.inspect(&pending), "Promise { <pending> }");
        let array = rt.eval("[1, 2, 3, 4]").unwrap();
        assert_eq!(rt.inspect_with_limits(&array, 3, 2, 8192), "[1, 2, …]");
        let deep = rt.eval("({ a: { b: { c: 1 } } })").unwrap();
        assert_eq!(rt.inspect_with_limits(&deep, 1, 10, 8192), "{ a: [Object] }");
        let long = rt.eval("('x').repeat(100)").unwrap();
        let capped = rt.inspect_with_limits(&long, 3, 100, 12);
        assert!(capped.contains('…'), "bounded inspect output: {capped}");
    }

    #[test]
    fn console_levels_drain_and_limits_hold() {
        let mut rt = Runtime::new();
        rt.eval(
            "console.log('a', 2); console.info('b'); console.warn('c'); console.error('d'); console.debug('e');",
        )
        .unwrap();
        assert_eq!(
            rt.console_lines().iter().map(String::as_str).collect::<Vec<_>>(),
            vec!["a 2", "b", "c", "d", "e"]
        );
        assert_eq!(
            rt.console_levels().to_vec(),
            vec![
                ConsoleLevel::Log,
                ConsoleLevel::Info,
                ConsoleLevel::Warn,
                ConsoleLevel::Error,
                ConsoleLevel::Debug,
            ]
        );
        let entries = rt.take_console_entries();
        assert_eq!(entries.len(), 5);
        assert_eq!(
            entries[3],
            ConsoleLine {
                level: ConsoleLevel::Error,
                text: "d".to_string(),
            }
        );
        assert!(rt.console_lines().is_empty());
        assert!(rt.console_levels().is_empty());

        rt.eval("console.log('one'); console.log('two');").unwrap();
        assert_eq!(rt.take_console_lines(), vec!["one", "two"]);
        rt.eval("console.log('keep');").unwrap();
        rt.clear_console_lines();
        assert!(rt.console_lines().is_empty());

        rt.set_console_limits(2, 8);
        rt.eval("console.log('1234567890'); console.log('b'); console.log('c');")
            .unwrap();
        assert_eq!(
            rt.console_lines().iter().map(String::as_str).collect::<Vec<_>>(),
            vec!["b", "c"]
        );
        assert_eq!(rt.console_dropped(), 1);
        rt.set_console_limits(2, 5);
        rt.eval("console.log('1234567890')").unwrap();
        let truncated = rt.console_lines().last().unwrap();
        assert_eq!(truncated, "12…");
        assert!(truncated.len() <= 5);
    }

    #[test]
    fn interrupt_stops_the_current_eval_and_keeps_globals() {
        let mut rt = Runtime::new();
        rt.eval("var keep = 41;").unwrap();
        let stop = std::sync::Arc::new(std::sync::atomic::AtomicBool::new(false));
        let stop_worker = stop.clone();
        let handle = rt.interrupt_handle();
        let worker = std::thread::spawn(move || {
            std::thread::sleep(std::time::Duration::from_millis(20));
            while !stop_worker.load(std::sync::atomic::Ordering::SeqCst) {
                handle.store(true, std::sync::atomic::Ordering::SeqCst);
                std::thread::sleep(std::time::Duration::from_millis(1));
            }
        });
        let error = rt.eval("while (true) {}").unwrap_err();
        stop.store(true, std::sync::atomic::Ordering::SeqCst);
        worker.join().unwrap();
        assert!(
            error.message.contains("script interrupted"),
            "got {}",
            error.message
        );
        assert_eq!(rt.eval("keep + 1").unwrap(), Value::Num(42.0));
    }

    #[test]
    fn parse_errors_carry_location_and_incomplete_input() {
        let error = crate::parse("var a = 1;\nvar b = ;").unwrap_err();
        assert_eq!(error.line, Some(2));
        assert_eq!(error.column, Some(9));
        assert!(!error.is_incomplete());
        assert!(
            error.message.contains("line 2, column 9"),
            "got {}",
            error.message
        );

        let incomplete = crate::parse("function f() {").unwrap_err();
        assert!(incomplete.is_incomplete(), "got {}", incomplete.message);
        assert_eq!(incomplete.line, Some(1));
        assert!(incomplete.message.contains("line 1"));

        let call = crate::parse("foo(").unwrap_err();
        assert!(call.is_incomplete(), "got {}", call.message);

        let token = crate::parse("let 1").unwrap_err();
        assert!(!token.is_incomplete());
        assert_eq!(token.line, Some(1));
        assert_eq!(token.column, Some(5));

        let unterminated = crate::parse("'abc").unwrap_err();
        assert!(unterminated.is_incomplete(), "got {}", unterminated.message);
        assert_eq!(unterminated.line, Some(1));
        assert_eq!(unterminated.column, Some(5));
    }

    #[test]
    fn script_var_and_function_declarations_define_global_object_properties() {
        let mut rt = Runtime::new();
        // A script-level `var` and function declaration define properties on the
        // global object, so `window.name`/`globalThis.name` reads the same
        // binding as the bare identifier (jawn-web's `window = globalThis`
        // prelude; job 00001167).
        rt.eval("var gvar = 7; function gfun() { return 3; }").unwrap();
        assert_eq!(rt.eval("globalThis.gvar").unwrap(), Value::Num(7.0));
        assert_eq!(rt.eval("globalThis.gfun()").unwrap(), Value::Num(3.0));
        // A bare `var x;` hoists a property that reads undefined before the
        // declaration runs, then carries the assigned value.
        assert_eq!(
            rt.eval("typeof globalThis.late").unwrap(),
            Value::Str("undefined".into())
        );
        rt.eval("var late = 11;").unwrap();
        assert_eq!(rt.eval("globalThis.late").unwrap(), Value::Num(11.0));
        // Assignment through the bare identifier keeps the global property in step.
        rt.eval("function bump() { gvar = 9; } bump();").unwrap();
        assert_eq!(rt.eval("globalThis.gvar").unwrap(), Value::Num(9.0));
        // Function-local `var` and top-level lexical bindings never leak onto
        // the global object.
        rt.eval("function localOnly() { var inner = 4; return inner; } localOnly();")
            .unwrap();
        assert_eq!(
            rt.eval("typeof globalThis.inner").unwrap(),
            Value::Str("undefined".into())
        );
        rt.eval("let lex = 5; const con = 6;").unwrap();
        assert_eq!(
            rt.eval("typeof globalThis.lex").unwrap(),
            Value::Str("undefined".into())
        );
        assert_eq!(
            rt.eval("typeof globalThis.con").unwrap(),
            Value::Str("undefined".into())
        );
        // An existing global property is not overwritten by a bare `var` hoist.
        rt.eval("globalThis.seeded = 21; var seeded;").unwrap();
        assert_eq!(rt.eval("globalThis.seeded").unwrap(), Value::Num(21.0));
    }

    #[test]
    fn var_declarations_hoist_to_their_function_scope() {
        let mut rt = Runtime::new();
        // Assignment before the trailing `var` keeps the value (jQuery parseHTML).
        assert_eq!(
            rt.eval("function f() { x = 5; var x; return x; } f()").unwrap(),
            Value::Num(5.0)
        );
        // A nested function's `var` does not touch the outer binding.
        assert_eq!(
            rt.eval("var o = 'orig'; function inner() { var o = true; return o; } inner(); o")
                .unwrap(),
            Value::Str("orig".into())
        );
        // Block/loop/try bodies hoist too; a nested function's var stays inside.
        assert_eq!(
            rt.eval("function g() { if (false) { var a = 1; } return typeof a; } g()")
                .unwrap(),
            Value::Str("undefined".into())
        );
        assert_eq!(
            rt.eval("function h() { for (var p in {a: 1}) {} return typeof p; } h()")
                .unwrap(),
            Value::Str("string".into())
        );
        assert_eq!(
            rt.eval("function j() { try { throw 1; } catch (e) { var q = false; } return typeof q; } j()")
                .unwrap(),
            Value::Str("boolean".into())
        );
        assert_eq!(
            rt.eval("function k() { switch (1) { case 1: var s = 2; } return typeof s; } k()")
                .unwrap(),
            Value::Str("number".into())
        );
        assert_eq!(
            rt.eval(
                "function outer() { var o = function x() {}; function e() { var o; o = true; } \
                 e(); return typeof o; } outer()"
            )
            .unwrap(),
            Value::Str("function".into())
        );
    }

    #[test]
    fn functions_not_using_arguments_do_not_allocate_an_arguments_object() {
        // Job 00001049: every non-arrow JS call used to allocate an arguments
        // Array heap object even when the function never names `arguments`.
        // A live Manager/Music turn with millions of small calls therefore hit
        // the 2,000,000-object cap with garbage. Only functions whose body (or
        // nested arrow) reads `arguments` allocate it now.
        let mut rt = Runtime::new();
        rt.eval("function add(a, b) { return a + b; } var total = 0;")
            .unwrap();
        rt.collect_garbage();
        let base = rt.heap_objects();
        rt.eval("for (var i = 0; i < 1000; i++) { total += add(i, 1); }")
            .unwrap();
        let after = rt.heap_objects();
        assert!(
            after.saturating_sub(base) <= 50,
            "1000 calls without arguments must allocate no per-call arguments arrays: base={base} after={after}"
        );
        assert_eq!(rt.eval("total").unwrap(), Value::Num(500500.0));
        assert_eq!(
            rt.eval("function g() { return arguments.length + arguments[0]; } g(5)")
                .unwrap(),
            Value::Num(6.0),
            "arguments still works when a function reads it"
        );
        assert_eq!(
            rt.eval("function k() { return arguments.length; } k()")
                .unwrap(),
            Value::Num(0.0),
            "a function reading arguments with no args gets an empty array"
        );
        assert_eq!(
            rt.eval("function h() { var arrow = () => arguments[1]; return arrow(); } h(1, 9)")
                .unwrap(),
            Value::Num(9.0),
            "a nested arrow sees its enclosing function's arguments"
        );
    }
}
