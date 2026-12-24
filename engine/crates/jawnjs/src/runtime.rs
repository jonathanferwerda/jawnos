//! The `jawnjs` interpreter, object model and host ABI (A4.6).
//!
//! A dependency-free, single-threaded runtime for the house JavaScript subset.
//! It mirrors the `jawn-web` `JsRuntime` seam shape (`eval`,
//! `define_host_function`, `call_global`, `drain_jobs`, capabilities) with no C
//! shim; the adapter that implements `jawn_web::JsRuntime` for this type is the
//! A4.7 integration step and is deliberately not wired into the default
//! `jawn-web` build yet.

use std::cell::RefCell;
use std::collections::{BTreeMap, VecDeque};
use std::rc::Rc;

use crate::ast::*;
use crate::lexer::{tokenize, Kw, Tok};
use crate::parser::parse;
use crate::JsError;

/// A JavaScript value crossing the host ABI.
#[derive(Clone, Debug, PartialEq)]
pub enum Value {
    Undefined,
    Null,
    Bool(bool),
    Num(f64),
    Str(String),
    Obj(ObjId),
}

/// An opaque reference to a runtime-owned object.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub struct ObjId(pub usize);

/// Lexical environment record.
pub struct Env {
    vars: BTreeMap<String, Value>,
    parent: Option<Rc<RefCell<Env>>>,
}

/// A user or native function.
#[derive(Clone)]
pub enum Func {
    User(UserFn),
    Native(NativeFn),
}

/// A closure defined by page script.
#[derive(Clone)]
pub struct UserFn {
    params: Vec<String>,
    body: Vec<Stmt>,
    env: Rc<RefCell<Env>>,
}

/// A native built-in or host callback. Receives the runtime, arguments, the
/// `this` receiver and whether this is a `new` call.
pub type NativeFn = Rc<
    dyn Fn(&mut Runtime, &[Value], Value, bool) -> Result<Value, Signal>,
>;

/// The kind and storage of a heap object.
pub enum ObjKind {
    Object,
    Array(Vec<Value>),
    Function { f: Func, name: Option<String> },
    Error,
    Promise(PromiseState),
    Global,
}

/// Promise settlement and reactions.
pub enum PromiseState {
    Pending {
        reactions: Vec<(Value, Value)>,
    },
    Fulfilled(Value),
    Rejected(Value),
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
const DEFAULT_MAX_CALL_DEPTH: usize = 256;
const MAX_JOBS_PER_DRAIN: usize = 100_000;

/// The `jawnjs` runtime.
pub struct Runtime {
    heap: Vec<RefCell<ObjectData>>,
    global_env: Rc<RefCell<Env>>,
    global_obj: ObjId,
    jobs: VecDeque<(Value, Value)>,
    steps: u64,
    max_steps: u64,
    call_depth: usize,
    max_call_depth: usize,
    console_lines: Vec<String>,
}

impl Default for Runtime {
    fn default() -> Runtime {
        Runtime::new()
    }
}

impl Runtime {
    /// Create a runtime with the house globals installed.
    pub fn new() -> Runtime {
        let global_env = Rc::new(RefCell::new(Env {
            vars: BTreeMap::new(),
            parent: None,
        }));
        let mut rt = Runtime {
            heap: Vec::new(),
            global_env,
            global_obj: ObjId(0),
            jobs: VecDeque::new(),
            steps: 0,
            max_steps: DEFAULT_MAX_STEPS,
            call_depth: 0,
            max_call_depth: DEFAULT_MAX_CALL_DEPTH,
            console_lines: Vec::new(),
        };
        let global = rt.alloc(ObjKind::Global);
        rt.global_obj = global;
        rt.set_prop(global, "globalThis", Value::Obj(global));
        rt.set_prop(global, "undefined", Value::Undefined);
        rt.set_prop(global, "NaN", Value::Num(f64::NAN));
        rt.set_prop(global, "Infinity", Value::Num(f64::INFINITY));

        let object_ctor = rt.native_function(Some("Object"), object_constructor);
        let define_property = rt.native_function(Some("defineProperty"), object_define_property);
        let define_properties = rt.native_function(Some("defineProperties"), object_define_properties);
        let create = rt.native_function(Some("create"), object_create);
        let keys = rt.native_function(Some("keys"), object_keys);
        let own_names = rt.native_function(Some("getOwnPropertyNames"), object_get_own_names);
        let descriptor = rt.native_function(Some("getOwnPropertyDescriptor"), object_get_own_descriptor);
        let freeze = rt.native_function(Some("freeze"), object_freeze);
        rt.set_prop(object_ctor, "defineProperty", Value::Obj(define_property));
        rt.set_prop(object_ctor, "defineProperties", Value::Obj(define_properties));
        rt.set_prop(object_ctor, "create", Value::Obj(create));
        rt.set_prop(object_ctor, "keys", Value::Obj(keys));
        rt.set_prop(object_ctor, "getOwnPropertyNames", Value::Obj(own_names));
        rt.set_prop(object_ctor, "getOwnPropertyDescriptor", Value::Obj(descriptor));
        rt.set_prop(object_ctor, "freeze", Value::Obj(freeze));
        let array_ctor = rt.native_function(Some("Array"), array_constructor);
        let error_ctor = rt.native_function(Some("Error"), error_constructor);
        let promise_ctor = rt.alloc(ObjKind::Object);
        let resolve = rt.native_function(Some("resolve"), promise_resolve);
        let reject = rt.native_function(Some("reject"), promise_reject);
        rt.set_prop(promise_ctor, "resolve", Value::Obj(resolve));
        rt.set_prop(promise_ctor, "reject", Value::Obj(reject));
        let console = rt.alloc(ObjKind::Object);
        let log = rt.native_function(Some("log"), console_log);
        rt.set_prop(console, "log", Value::Obj(log));
        let json = rt.alloc(ObjKind::Object);
        let json_parse = rt.native_function(Some("parse"), json_parse);
        let json_stringify = rt.native_function(Some("stringify"), json_stringify);
        rt.set_prop(json, "parse", Value::Obj(json_parse));
        rt.set_prop(json, "stringify", Value::Obj(json_stringify));

        rt.set_prop(global, "Object", Value::Obj(object_ctor));
        rt.set_prop(global, "Array", Value::Obj(array_ctor));
        rt.set_prop(global, "Error", Value::Obj(error_ctor));
        rt.set_prop(global, "Promise", Value::Obj(promise_ctor));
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
        ]
    }

    /// Override the per-eval instruction budget (tests/watchdog).
    pub fn set_max_steps(&mut self, max: u64) {
        self.max_steps = max;
    }

    /// Lines written through `console.log`.
    pub fn console_lines(&self) -> &[String] {
        &self.console_lines
    }

    // ----- heap ---------------------------------------------------------

    fn alloc(&mut self, kind: ObjKind) -> ObjId {
        let id = ObjId(self.heap.len());
        self.heap.push(RefCell::new(ObjectData {
            kind,
            props: BTreeMap::new(),
            accessors: BTreeMap::new(),
            prototype: None,
        }));
        id
    }

    fn native_function<F>(
        &mut self,
        name: Option<&str>,
        f: F,
    ) -> ObjId
    where
        F: Fn(&mut Runtime, &[Value], Value, bool) -> Result<Value, Signal> + 'static,
    {
        self.alloc(ObjKind::Function {
            f: Func::Native(Rc::new(f)),
            name: name.map(|s| s.to_string()),
        })
    }

    fn set_prop(&mut self, id: ObjId, key: &str, value: Value) {
        let mut object = self.heap[id.0].borrow_mut();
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

    fn get_prop(&self, id: ObjId, key: &str) -> Value {
        let object = self.heap[id.0].borrow();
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
            _ => object.props.get(key).cloned().unwrap_or(Value::Undefined),
        }
    }

    fn kind_tag(&self, id: ObjId) -> &'static str {
        let object = self.heap[id.0].borrow();
        match object.kind {
            ObjKind::Object => "object",
            ObjKind::Array(_) => "array",
            ObjKind::Function { .. } => "function",
            ObjKind::Error => "error",
            ObjKind::Promise(_) => "promise",
            ObjKind::Global => "global",
        }
    }

    fn is_function(&self, value: &Value) -> bool {
        if let Value::Obj(id) = value {
            let object = self.heap[id.0].borrow();
            matches!(object.kind, ObjKind::Function { .. })
        } else {
            false
        }
    }

    fn error_value(&mut self, kind: &str, message: &str) -> Value {
        let id = self.alloc(ObjKind::Error);
        self.set_prop(id, "name", Value::Str(kind.to_string()));
        self.set_prop(id, "message", Value::Str(message.to_string()));
        Value::Obj(id)
    }

    // ----- environments -------------------------------------------------

    fn child_env(parent: Rc<RefCell<Env>>) -> Rc<RefCell<Env>> {
        Rc::new(RefCell::new(Env {
            vars: BTreeMap::new(),
            parent: Some(parent),
        }))
    }

    fn lookup_ident(&self, env: &Rc<RefCell<Env>>, name: &str) -> Value {
        let mut current = Some(env.clone());
        while let Some(e) = current {
            let (value, parent) = {
                let scope = e.borrow();
                (scope.vars.get(name).cloned(), scope.parent.clone())
            };
            if let Some(value) = value {
                return value;
            }
            current = parent;
        }
        self.get_prop(self.global_obj, name)
    }

    fn assign_ident(&mut self, env: &Rc<RefCell<Env>>, name: &str, value: Value) {
        let mut current = Some(env.clone());
        while let Some(e) = current {
            let has = e.borrow().vars.contains_key(name);
            if has {
                e.borrow_mut().vars.insert(name.to_string(), value);
                return;
            }
            let parent = e.borrow().parent.clone();
            current = parent;
        }
        self.set_prop(self.global_obj, name, value);
    }

    // ----- host ABI -----------------------------------------------------

    /// Register a global host function callable from page script.
    pub fn define_host_function(
        &mut self,
        name: &str,
        func: Box<dyn FnMut(&[Value]) -> Result<Value, JsError>>,
    ) -> Result<(), JsError> {
        let cb = Rc::new(RefCell::new(func));
        let native: NativeFn = Rc::new(move |rt, args, _this, _new| {
            let mut callback = cb.borrow_mut();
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
        let program = parse(source)?;
        let result = self.exec_stmts(&program.body, self.global_env.clone());
        match result {
            Ok(value) => Ok(value),
            Err(signal) => Err(self.signal_to_error(signal)),
        }
    }

    /// Run queued promise jobs/microtasks.
    pub fn drain_jobs(&mut self) -> Result<(), JsError> {
        let mut processed = 0usize;
        while let Some((callback, argument)) = self.jobs.pop_front() {
            processed += 1;
            if processed > MAX_JOBS_PER_DRAIN {
                return Err(JsError::new("promise job budget exceeded"));
            }
            let _ = self.call_value(
                callback,
                Value::Obj(self.global_obj),
                &[argument],
                false,
            );
        }
        Ok(())
    }

    fn signal_to_error(&self, signal: Signal) -> JsError {
        match signal {
            Signal::Throw(value) => JsError::new(self.thrown_message(&value)),
            Signal::Fatal(message) => JsError::new(message),
            Signal::Return(_) => JsError::new("illegal return outside a function"),
            Signal::Break => JsError::new("illegal break outside a loop"),
            Signal::Continue => JsError::new("illegal continue outside a loop"),
        }
    }

    fn thrown_message(&self, value: &Value) -> String {
        if let Value::Obj(id) = value {
            let object = self.heap[id.0].borrow();
            if let Some(message) = object.props.get("message") {
                return display_value(message);
            }
        }
        display_value(value)
    }

    fn tick(&mut self) -> Result<(), Signal> {
        self.steps += 1;
        if self.steps > self.max_steps {
            return Err(Signal::Fatal(
                "instruction budget exceeded; script stopped".to_string(),
            ));
        }
        Ok(())
    }

    // ----- statements ---------------------------------------------------

    fn exec_stmts(
        &mut self,
        stmts: &[Stmt],
        env: Rc<RefCell<Env>>,
    ) -> Result<Value, Signal> {
        // Hoist function declarations in this scope.
        for stmt in stmts {
            if let Stmt::Function { name, params, body } = stmt {
                let user = UserFn {
                    params: params.clone(),
                    body: body.clone(),
                    env: env.clone(),
                };
                let id = self.alloc(ObjKind::Function {
                    f: Func::User(user),
                    name: Some(name.clone()),
                });
                env.borrow_mut()
                    .vars
                    .insert(name.clone(), Value::Obj(id));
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

    fn exec_stmt(
        &mut self,
        stmt: &Stmt,
        env: Rc<RefCell<Env>>,
    ) -> Result<Value, Signal> {
        match stmt {
            Stmt::Empty | Stmt::Function { .. } => Ok(Value::Undefined),
            Stmt::Block(body) => self.exec_stmts(body, env),
            Stmt::Var(_kind, decls) => {
                for (name, init) in decls {
                    let value = match init {
                        Some(expr) => self.eval_expr(expr, &env)?,
                        None => Value::Undefined,
                    };
                    env.borrow_mut().vars.insert(name.clone(), value);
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
                                env.borrow_mut().vars.insert(name.clone(), value);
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
            Stmt::Break => Err(Signal::Break),
            Stmt::Continue => Err(Signal::Continue),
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
                                .borrow_mut()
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
        env: &Rc<RefCell<Env>>,
    ) -> Result<Value, Signal> {
        match expr {
            Expr::Lit(lit) => Ok(match lit {
                Lit::Num(n) => Value::Num(*n),
                Lit::Str(s) => Value::Str(s.clone()),
                Lit::Bool(b) => Value::Bool(*b),
                Lit::Null => Value::Null,
            }),
            Expr::Ident(name) => Ok(self.lookup_ident(env, name)),
            Expr::This => Ok(Value::Obj(self.global_obj)),
            Expr::Array(items) => {
                let mut values = Vec::with_capacity(items.len());
                for item in items {
                    values.push(self.eval_expr(item, env)?);
                }
                let id = self.alloc(ObjKind::Array(values));
                Ok(Value::Obj(id))
            }
            Expr::Object(entries) => {
                let id = self.alloc(ObjKind::Object);
                for (key, value_expr) in entries {
                    let value = self.eval_expr(value_expr, env)?;
                    self.set_prop(id, key, value);
                }
                Ok(Value::Obj(id))
            }
            Expr::Function { params, body, .. } => {
                let user = UserFn {
                    params: params.clone(),
                    body: body.clone(),
                    env: env.clone(),
                };
                let id = self.alloc(ObjKind::Function {
                    f: Func::User(user),
                    name: None,
                });
                Ok(Value::Obj(id))
            }
            Expr::Member { object, prop } => {
                let receiver = self.eval_expr(object, env)?;
                let key = self.member_key(prop, env)?;
                self.read_member(receiver, &key)
            }
            Expr::Call { callee, args, new } => {
                self.eval_call(callee, args, *new, env)
            }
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
                let rhs = self.eval_expr(value, env)?;
                let new_value = match op {
                    AssignOp::Set => rhs,
                    _ => {
                        let current = self.eval_expr(target, env)?;
                        let combined = match op {
                            AssignOp::Add => binary_add(current, rhs),
                            AssignOp::Sub => Ok(binary_num(current, rhs, |a, b| a - b)),
                            AssignOp::Mul => Ok(binary_num(current, rhs, |a, b| a * b)),
                            AssignOp::Div => Ok(binary_num(current, rhs, |a, b| a / b)),
                            AssignOp::Rem => Ok(binary_num(current, rhs, |a, b| a % b)),
                            AssignOp::Set => unreachable!(),
                        };
                        combined?
                    }
                };
                self.assign_target(target, new_value.clone(), env)?;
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
        }
    }

    fn member_key(
        &mut self,
        prop: &MemberProp,
        env: &Rc<RefCell<Env>>,
    ) -> Result<String, Signal> {
        match prop {
            MemberProp::Named(name) => Ok(name.clone()),
            MemberProp::Computed(expr) => {
                let value = self.eval_expr(expr, env)?;
                Ok(to_property_key(&value))
            }
        }
    }

    /// Property read that invokes accessor getters (Object.defineProperty
    /// `get:` descriptors), walking the prototype chain, before data lookup.
    fn read_member(&mut self, receiver: Value, key: &str) -> Result<Value, Signal> {
        // Every function has a default `.prototype` object (the JS constructor
        // prototype). Materialize it lazily so shim/prototype setup and method
        // assignments work without allocating it at every function creation.
        if key == "prototype" {
            if let Value::Obj(fid) = receiver {
                let (is_function, has_prototype) = {
                    let object = self.heap[fid.0].borrow();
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
                let getter = {
                    let object = self.heap[id.0].borrow();
                    object.accessors.get(key).and_then(|accessor| accessor.get)
                };
                if let Some(getter_id) = getter {
                    return self.call_value(Value::Obj(getter_id), receiver, &[], false);
                }
                let data = {
                    let object = self.heap[id.0].borrow();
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
                        _ => object.props.get(key).cloned(),
                    }
                };
                if let Some(value) = data {
                    return Ok(value);
                }
                current = self.heap[id.0].borrow().prototype;
            }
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
                    Value::Str(_) => "string",
                    Value::Obj(_) => "object",
                };
                return Err(Signal::Throw(self.error_value(
                    "TypeError",
                    &format!("cannot set property '{key}' on {kind}"),
                )));
            }
        };
        let mut current = Some(start);
        while let Some(id) = current {
            let accessor = {
                let object = self.heap[id.0].borrow();
                object.accessors.get(key).cloned()
            };
            if let Some(accessor) = accessor {
                if let Some(setter_id) = accessor.set {
                    self.call_value(Value::Obj(setter_id), Value::Obj(start), &[value], false)?;
                }
                // Getter-only accessor: sloppy-mode set is a no-op; do not
                // create a shadowing data property.
                return Ok(());
            }
            current = self.heap[id.0].borrow().prototype;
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
        env: &Rc<RefCell<Env>>,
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

    fn eval_unary(
        &mut self,
        op: UnaryOp,
        expr: &Expr,
        value: Value,
        env: &Rc<RefCell<Env>>,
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
                Ok(Value::Str(type_of(&value).to_string()))
            }
        }
    }

    fn global_has(&self, name: &str) -> bool {
        let object = self.heap[self.global_obj.0].borrow();
        object.props.contains_key(name)
    }

    fn eval_binary(&mut self, op: BinOp, l: Value, r: Value) -> Result<Value, Signal> {
        match op {
            BinOp::Add => binary_add(l, r),
            BinOp::Sub => Ok(binary_num(l, r, |a, b| a - b)),
            BinOp::Mul => Ok(binary_num(l, r, |a, b| a * b)),
            BinOp::Div => Ok(binary_num(l, r, |a, b| a / b)),
            BinOp::Rem => Ok(binary_num(l, r, |a, b| a % b)),
            BinOp::Eq => Ok(Value::Bool(loose_eq(&l, &r))),
            BinOp::Ne => Ok(Value::Bool(!loose_eq(&l, &r))),
            BinOp::StrictEq => Ok(Value::Bool(strict_eq(&l, &r))),
            BinOp::StrictNe => Ok(Value::Bool(!strict_eq(&l, &r))),
            BinOp::Lt | BinOp::Le | BinOp::Gt | BinOp::Ge => compare_values(op, l, r),
            _ => Err(Signal::fatal("operator not implemented in this subset")),
        }
    }

    fn eval_call(
        &mut self,
        callee: &Expr,
        args: &[Expr],
        is_new: bool,
        env: &Rc<RefCell<Env>>,
    ) -> Result<Value, Signal> {
        // Method call: `receiver.key(args)`.
        if let Expr::Member { object, prop } = callee {
            let receiver = self.eval_expr(object, env)?;
            let key = self.member_key(prop, env)?;
            let mut values = Vec::with_capacity(args.len());
            for arg in args {
                values.push(self.eval_expr(arg, env)?);
            }

            if let Value::Obj(id) = receiver {
                let own = self.read_member(Value::Obj(id), &key)?;
                if self.is_function(&own) {
                    return self.call_value(own, receiver, &values, is_new);
                }
                match self.kind_tag(id) {
                    "array" => return self.call_array_method(id, &key, &values),
                    "promise" => return self.call_promise_method(id, &key, &values),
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
            return Err(Signal::Throw(
                self.error_value("TypeError", "method call on a non-object"),
            ));
        }

        let func = self.eval_expr(callee, env)?;
        let mut values = Vec::with_capacity(args.len());
        for arg in args {
            values.push(self.eval_expr(arg, env)?);
        }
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
            let object = self.heap[id.0].borrow();
            match &object.kind {
                ObjKind::Function { f, name } => Some((f.clone(), name.clone())),
                _ => None,
            }
        };
        let (f, _name) = match extracted {
            Some(pair) => pair,
            None => {
                return Err(Signal::Throw(
                    self.error_value("TypeError", "value is not a function"),
                ))
            }
        };

        match f {
            Func::Native(native) => native(self, args, this, is_new),
            Func::User(user) => {
                self.call_depth += 1;
                if self.call_depth > self.max_call_depth {
                    self.call_depth = self.call_depth.saturating_sub(1);
                    return Err(Signal::fatal("call stack budget exceeded"));
                }
                let call_env = Self::child_env(user.env.clone());
                for (index, param) in user.params.iter().enumerate() {
                    let value = args.get(index).cloned().unwrap_or(Value::Undefined);
                    call_env.borrow_mut().vars.insert(param.clone(), value);
                }
                let this_value = if is_new {
                    let object = self.alloc(ObjKind::Object);
                    let proto = self.get_prop(id, "prototype");
                    if let Value::Obj(pid) = proto {
                        self.heap[object.0].borrow_mut().prototype = Some(pid);
                    }
                    Value::Obj(object)
                } else if matches!(this, Value::Undefined | Value::Null) {
                    Value::Obj(self.global_obj)
                } else {
                    this
                };
                // `this` is exposed as an identifier binding for user methods.
                call_env
                    .borrow_mut()
                    .vars
                    .insert("this".to_string(), this_value.clone());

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
                let object = self.heap[id.0].borrow();
                if let ObjKind::Array(elements) = &object.kind {
                    let parts: Vec<String> = elements.iter().map(to_string_value).collect();
                    Ok(Value::Str(parts.join(&separator)))
                } else {
                    Err(Signal::fatal("join on non-array"))
                }
            }
            "push" => {
                let mut object = self.heap[id.0].borrow_mut();
                if let ObjKind::Array(elements) = &mut object.kind {
                    elements.extend_from_slice(args);
                    Ok(Value::Num(elements.len() as f64))
                } else {
                    Err(Signal::fatal("push on non-array"))
                }
            }
            "pop" => {
                let mut object = self.heap[id.0].borrow_mut();
                if let ObjKind::Array(elements) = &mut object.kind {
                    Ok(elements.pop().unwrap_or(Value::Undefined))
                } else {
                    Err(Signal::fatal("pop on non-array"))
                }
            }
            "indexOf" => {
                let search = args.first().cloned().unwrap_or(Value::Undefined);
                let elements = {
                    let object = self.heap[id.0].borrow();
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
                    let object = self.heap[id.0].borrow();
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
            _ => Err(Signal::Throw(self.error_value(
                "TypeError",
                &format!("array method {key} is not implemented"),
            ))),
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
            "toUpperCase" => Ok(Value::Str(text.to_uppercase())),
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
            _ => Err(Signal::Throw(self.error_value(
                "TypeError",
                &format!("string method {key} is not implemented"),
            ))),
        }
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
                let new_id = self.alloc(ObjKind::Promise(PromiseState::Pending {
                    reactions: Vec::new(),
                }));
                let state = {
                    let object = self.heap[id.0].borrow();
                    if let ObjKind::Promise(state) = &object.kind {
                        match state {
                            PromiseState::Fulfilled(v) => Some((true, v.clone())),
                            PromiseState::Rejected(v) => Some((false, v.clone())),
                            PromiseState::Pending { .. } => None,
                        }
                    } else {
                        None
                    }
                };
                match state {
                    Some((fulfilled, value)) => {
                        let handler = if fulfilled { on_fulfilled } else { on_rejected };
                        if self.is_function(&handler) {
                            self.jobs.push_back((handler, value));
                        }
                    }
                    None => {
                        let mut object = self.heap[id.0].borrow_mut();
                        if let ObjKind::Promise(PromiseState::Pending { reactions }) =
                            &mut object.kind
                        {
                            reactions.push((on_fulfilled, on_rejected));
                        }
                    }
                }
                Ok(Value::Obj(new_id))
            }
            "catch" => {
                let on_rejected = args.first().cloned().unwrap_or(Value::Undefined);
                self.call_promise_method(id, "then", &[Value::Undefined, on_rejected])
            }
            _ => Err(Signal::Throw(self.error_value(
                "TypeError",
                &format!("promise method {key} is not implemented"),
            ))),
        }
    }
}

// ----- native constructors ---------------------------------------------

fn object_constructor(
    rt: &mut Runtime,
    _args: &[Value],
    _this: Value,
    _new: bool,
) -> Result<Value, Signal> {
    let id = rt.alloc(ObjKind::Object);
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
    let message = args
        .first()
        .map(to_string_value)
        .unwrap_or_else(|| "Error".to_string());
    Ok(rt.error_value("Error", &message))
}

fn promise_resolve(
    rt: &mut Runtime,
    args: &[Value],
    _this: Value,
    _new: bool,
) -> Result<Value, Signal> {
    let value = args.first().cloned().unwrap_or(Value::Undefined);
    let id = rt.alloc(ObjKind::Promise(PromiseState::Fulfilled(value)));
    Ok(Value::Obj(id))
}

fn promise_reject(
    rt: &mut Runtime,
    args: &[Value],
    _this: Value,
    _new: bool,
) -> Result<Value, Signal> {
    let value = args.first().cloned().unwrap_or(Value::Undefined);
    let id = rt.alloc(ObjKind::Promise(PromiseState::Rejected(value)));
    Ok(Value::Obj(id))
}

fn console_log(
    rt: &mut Runtime,
    args: &[Value],
    _this: Value,
    _new: bool,
) -> Result<Value, Signal> {
    let line = args.iter().map(to_string_value).collect::<Vec<_>>().join(" ");
    rt.console_lines.push(line);
    Ok(Value::Undefined)
}

// ----- value helpers ----------------------------------------------------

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
        let mut object = rt.heap[oid.0].borrow_mut();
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
            let map = rt.heap[mid.0].borrow();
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
        rt.heap[id.0].borrow_mut().prototype = Some(pid);
    }
    Ok(Value::Obj(id))
}

fn object_key_list(rt: &Runtime, id: ObjId, names: bool) -> Vec<String> {
    let mut keys: Vec<String> = Vec::new();
    let object = rt.heap[id.0].borrow();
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
        let object = rt.heap[oid.0].borrow();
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
    _rt: &mut Runtime,
    args: &[Value],
    _this: Value,
    _new: bool,
) -> Result<Value, Signal> {
    // Property freezing is best-effort in the lightweight runtime; the house
    // integrity script installs non-configurable globals at the host boundary.
    Ok(args.first().cloned().unwrap_or(Value::Undefined))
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
    let mut out = String::new();
    json_write(rt, &value, &mut out);
    Ok(Value::Str(out))
}

fn json_write(rt: &Runtime, value: &Value, out: &mut String) {
    match value {
        Value::Undefined | Value::Null => out.push_str("null"),
        Value::Bool(b) => out.push_str(if *b { "true" } else { "false" }),
        Value::Num(n) => out.push_str(&format_num(*n)),
        Value::Str(s) => {
            out.push('"');
            for c in s.chars() {
                match c {
                    '"' => out.push_str("\\\";"),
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
                let object = rt.heap[id.0].borrow();
                match &object.kind {
                    ObjKind::Array(elements) => (true, elements.clone(), Vec::new()),
                    _ => (
                        false,
                        Vec::new(),
                        object
                            .props
                            .iter()
                            .map(|(k, v)| (k.clone(), v.clone()))
                            .collect::<Vec<_>>(),
                    ),
                }
            };
            if is_array {
                out.push('[');
                for (i, item) in items.iter().enumerate() {
                    if i > 0 {
                        out.push(',');
                    }
                    json_write(rt, item, out);
                }
                out.push(']');
            } else {
                out.push('{');
                for (i, (key, val)) in pairs.iter().enumerate() {
                    if i > 0 {
                        out.push(',');
                    }
                    out.push('"');
                    out.push_str(key);
                    out.push_str("\":");
                    json_write(rt, val, out);
                }
                out.push('}');
            }
        }
    }
}

fn truthy(value: &Value) -> bool {
    match value {
        Value::Undefined | Value::Null => false,
        Value::Bool(b) => *b,
        Value::Num(n) => *n != 0.0 && !n.is_nan(),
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
        _ => false,
    }
}

fn binary_add(l: Value, r: Value) -> Result<Value, Signal> {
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

#[cfg(test)]
mod tests {
    use super::*;
    use crate::parser::{parse_with_options, ParseOptions};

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
}
