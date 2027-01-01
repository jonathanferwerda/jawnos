//! Continuation-based execution for `jawnjs` async functions and generators
//! (job 00000236).
//!
//! The ordinary interpreter is recursive Rust; it cannot pause at an `await`
//! or `yield`. Functions that contain either are executed by a small CPS layer
//! here: await-free subtrees still run through the normal `eval_expr` /
//! `exec_stmt`, while suspend-containing statements/expressions are lowered to
//! explicit continuations. An async function returns its result promise at the
//! first `await` and resumes from a promise reaction on a later drain/host
//! turn; a generator returns a generator object whose `next`/`return`/`throw`
//! resume the stored continuation. Budget ticks still run on every slice.

use std::sync::{Arc, Mutex};

use super::*;

type C<T> = Box<dyn FnOnce(&mut Runtime, Result<T, Signal>) -> SuspendFlow + Send>;
type S<T> = Arc<Mutex<Option<C<T>>>>;

fn sc<T, F>(f: F) -> S<T>
where
    F: FnOnce(&mut Runtime, Result<T, Signal>) -> SuspendFlow + Send + 'static,
{
    Arc::new(Mutex::new(Some(Box::new(f))))
}

fn call<T>(cont: &S<T>, rt: &mut Runtime, result: Result<T, Signal>) -> SuspendFlow {
    match cont.lock().unwrap_or_else(|p| p.into_inner()).take() {
        Some(f) => f(rt, result),
        None => SuspendFlow::Done(Err(Signal::fatal("suspend continuation reused"))),
    }
}

// ----- suspend detection ------------------------------------------------

fn prop_has_suspend(prop: &MemberProp) -> bool {
    match prop {
        MemberProp::Named(_) => false,
        MemberProp::Computed(expr) => expr_has_suspend(expr),
    }
}

fn expr_has_suspend(expr: &Expr) -> bool {
    match expr {
        Expr::Await(_) | Expr::Yield(_) | Expr::YieldStar(_) => true,
        Expr::Lit(_) | Expr::Ident(_) | Expr::This | Expr::Super | Expr::Regex { .. } => false,
        // Nested function/class bodies own their own async/generator context.
        Expr::Function { .. } | Expr::Arrow { .. } | Expr::Class { .. } => false,
        Expr::Template(parts) => parts
            .iter()
            .any(|part| matches!(part, TemplatePart::Expr(expr) if expr_has_suspend(expr))),
        Expr::Array(items) | Expr::Sequence(items) => items.iter().any(expr_has_suspend),
        Expr::Spread(inner) => expr_has_suspend(inner),
        Expr::DynamicImport(inner) => expr_has_suspend(inner),
        Expr::Object(entries) => entries.iter().any(|entry| match entry {
            ObjectEntry::Property(_, expr)
            | ObjectEntry::Getter(_, expr)
            | ObjectEntry::Setter(_, expr)
            | ObjectEntry::Spread(expr) => expr_has_suspend(expr),
            ObjectEntry::ComputedProperty(key, value)
            | ObjectEntry::ComputedMethod(key, value)
            | ObjectEntry::ComputedGetter(key, value)
            | ObjectEntry::ComputedSetter(key, value) => {
                expr_has_suspend(key) || expr_has_suspend(value)
            }
        }),
        Expr::Call { callee, args, .. } => {
            expr_has_suspend(callee) || args.iter().any(expr_has_suspend)
        }
        Expr::Member { object, prop } | Expr::OptionalMember { object, prop } => {
            expr_has_suspend(object) || prop_has_suspend(prop)
        }
        Expr::OptionalCall { callee, args } => {
            expr_has_suspend(callee) || args.iter().any(expr_has_suspend)
        }
        Expr::Unary { expr, .. } => expr_has_suspend(expr),
        Expr::Binary { left, right, .. } | Expr::Logical { left, right, .. } => {
            expr_has_suspend(left) || expr_has_suspend(right)
        }
        Expr::Assign { target, value, .. } => {
            expr_has_suspend(target) || expr_has_suspend(value)
        }
        Expr::Update { target, .. } => expr_has_suspend(target),
        Expr::Conditional { test, then, els } => {
            expr_has_suspend(test) || expr_has_suspend(then) || expr_has_suspend(els)
        }
    }
}

fn stmt_has_suspend(stmt: &Stmt) -> bool {
    match stmt {
        Stmt::Empty | Stmt::Function { .. } | Stmt::Break | Stmt::Continue => false,
        Stmt::Import { .. } | Stmt::ExportNamed { .. } | Stmt::ExportAll { .. } => false,
        Stmt::ExportDecl { decl, .. } => stmt_has_suspend(decl),
        Stmt::ExportDefaultDecl(decl) => stmt_has_suspend(decl),
        Stmt::ExportDefaultExpr(expr) => expr_has_suspend(expr),
        Stmt::Block(body) => body.iter().any(stmt_has_suspend),
        Stmt::Label(_, body) => stmt_has_suspend(body),
        Stmt::Class { .. } => false,
        Stmt::Var(_, decls) => decls
            .iter()
            .any(|(_, init)| init.as_ref().map(expr_has_suspend).unwrap_or(false)),
        Stmt::Expr(expr) => expr_has_suspend(expr),
        Stmt::Return(value) => value.as_ref().map(expr_has_suspend).unwrap_or(false),
        Stmt::If { test, then, els } => {
            expr_has_suspend(test)
                || stmt_has_suspend(then)
                || els.as_ref().map(|els| stmt_has_suspend(els)).unwrap_or(false)
        }
        Stmt::While { test, body } => expr_has_suspend(test) || stmt_has_suspend(body),
        Stmt::DoWhile { body, test } => stmt_has_suspend(body) || expr_has_suspend(test),
        Stmt::For { init, test, update, body } => {
            let init_suspend = match init {
                Some(ForInit::Var(_, decls)) => decls
                    .iter()
                    .any(|(_, init)| init.as_ref().map(expr_has_suspend).unwrap_or(false)),
                Some(ForInit::Expr(expr)) => expr_has_suspend(expr),
                None => false,
            };
            init_suspend
                || test.as_ref().map(expr_has_suspend).unwrap_or(false)
                || update.as_ref().map(expr_has_suspend).unwrap_or(false)
                || stmt_has_suspend(body)
        }
        Stmt::Switch { test, cases } => {
            expr_has_suspend(test)
                || cases.iter().any(|case| {
                    case.test.as_ref().map(expr_has_suspend).unwrap_or(false)
                        || case.body.iter().any(stmt_has_suspend)
                })
        }
        Stmt::ForEach { kind, iterable, body, .. } => {
            *kind == ForEachKind::OfAwait || expr_has_suspend(iterable) || stmt_has_suspend(body)
        }
        Stmt::Destructure { init, .. } => expr_has_suspend(init),
        Stmt::Throw(expr) => expr_has_suspend(expr),
        Stmt::Try { body, catch, finally } => {
            body.iter().any(stmt_has_suspend)
                || catch
                    .as_ref()
                    .map(|(_, catch_body)| catch_body.iter().any(stmt_has_suspend))
                    .unwrap_or(false)
                || finally
                    .as_ref()
                    .map(|finally_body| finally_body.iter().any(stmt_has_suspend))
                    .unwrap_or(false)
        }
    }
}

// ----- expression continuations ----------------------------------------

fn await_flow(rt: &mut Runtime, value: Value, env: Arc<Mutex<Env>>, cont: S<Value>) -> SuspendFlow {
    let pid = if let Some(pid) = rt.is_promise(&value) {
        pid
    } else {
        // `await` always yields to a microtask, even for a plain value.
        let pid = rt.pending_promise();
        rt.settle_promise(pid, true, value);
        pid
    };
    rt.mark_handled(pid);
    // (job 00000636 (c)) The frame env lives only in this opaque continuation
    // while suspended; root it (via collect_garbage's suspended-env roots)
    // until the continuation resumes.
    let cont = rt.wrap_suspended_cont(vec![env], Vec::new(), Box::new(move |rt, result| call(&cont, rt, result)));
    SuspendFlow::Await(pid, cont)
}

fn yield_flow(
    rt: &mut Runtime,
    value: Value,
    env: Arc<Mutex<Env>>,
    cont: S<Value>,
) -> SuspendFlow {
    // (job 00000643) Like await_flow: the frame env lives only in this
    // opaque continuation while the generator is suspended; root it until
    // the continuation resumes or is dropped.
    SuspendFlow::Yield(
        value,
        rt.wrap_suspended_cont(
            vec![env],
            Vec::new(),
            Box::new(move |rt, result| call(&cont, rt, result)),
        ),
    )
}

fn iterator_method(
    rt: &mut Runtime,
    iterator: &Value,
    method: &str,
) -> Result<Option<Value>, Signal> {
    let found = rt.read_member(iterator.clone(), method)?;
    if rt.is_function(&found) {
        Ok(Some(found))
    } else {
        Ok(None)
    }
}

fn iterator_result(rt: &mut Runtime, result: Value) -> Result<(Value, bool), Signal> {
    if !matches!(result, Value::Obj(_)) {
        return Err(Signal::Throw(
            rt.error_value("TypeError", "iterator result is not an object"),
        ));
    }
    let done = truthy(&rt.read_member(result.clone(), "done")?);
    let value = rt.read_member(result, "value")?;
    Ok((value, done))
}

fn start_yield_star(
    rt: &mut Runtime,
    iterable: Value,
    env: Arc<Mutex<Env>>,
    cont: S<Value>,
) -> SuspendFlow {
    let has_next = match &iterable {
        Value::Obj(id) => match iterator_method(rt, &iterable, "next") {
            Ok(method) => method.is_some() || rt.kind_tag(*id) == "generator",
            Err(sig) => return call(&cont, rt, Err(sig)),
        },
        _ => false,
    };
    if has_next {
        return yield_star_object_step(rt, iterable, Ok(Value::Undefined), &env, cont);
    }
    match rt.for_each_values(&iterable) {
        Ok(values) => {
            yield_star_values_step(rt, Arc::new(values), 0, Ok(Value::Undefined), &env, cont)
        }
        Err(sig) => call(&cont, rt, Err(sig)),
    }
}

fn yield_star_values_step(
    rt: &mut Runtime,
    values: Arc<Vec<Value>>,
    index: usize,
    resume: Result<Value, Signal>,
    env: &Arc<Mutex<Env>>,
    cont: S<Value>,
) -> SuspendFlow {
    match resume {
        Ok(_) => {
            if index < values.len() {
                let value = values[index].clone();
                let values2 = values.clone();
                let cont2 = cont.clone();
                let env2 = env.clone();
                SuspendFlow::Yield(
                    value,
                    rt.wrap_suspended_cont(
                        vec![env.clone()],
                        values[index..].to_vec(),
                        Box::new(move |rt, next| {
                            yield_star_values_step(
                                rt,
                                values2.clone(),
                                index + 1,
                                next,
                                &env2,
                                cont2.clone(),
                            )
                        }),
                    ),
                )
            } else {
                call(&cont, rt, Ok(Value::Undefined))
            }
        }
        Err(Signal::Return(value)) => call(&cont, rt, Err(Signal::Return(value))),
        Err(Signal::Throw(value)) => call(&cont, rt, Err(Signal::Throw(value))),
        Err(other) => call(&cont, rt, Err(other)),
    }
}

fn yield_star_object_step(
    rt: &mut Runtime,
    iterator: Value,
    resume: Result<Value, Signal>,
    env: &Arc<Mutex<Env>>,
    cont: S<Value>,
) -> SuspendFlow {
    let (method, arg, outer_return) = match resume {
        Ok(sent) => ("next", sent, false),
        Err(Signal::Return(value)) => ("return", value, true),
        Err(Signal::Throw(error)) => ("throw", error, false),
        Err(other) => return call(&cont, rt, Err(other)),
    };
    let method_fn = match iterator_method(rt, &iterator, method) {
        Ok(Some(found)) => found,
        Ok(None) => {
            if outer_return {
                return call(&cont, rt, Err(Signal::Return(arg)));
            }
            if method == "throw" {
                return call(&cont, rt, Err(Signal::Throw(arg)));
            }
            let error = rt.error_value(
                "TypeError",
                &format!("iterator has no {method} method"),
            );
            return call(&cont, rt, Err(Signal::Throw(error)));
        }
        Err(sig) => return call(&cont, rt, Err(sig)),
    };
    let result = match rt.call_value(method_fn, iterator.clone(), &[arg], false) {
        Ok(value) => value,
        Err(sig) => return call(&cont, rt, Err(sig)),
    };
    if let Some(pid) = rt.is_promise(&result) {
        rt.mark_handled(pid);
        let iterator2 = iterator.clone();
        let cont2 = cont.clone();
        let env2 = env.clone();
        return SuspendFlow::Await(
            pid,
            rt.wrap_suspended_cont(vec![env.clone()], vec![iterator.clone()], Box::new(move |rt, settled| match settled {
                Err(sig) => call(&cont2, rt, Err(sig)),
                Ok(resolved) => {
                    finish_yield_star_result(rt, &iterator2, resolved, outer_return, &env2, cont2.clone())
                }
            })),
        );
    }
    finish_yield_star_result(rt, &iterator, result, outer_return, env, cont)
}

fn finish_yield_star_result(
    rt: &mut Runtime,
    iterator: &Value,
    result: Value,
    outer_return: bool,
    env: &Arc<Mutex<Env>>,
    cont: S<Value>,
) -> SuspendFlow {
    let (value, done) = match iterator_result(rt, result) {
        Ok(pair) => pair,
        Err(sig) => return call(&cont, rt, Err(sig)),
    };
    if done {
        return if outer_return {
            call(&cont, rt, Err(Signal::Return(value)))
        } else {
            call(&cont, rt, Ok(value))
        };
    }
    let iterator2 = iterator.clone();
    let cont2 = cont.clone();
    let env2 = env.clone();
    SuspendFlow::Yield(
        value,
        rt.wrap_suspended_cont(
            vec![env.clone()],
            vec![iterator.clone()],
            Box::new(move |rt, next| {
                yield_star_object_step(rt, iterator2.clone(), next, &env2, cont2.clone())
            }),
        ),
    )
}

fn eval_member_key_cps(
    rt: &mut Runtime,
    prop: &MemberProp,
    env: &Arc<Mutex<Env>>,
    cont: S<String>,
) -> SuspendFlow {
    match prop {
        MemberProp::Named(name) => call(&cont, rt, Ok(name.clone())),
        MemberProp::Computed(expr) => {
            let expr = (**expr).clone();
            let cont2 = cont.clone();
            eval_expr_cps(
                rt,
                &expr,
                env,
                sc(move |rt, result| match result {
                    Err(sig) => call(&cont2, rt, Err(sig)),
                    Ok(value) => call(&cont2, rt, Ok(to_property_key(&value))),
                }),
            )
        }
    }
}

fn eval_expr_list_cps(
    rt: &mut Runtime,
    exprs: Arc<Vec<Expr>>,
    index: usize,
    env: Arc<Mutex<Env>>,
    mut collected: Vec<Value>,
    spread: bool,
    cont: S<Vec<Value>>,
) -> SuspendFlow {
    if index >= exprs.len() {
        return call(&cont, rt, Ok(collected));
    }
    let (item, is_spread) = match exprs[index].clone() {
        Expr::Spread(inner) if spread => (*inner, true),
        other => (other, false),
    };
    let exprs2 = exprs.clone();
    let env2 = env.clone();
    let cont2 = cont.clone();
    eval_expr_cps(
        rt,
        &item,
        &env,
        sc(move |rt, result| match result {
            Err(sig) => call(&cont2, rt, Err(sig)),
            Ok(value) => {
                if is_spread {
                    match rt.for_each_values(&value) {
                        Ok(values) => collected.extend(values),
                        Err(sig) => return call(&cont2, rt, Err(sig)),
                    }
                } else {
                    collected.push(value);
                }
                eval_expr_list_cps(rt, exprs2, index + 1, env2, collected, spread, cont2)
            }
        }),
    )
}

fn eval_args_cps(
    rt: &mut Runtime,
    args: &[Expr],
    env: &Arc<Mutex<Env>>,
    cont: S<Vec<Value>>,
) -> SuspendFlow {
    let list = Arc::new(args.to_vec());
    eval_expr_list_cps(rt, list, 0, env.clone(), Vec::new(), true, cont)
}

fn eval_sequence_cps(
    rt: &mut Runtime,
    items: Arc<Vec<Expr>>,
    index: usize,
    env: Arc<Mutex<Env>>,
    cont: S<Value>,
) -> SuspendFlow {
    if index >= items.len() {
        return call(&cont, rt, Ok(Value::Undefined));
    }
    let item = items[index].clone();
    if index + 1 == items.len() {
        return eval_expr_cps(rt, &item, &env, cont);
    }
    let items2 = items.clone();
    let env2 = env.clone();
    let cont2 = cont.clone();
    eval_expr_cps(
        rt,
        &item,
        &env,
        sc(move |rt, result| match result {
            Err(sig) => call(&cont2, rt, Err(sig)),
            Ok(_) => eval_sequence_cps(rt, items2, index + 1, env2, cont2),
        }),
    )
}

fn eval_template_cps(
    rt: &mut Runtime,
    parts: Arc<Vec<TemplatePart>>,
    index: usize,
    env: Arc<Mutex<Env>>,
    out: String,
    cont: S<Value>,
) -> SuspendFlow {
    if index >= parts.len() {
        return call(&cont, rt, Ok(Value::Str(out)));
    }
    match parts[index].clone() {
        TemplatePart::Str(text) => {
            let mut out = out;
            out.push_str(&text);
            eval_template_cps(rt, parts, index + 1, env, out, cont)
        }
        TemplatePart::Expr(expr) => {
            let parts2 = parts.clone();
            let env2 = env.clone();
            let cont2 = cont.clone();
            eval_expr_cps(
                rt,
                &(*expr),
                &env,
                sc(move |rt, result| match result {
                    Err(sig) => call(&cont2, rt, Err(sig)),
                    Ok(value) => {
                        let mut out = out;
                        out.push_str(&to_string_value(&value));
                        eval_template_cps(rt, parts2, index + 1, env2, out, cont2)
                    }
                }),
            )
        }
    }
}

fn eval_object_entries_cps(
    rt: &mut Runtime,
    entries: Arc<Vec<ObjectEntry>>,
    index: usize,
    env: Arc<Mutex<Env>>,
    id: ObjId,
    cont: S<Value>,
) -> SuspendFlow {
    if index >= entries.len() {
        return call(&cont, rt, Ok(Value::Obj(id)));
    }
    let entries2 = entries.clone();
    let env2 = env.clone();
    let cont2 = cont.clone();
    let next: S<Value> = sc(move |rt, result| match result {
        Err(sig) => call(&cont2, rt, Err(sig)),
        Ok(_) => eval_object_entries_cps(rt, entries2, index + 1, env2, id, cont2),
    });
    match entries[index].clone() {
        ObjectEntry::Property(key, expr) => {
            let next2 = next.clone();
            eval_expr_cps(
                rt,
                &expr,
                &env,
                sc(move |rt, result| match result {
                    Err(sig) => call(&next2, rt, Err(sig)),
                    Ok(value) => {
                        rt.set_prop(id, &key, value);
                        call(&next2, rt, Ok(Value::Undefined))
                    }
                }),
            )
        }
        ObjectEntry::ComputedProperty(key_expr, value_expr)
        | ObjectEntry::ComputedMethod(key_expr, value_expr) => {
            let env3 = env.clone();
            let next2 = next.clone();
            eval_expr_cps(
                rt,
                &key_expr,
                &env,
                sc(move |rt, result| match result {
                    Err(sig) => call(&next2, rt, Err(sig)),
                    Ok(key_value) => {
                        let key = to_property_key(&key_value);
                        let env4 = env3.clone();
                        let next3 = next2.clone();
                        let value_expr = value_expr.clone();
                        eval_expr_cps(
                            rt,
                            &value_expr,
                            &env4,
                            sc(move |rt, result| match result {
                                Err(sig) => call(&next3, rt, Err(sig)),
                                Ok(value) => {
                                    rt.set_prop(id, &key, value);
                                    call(&next3, rt, Ok(Value::Undefined))
                                }
                            }),
                        )
                    }
                }),
            )
        }
        ObjectEntry::ComputedGetter(key_expr, function_expr) => {
            let env3 = env.clone();
            let next2 = next.clone();
            eval_expr_cps(
                rt,
                &key_expr,
                &env,
                sc(move |rt, result| match result {
                    Err(sig) => call(&next2, rt, Err(sig)),
                    Ok(key_value) => {
                        let key = to_property_key(&key_value);
                        let env4 = env3.clone();
                        let next3 = next2.clone();
                        let function_expr = function_expr.clone();
                        eval_expr_cps(
                            rt,
                            &function_expr,
                            &env4,
                            sc(move |rt, result| match result {
                                Err(sig) => call(&next3, rt, Err(sig)),
                                Ok(value) => {
                                    if let Value::Obj(fid) = value {
                                        rt.heap[id.0]
                                            .lock().unwrap_or_else(|p| p.into_inner())
                                            .accessors
                                            .entry(key.clone())
                                            .or_default()
                                            .get = Some(fid);
                                    }
                                    call(&next3, rt, Ok(Value::Undefined))
                                }
                            }),
                        )
                    }
                }),
            )
        }
        ObjectEntry::ComputedSetter(key_expr, function_expr) => {
            let env3 = env.clone();
            let next2 = next.clone();
            eval_expr_cps(
                rt,
                &key_expr,
                &env,
                sc(move |rt, result| match result {
                    Err(sig) => call(&next2, rt, Err(sig)),
                    Ok(key_value) => {
                        let key = to_property_key(&key_value);
                        let env4 = env3.clone();
                        let next3 = next2.clone();
                        let function_expr = function_expr.clone();
                        eval_expr_cps(
                            rt,
                            &function_expr,
                            &env4,
                            sc(move |rt, result| match result {
                                Err(sig) => call(&next3, rt, Err(sig)),
                                Ok(value) => {
                                    if let Value::Obj(fid) = value {
                                        rt.heap[id.0]
                                            .lock().unwrap_or_else(|p| p.into_inner())
                                            .accessors
                                            .entry(key.clone())
                                            .or_default()
                                            .set = Some(fid);
                                    }
                                    call(&next3, rt, Ok(Value::Undefined))
                                }
                            }),
                        )
                    }
                }),
            )
        }
        ObjectEntry::Getter(key, function_expr) => {
            let next2 = next.clone();
            eval_expr_cps(
                rt,
                &function_expr,
                &env,
                sc(move |rt, result| match result {
                    Err(sig) => call(&next2, rt, Err(sig)),
                    Ok(value) => {
                        if let Value::Obj(fid) = value {
                            rt.heap[id.0]
                                .lock().unwrap_or_else(|p| p.into_inner())
                                .accessors
                                .entry(key.clone())
                                .or_default()
                                .get = Some(fid);
                        }
                        call(&next2, rt, Ok(Value::Undefined))
                    }
                }),
            )
        }
        ObjectEntry::Setter(key, function_expr) => {
            let next2 = next.clone();
            eval_expr_cps(
                rt,
                &function_expr,
                &env,
                sc(move |rt, result| match result {
                    Err(sig) => call(&next2, rt, Err(sig)),
                    Ok(value) => {
                        if let Value::Obj(fid) = value {
                            rt.heap[id.0]
                                .lock().unwrap_or_else(|p| p.into_inner())
                                .accessors
                                .entry(key.clone())
                                .or_default()
                                .set = Some(fid);
                        }
                        call(&next2, rt, Ok(Value::Undefined))
                    }
                }),
            )
        }
        ObjectEntry::Spread(expr) => {
            let next2 = next.clone();
            eval_expr_cps(
                rt,
                &expr,
                &env,
                sc(move |rt, result| match result {
                    Err(sig) => call(&next2, rt, Err(sig)),
                    Ok(source) => {
                        if let Value::Obj(source_id) = source {
                            let keys = object_key_list(rt, source_id, false);
                            for key in keys {
                                match rt.read_member(Value::Obj(source_id), &key) {
                                    Ok(value) => {
                                        rt.heap[id.0].lock().unwrap_or_else(|p| p.into_inner()).props.insert(key, value);
                                    }
                                    Err(sig) => return call(&next2, rt, Err(sig)),
                                }
                            }
                        }
                        call(&next2, rt, Ok(Value::Undefined))
                    }
                }),
            )
        }
    }
}

enum AssignSlot {
    Ident(String),
    Member(Value, String),
}

fn combine_assign(op: AssignOp, current: Value, rhs: Value) -> Result<Value, Signal> {
    match op {
        AssignOp::Set => Ok(rhs),
        AssignOp::Or => Ok(if truthy(&current) { current } else { rhs }),
        AssignOp::And => Ok(if truthy(&current) { rhs } else { current }),
        AssignOp::Nullish => Ok(if matches!(current, Value::Null | Value::Undefined) {
            rhs
        } else {
            current
        }),
        AssignOp::Add => binary_add(current, rhs),
        AssignOp::Sub => Ok(binary_num(current, rhs, |a, b| a - b)),
        AssignOp::Mul => Ok(binary_num(current, rhs, |a, b| a * b)),
        AssignOp::Div => Ok(binary_num(current, rhs, |a, b| a / b)),
        AssignOp::Rem => Ok(binary_num(current, rhs, |a, b| a % b)),
        AssignOp::Exp => Ok(Value::Num(to_number(&current).powf(to_number(&rhs)))),
        AssignOp::BitAnd => Ok(Value::Num((to_int32(&current) & to_int32(&rhs)) as f64)),
        AssignOp::BitOr => Ok(Value::Num((to_int32(&current) | to_int32(&rhs)) as f64)),
        AssignOp::BitXor => Ok(Value::Num((to_int32(&current) ^ to_int32(&rhs)) as f64)),
        AssignOp::Shl => Ok(Value::Num(
            to_int32(&current).wrapping_shl(to_uint32(&rhs) & 31) as f64,
        )),
        AssignOp::Shr => Ok(Value::Num(
            to_int32(&current).wrapping_shr(to_uint32(&rhs) & 31) as f64,
        )),
        AssignOp::UShr => Ok(Value::Num(
            ((to_int32(&current) as u32) >> (to_uint32(&rhs) & 31)) as f64,
        )),
    }
}

fn eval_assign_rhs_cps(
    rt: &mut Runtime,
    op: AssignOp,
    slot: AssignSlot,
    current: Option<Value>,
    value: Expr,
    env: Arc<Mutex<Env>>,
    cont: S<Value>,
) -> SuspendFlow {
    let env_for_closure = env.clone();
    eval_expr_cps(
        rt,
        &value,
        &env,
        sc::<Value, _>(move |rt, result| match result {
            Err(sig) => call(&cont, rt, Err(sig)),
            Ok(rhs) => {
                let new_value: Result<Value, Signal> = match op {
                    AssignOp::Set => Ok(rhs),
                    _ => combine_assign(op, current.unwrap_or(Value::Undefined), rhs),
                };
                let new_value = match new_value {
                    Ok(value) => value,
                    Err(sig) => return call(&cont, rt, Err(sig)),
                };
                let written = match &slot {
                    AssignSlot::Ident(name) => {
                        rt.assign_ident(&env_for_closure, name, new_value.clone());
                        Ok(())
                    }
                    AssignSlot::Member(receiver, key) => {
                        rt.write_member(receiver.clone(), key, new_value.clone())
                    }
                };
                match written {
                    Ok(()) => call(&cont, rt, Ok(new_value)),
                    Err(sig) => call(&cont, rt, Err(sig)),
                }
            }
        }),
    )
}

fn call_member_values(
    rt: &mut Runtime,
    receiver: Value,
    key: &str,
    values: &[Value],
    is_new: bool,
) -> Result<Value, Signal> {
    if let Value::Obj(id) = receiver.clone() {
        let own = rt.read_member(Value::Obj(id), key)?;
        if rt.is_function(&own) {
            return rt.call_value(own, receiver, values, is_new);
        }
        match rt.kind_tag(id) {
            "array" => return rt.call_array_method(id, key, values),
            "promise" => return rt.call_promise_method(id, key, values),
            "regexp" => return rt.call_regexp_method(id, key, values),
            "map" => return rt.call_map_method(id, key, values),
            "set" => return rt.call_set_method(id, key, values),
            "weakmap" => return rt.call_weakmap_method(id, key, values),
            "weakset" => return rt.call_weakset_method(id, key, values),
            "typed" => return rt.call_typed_method(id, key, values),
            "dataview" => return rt.call_dataview_method(id, key, values),
            "generator" => return call_generator_method(rt, id, key, values),
            _ => {}
        }
        return Err(Signal::Throw(
            rt.error_value("TypeError", &format!("{key} is not a function")),
        ));
    }
    if let Value::Str(text) = receiver {
        return rt.call_string_method(&text, key, values);
    }
    if let Value::Num(n) = receiver {
        return rt.call_number_method(n, key, values);
    }
    Err(Signal::Throw(
        rt.error_value("TypeError", "method call on a non-object"),
    ))
}

fn eval_call_cps(
    rt: &mut Runtime,
    callee: Expr,
    args: Vec<Expr>,
    is_new: bool,
    env: Arc<Mutex<Env>>,
    cont: S<Value>,
) -> SuspendFlow {
    // `super.m(...)` and `super(...)` keep their class special forms.
    if let Expr::Member { object, prop } = callee.clone() {
        if matches!(object.as_ref(), Expr::Super) {
            let env2 = env.clone();
            let cont2 = cont.clone();
            return eval_member_key_cps(
                rt,
                &prop,
                &env,
                sc::<String, _>(move |rt, kres| match kres {
                    Err(sig) => call(&cont2, rt, Err(sig)),
                    Ok(key) => {
                        let super_proto = rt.lookup_ident(&env2, "__super_proto__");
                        if !matches!(super_proto, Value::Obj(_)) {
                            let error = Signal::Throw(rt.error_value(
                                "TypeError",
                                "super member used without a superclass",
                            ));
                            return call(&cont2, rt, Err(error));
                        }
                        let env3 = env2.clone();
                        let env_args = env3.clone();
                        let cont3 = cont2.clone();
                        let args2 = args.clone();
                        eval_args_cps(
                            rt,
                            &args2,
                            &env3,
                            sc::<Vec<Value>, _>(move |rt, ares| match ares {
                                Err(sig) => call(&cont3, rt, Err(sig)),
                                Ok(values) => {
                                    let this_value = rt.lookup_ident(&env_args, "this");
                                    let result = rt
                                        .read_member(super_proto, &key)
                                        .and_then(|method| {
                                            rt.call_value(method, this_value, &values, false)
                                        });
                                    call(&cont3, rt, result)
                                }
                            }),
                        )
                    }
                }),
            );
        }
    }
    if matches!(callee, Expr::Super) {
        let env2 = env.clone();
        let cont2 = cont.clone();
        return eval_args_cps(
            rt,
            &args,
            &env,
            sc::<Vec<Value>, _>(move |rt, ares| match ares {
                Err(sig) => call(&cont2, rt, Err(sig)),
                Ok(values) => {
                    let super_ctor = rt.lookup_ident(&env2, "__super_ctor__");
                    if !rt.is_function(&super_ctor) {
                        let error = Signal::Throw(rt.error_value(
                            "TypeError",
                            "super() used without a superclass constructor",
                        ));
                        return call(&cont2, rt, Err(error));
                    }
                    let this_value = rt.lookup_ident(&env2, "this");
                    let result = rt.call_value(super_ctor, this_value, &values, false);
                    call(&cont2, rt, result)
                }
            }),
        );
    }
    if let Expr::Member { object, prop } = callee {
        let object = *object;
        let env2 = env.clone();
        let cont2 = cont.clone();
        return eval_expr_cps(
            rt,
            &object,
            &env,
            sc::<Value, _>(move |rt, ores| match ores {
                Err(sig) => call(&cont2, rt, Err(sig)),
                Ok(receiver) => {
                    let prop2 = prop.clone();
                    let env3 = env2.clone();
                    let env_key = env3.clone();
                    let cont3 = cont2.clone();
                    eval_member_key_cps(
                        rt,
                        &prop2,
                        &env3,
                        sc::<String, _>(move |rt, kres| match kres {
                            Err(sig) => call(&cont3, rt, Err(sig)),
                            Ok(key) => {
                                let env4 = env_key.clone();
                                let cont4 = cont3.clone();
                                let args2 = args.clone();
                                eval_args_cps(
                                    rt,
                                    &args2,
                                    &env4,
                                    sc::<Vec<Value>, _>(move |rt, ares| match ares {
                                        Err(sig) => call(&cont4, rt, Err(sig)),
                                        Ok(values) => {
                                            let result = call_member_values(
                                                rt,
                                                receiver.clone(),
                                                &key,
                                                &values,
                                                is_new,
                                            );
                                            call(&cont4, rt, result)
                                        }
                                    }),
                                )
                            }
                        }),
                    )
                }
            }),
        );
    }
    let env2 = env.clone();
    let cont2 = cont.clone();
    eval_expr_cps(
        rt,
        &callee,
        &env,
        sc::<Value, _>(move |rt, cres| match cres {
            Err(sig) => call(&cont2, rt, Err(sig)),
            Ok(func) => {
                let env3 = env2.clone();
                let cont3 = cont2.clone();
                let args2 = args.clone();
                eval_args_cps(
                    rt,
                    &args2,
                    &env3,
                    sc::<Vec<Value>, _>(move |rt, ares| match ares {
                        Err(sig) => call(&cont3, rt, Err(sig)),
                        Ok(values) => {
                            let this = Value::Obj(rt.global_obj);
                            let result = rt.call_value(func.clone(), this, &values, is_new);
                            call(&cont3, rt, result)
                        }
                    }),
                )
            }
        }),
    )
}

fn eval_expr_cps(
    rt: &mut Runtime,
    expr: &Expr,
    env: &Arc<Mutex<Env>>,
    cont: S<Value>,
) -> SuspendFlow {
    if !expr_has_suspend(expr) {
        let result = rt.eval_expr(expr, env);
        return call(&cont, rt, result);
    }
    let env = env.clone();
    match expr.clone() {
        Expr::Await(inner) => {
            let cont2 = cont.clone();
            let env2 = env.clone();
            eval_expr_cps(
                rt,
                &inner,
                &env,
                sc(move |rt, result| match result {
                    Err(sig) => call(&cont2, rt, Err(sig)),
                    Ok(value) => await_flow(rt, value, env2.clone(), cont2.clone()),
                }),
            )
        }
        Expr::Yield(inner) => match inner {
            None => yield_flow(rt, Value::Undefined, env.clone(), cont),
            Some(inner) => {
                let cont2 = cont.clone();
                let env2 = env.clone();
                eval_expr_cps(
                    rt,
                    &inner,
                    &env,
                    sc(move |rt, result| match result {
                        Err(sig) => call(&cont2, rt, Err(sig)),
                        Ok(value) => yield_flow(rt, value, env2, cont2.clone()),
                    }),
                )
            }
        },
        Expr::YieldStar(inner) => {
            let cont2 = cont.clone();
            let env2 = env.clone();
            eval_expr_cps(
                rt,
                &inner,
                &env,
                sc::<Value, _>(move |rt, result| match result {
                    Err(sig) => call(&cont2, rt, Err(sig)),
                    Ok(iterable) => start_yield_star(rt, iterable, env2, cont2.clone()),
                }),
            )
        }
        Expr::Binary { op, left, right } => {
            let cont2 = cont.clone();
            let env2 = env.clone();
            eval_expr_cps(
                rt,
                &left,
                &env,
                sc::<Value, _>(move |rt, lres| match lres {
                    Err(sig) => call(&cont2, rt, Err(sig)),
                    Ok(l) => {
                        let right = right.clone();
                        let env3 = env2.clone();
                        let cont3 = cont2.clone();
                        eval_expr_cps(
                            rt,
                            &right,
                            &env3,
                            sc(move |rt, rres| match rres {
                                Err(sig) => call(&cont3, rt, Err(sig)),
                                Ok(r) => {
                                    let result = rt.eval_binary(op, l.clone(), r);
                                    call(&cont3, rt, result)
                                }
                            }),
                        )
                    }
                }),
            )
        }
        Expr::Logical { op, left, right } => {
            let cont2 = cont.clone();
            let env2 = env.clone();
            eval_expr_cps(
                rt,
                &left,
                &env,
                sc::<Value, _>(move |rt, lres| match lres {
                    Err(sig) => call(&cont2, rt, Err(sig)),
                    Ok(l) => {
                        let take_right = match op {
                            LogOp::And => !truthy(&l),
                            LogOp::Or => truthy(&l),
                            LogOp::Nullish => !matches!(l, Value::Null | Value::Undefined),
                        };
                        if take_right {
                            call(&cont2, rt, Ok(l))
                        } else {
                            eval_expr_cps(rt, &right, &env2, cont2.clone())
                        }
                    }
                }),
            )
        }
        Expr::Conditional { test, then, els } => {
            let env2 = env.clone();
            let cont2 = cont.clone();
            eval_expr_cps(
                rt,
                &test,
                &env,
                sc(move |rt, tres| match tres {
                    Err(sig) => call(&cont2, rt, Err(sig)),
                    Ok(condition) => {
                        if truthy(&condition) {
                            eval_expr_cps(rt, &then, &env2, cont2.clone())
                        } else {
                            eval_expr_cps(rt, &els, &env2, cont2.clone())
                        }
                    }
                }),
            )
        }
        Expr::Sequence(items) => {
            eval_sequence_cps(rt, Arc::new(items), 0, env, cont)
        }
        Expr::Template(parts) => {
            eval_template_cps(rt, Arc::new(parts), 0, env, String::new(), cont)
        }
        Expr::Array(items) => {
            let cont2 = cont.clone();
            let list = Arc::new(items);
            eval_expr_list_cps(
                rt,
                list,
                0,
                env,
                Vec::new(),
                true,
                sc(move |rt, result| match result {
                    Err(sig) => call(&cont2, rt, Err(sig)),
                    Ok(values) => {
                        let id = rt.alloc(ObjKind::Array(values));
                        call(&cont2, rt, Ok(Value::Obj(id)))
                    }
                }),
            )
        }
        Expr::Object(entries) => {
            let id = rt.alloc(ObjKind::Object);
            eval_object_entries_cps(rt, Arc::new(entries), 0, env, id, cont)
        }
        Expr::Spread(inner) => eval_expr_cps(rt, &inner, &env, cont),
        Expr::Call { callee, args, new } => eval_call_cps(rt, *callee, args, new, env, cont),
        Expr::Member { object, prop } => {
            let cont2 = cont.clone();
            let env2 = env.clone();
            eval_expr_cps(
                rt,
                &object,
                &env,
                sc::<Value, _>(move |rt, ores| match ores {
                    Err(sig) => call(&cont2, rt, Err(sig)),
                    Ok(receiver) => {
                        let prop2 = prop.clone();
                        let env3 = env2.clone();
                        let cont3 = cont2.clone();
                        eval_member_key_cps(
                            rt,
                            &prop2,
                            &env3,
                            sc::<String, _>(move |rt, kres| match kres {
                                Err(sig) => call(&cont3, rt, Err(sig)),
                                Ok(key) => {
                                    let result = rt.read_member(receiver.clone(), &key);
                                    call(&cont3, rt, result)
                                }
                            }),
                        )
                    }
                }),
            )
        }
        Expr::OptionalMember { object, prop } => {
            let cont2 = cont.clone();
            let env2 = env.clone();
            eval_expr_cps(
                rt,
                &object,
                &env,
                sc::<Value, _>(move |rt, ores| match ores {
                    Err(sig) => call(&cont2, rt, Err(sig)),
                    Ok(receiver) => {
                        if matches!(receiver, Value::Null | Value::Undefined) {
                            return call(&cont2, rt, Ok(Value::Undefined));
                        }
                        let prop2 = prop.clone();
                        let env3 = env2.clone();
                        let cont3 = cont2.clone();
                        eval_member_key_cps(
                            rt,
                            &prop2,
                            &env3,
                            sc::<String, _>(move |rt, kres| match kres {
                                Err(sig) => call(&cont3, rt, Err(sig)),
                                Ok(key) => {
                                    let result = rt.read_member(receiver.clone(), &key);
                                    call(&cont3, rt, result)
                                }
                            }),
                        )
                    }
                }),
            )
        }
        Expr::OptionalCall { callee, args } => {
            let env2 = env.clone();
            let cont2 = cont.clone();
            eval_expr_cps(
                rt,
                &callee,
                &env,
                sc::<Value, _>(move |rt, cres| match cres {
                    Err(sig) => call(&cont2, rt, Err(sig)),
                    Ok(target) => {
                        if matches!(target, Value::Null | Value::Undefined) {
                            return call(&cont2, rt, Ok(Value::Undefined));
                        }
                        let env3 = env2.clone();
                        let cont3 = cont2.clone();
                        let args2 = args.clone();
                        eval_args_cps(
                            rt,
                            &args2,
                            &env3,
                            sc::<Vec<Value>, _>(move |rt, ares| match ares {
                                Err(sig) => call(&cont3, rt, Err(sig)),
                                Ok(values) => {
                                    let result = rt.call_value(target.clone(), Value::Undefined, &values, false);
                                    call(&cont3, rt, result)
                                }
                            }),
                        )
                    }
                }),
            )
        }
        Expr::Unary { op: UnaryOp::Delete, expr: inner, .. } => match *inner {
            Expr::Member { object, prop } => {
                let cont2 = cont.clone();
                let env2 = env.clone();
                eval_expr_cps(
                    rt,
                    &object,
                    &env,
                    sc::<Value, _>(move |rt, ores| match ores {
                        Err(sig) => call(&cont2, rt, Err(sig)),
                        Ok(receiver) => {
                            let prop2 = prop.clone();
                            let env3 = env2.clone();
                            let cont3 = cont2.clone();
                            eval_member_key_cps(
                                rt,
                                &prop2,
                                &env3,
                                sc::<String, _>(move |rt, kres| match kres {
                                    Err(sig) => call(&cont3, rt, Err(sig)),
                                    Ok(key) => {
                                        if let Value::Obj(id) = receiver {
                                            let mut object = rt.heap[id.0].lock().unwrap_or_else(|p| p.into_inner());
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
                                        call(&cont3, rt, Ok(Value::Bool(true)))
                                    }
                                }),
                            )
                        }
                    }),
                )
            }
            other => {
                let result = rt.eval_delete(&other, &env);
                call(&cont, rt, result)
            }
        },
        Expr::Unary { op, expr: inner, .. } => {
            let cont2 = cont.clone();
            let inner_c = inner.clone();
            let env_c = env.clone();
            eval_expr_cps(
                rt,
                &inner,
                &env,
                sc(move |rt, result| match result {
                    Err(sig) => call(&cont2, rt, Err(sig)),
                    Ok(value) => {
                        let result = rt.eval_unary(op, &inner_c, value, &env_c);
                        call(&cont2, rt, result)
                    }
                }),
            )
        }
        Expr::Update { op, target, prefix } => match *target {
            Expr::Ident(name) => {
                let current = rt.lookup_ident(&env, &name);
                let old = to_number(&current);
                let new_value = match op {
                    UpdateOp::Increment => old + 1.0,
                    UpdateOp::Decrement => old - 1.0,
                };
                rt.assign_ident(&env, &name, Value::Num(new_value));
                call(&cont, rt, Ok(Value::Num(if prefix { new_value } else { old })))
            }
            Expr::Member { object, prop } => {
                let cont2 = cont.clone();
                let env2 = env.clone();
                eval_expr_cps(
                    rt,
                    &object,
                    &env,
                    sc::<Value, _>(move |rt, ores| match ores {
                        Err(sig) => call(&cont2, rt, Err(sig)),
                        Ok(receiver) => {
                            let prop2 = prop.clone();
                            let env3 = env2.clone();
                            let cont3 = cont2.clone();
                            eval_member_key_cps(
                                rt,
                                &prop2,
                                &env3,
                                sc::<String, _>(move |rt, kres| match kres {
                                    Err(sig) => call(&cont3, rt, Err(sig)),
                                    Ok(key) => {
                                        let current = match rt.read_member(receiver.clone(), &key) {
                                            Ok(value) => value,
                                            Err(sig) => return call(&cont3, rt, Err(sig)),
                                        };
                                        let old = to_number(&current);
                                        let new_value = match op {
                                            UpdateOp::Increment => old + 1.0,
                                            UpdateOp::Decrement => old - 1.0,
                                        };
                                        if let Err(sig) = rt.write_member(
                                            receiver.clone(),
                                            &key,
                                            Value::Num(new_value),
                                        ) {
                                            return call(&cont3, rt, Err(sig));
                                        }
                                        call(
                                            &cont3,
                                            rt,
                                            Ok(Value::Num(if prefix { new_value } else { old })),
                                        )
                                    }
                                }),
                            )
                        }
                    }),
                )
            }
            _ => call(&cont, rt, Err(Signal::fatal("invalid update target"))),
        },
        Expr::Assign { op, target, value } => {
            if matches!(target.as_ref(), Expr::Array(_) | Expr::Object(_)) {
                if op != AssignOp::Set {
                    return call(&cont, rt, Err(Signal::fatal("invalid assignment target")));
                }
                let target2 = target.clone();
                let env2 = env.clone();
                let cont2 = cont.clone();
                eval_expr_cps(
                    rt,
                    &value,
                    &env,
                    sc::<Value, _>(move |rt, res| match res {
                        Err(sig) => call(&cont2, rt, Err(sig)),
                        Ok(rhs) => {
                            let outcome = rt
                                .assign_destructure_expr(&target2, rhs.clone(), &env2)
                                .map(|_| rhs);
                            call(&cont2, rt, outcome)
                        }
                    }),
                )
            } else {
            match *target {
            Expr::Ident(name) => {
                let current = if op == AssignOp::Set {
                    None
                } else {
                    Some(rt.lookup_ident(&env, &name))
                };
                eval_assign_rhs_cps(
                    rt,
                    op,
                    AssignSlot::Ident(name),
                    current,
                    *value,
                    env,
                    cont,
                )
            }
            Expr::Member { object, prop } => {
                let cont2 = cont.clone();
                let env2 = env.clone();
                eval_expr_cps(
                    rt,
                    &object,
                    &env,
                    sc::<Value, _>(move |rt, ores| match ores {
                        Err(sig) => call(&cont2, rt, Err(sig)),
                        Ok(receiver) => {
                            let prop2 = prop.clone();
                            let env3 = env2.clone();
                            let env_key = env3.clone();
                            let cont3 = cont2.clone();
                            eval_member_key_cps(
                                rt,
                                &prop2,
                                &env3,
                                sc::<String, _>(move |rt, kres| match kres {
                                    Err(sig) => call(&cont3, rt, Err(sig)),
                                    Ok(key) => {
                                        let current = if op == AssignOp::Set {
                                            None
                                        } else {
                                            match rt.read_member(receiver.clone(), &key) {
                                                Ok(value) => Some(value),
                                                Err(sig) => return call(&cont3, rt, Err(sig)),
                                            }
                                        };
                                        eval_assign_rhs_cps(
                                            rt,
                                            op,
                                            AssignSlot::Member(receiver.clone(), key),
                                            current,
                                            *value,
                                            env_key.clone(),
                                            cont3,
                                        )
                                    }
                                }),
                            )
                        }
                    }),
                )
            }
            _ => call(&cont, rt, Err(Signal::fatal("invalid assignment target"))),
            }
            }
        }
        other => {
            let result = rt.eval_expr(&other, &env);
            call(&cont, rt, result)
        }
    }
}

// ----- statement continuations -----------------------------------------

fn hoist_functions(rt: &mut Runtime, stmts: &[Stmt], env: &Arc<Mutex<Env>>) {
    for stmt in stmts {
        if let Stmt::Function { name, params, body, is_async, generator } = stmt {
            let user = UserFn {
                params: params.clone(),
                body: body.clone(),
                env: env.clone(),
                arrow: false,
                is_async: *is_async,
                generator: *generator,
                uses_arguments: body_uses_arguments(body),
            };
            let id = rt.alloc(ObjKind::Function {
                f: Func::User(user),
                name: Some(name.clone()),
            });
            env.lock().unwrap_or_else(|p| p.into_inner())
                .vars
                .insert(name.clone(), Value::Obj(id));
        }
    }
}

fn exec_stmts_cps(
    rt: &mut Runtime,
    stmts: &[Stmt],
    env: Arc<Mutex<Env>>,
    cont: S<Value>,
) -> SuspendFlow {
    hoist_functions(rt, stmts, &env);
    let list = Arc::new(stmts.to_vec());
    exec_stmts_from_cps(rt, list, 0, env, cont)
}

fn exec_stmts_from_cps(
    rt: &mut Runtime,
    stmts: Arc<Vec<Stmt>>,
    index: usize,
    env: Arc<Mutex<Env>>,
    cont: S<Value>,
) -> SuspendFlow {
    if index >= stmts.len() {
        return call(&cont, rt, Ok(Value::Undefined));
    }
    let stmt = stmts[index].clone();
    if matches!(stmt, Stmt::Function { .. }) {
        return exec_stmts_from_cps(rt, stmts, index + 1, env, cont);
    }
    if let Err(sig) = rt.tick() {
        return call(&cont, rt, Err(sig));
    }
    let stmts2 = stmts.clone();
    let env2 = env.clone();
    let cont2 = cont.clone();
    let next = sc(move |rt, result| match result {
        Ok(_) => exec_stmts_from_cps(rt, stmts2, index + 1, env2, cont2),
        Err(sig) => call(&cont2, rt, Err(sig)),
    });
    exec_stmt_cps(rt, &stmt, env, next)
}

fn exec_var_cps(
    rt: &mut Runtime,
    decls: Arc<Vec<(String, Option<Expr>)>>,
    index: usize,
    env: Arc<Mutex<Env>>,
    cont: S<Value>,
) -> SuspendFlow {
    if index >= decls.len() {
        return call(&cont, rt, Ok(Value::Undefined));
    }
    let (name, init) = decls[index].clone();
    match init {
        None => {
            env.lock().unwrap_or_else(|p| p.into_inner()).vars.insert(name, Value::Undefined);
            exec_var_cps(rt, decls, index + 1, env, cont)
        }
        Some(expr) => {
            let decls2 = decls.clone();
            let env2 = env.clone();
            let cont2 = cont.clone();
            eval_expr_cps(
                rt,
                &expr,
                &env,
                sc(move |rt, result| match result {
                    Err(sig) => call(&cont2, rt, Err(sig)),
                    Ok(value) => {
                        env2.lock().unwrap_or_else(|p| p.into_inner()).vars.insert(name.clone(), value);
                        exec_var_cps(rt, decls2, index + 1, env2, cont2)
                    }
                }),
            )
        }
    }
}

fn exec_stmt_cps(
    rt: &mut Runtime,
    stmt: &Stmt,
    env: Arc<Mutex<Env>>,
    cont: S<Value>,
) -> SuspendFlow {
    if !stmt_has_suspend(stmt) {
        let result = rt.exec_stmt(stmt, env);
        return call(&cont, rt, result);
    }
    let env2 = env.clone();
    match stmt.clone() {
        Stmt::Block(body) => exec_stmts_cps(rt, &body, env, cont),
        Stmt::Label(_, body) => exec_stmt_cps(rt, &body, env, cont),
        Stmt::Var(_, decls) => exec_var_cps(rt, Arc::new(decls), 0, env, cont),
        Stmt::Expr(expr) => eval_expr_cps(rt, &expr, &env, cont),
        Stmt::Return(value) => match value {
            None => call(&cont, rt, Err(Signal::Return(Value::Undefined))),
            Some(expr) => {
                let cont2 = cont.clone();
                eval_expr_cps(
                    rt,
                    &expr,
                    &env,
                    sc(move |rt, result| match result {
                        Ok(value) => call(&cont2, rt, Err(Signal::Return(value))),
                        Err(sig) => call(&cont2, rt, Err(sig)),
                    }),
                )
            }
        },
        Stmt::Throw(expr) => {
            let cont2 = cont.clone();
            eval_expr_cps(
                rt,
                &expr,
                &env,
                sc(move |rt, result| match result {
                    Ok(value) => call(&cont2, rt, Err(Signal::Throw(value))),
                    Err(sig) => call(&cont2, rt, Err(sig)),
                }),
            )
        }
        Stmt::If { test, then, els } => {
            let cont2 = cont.clone();
            eval_expr_cps(
                rt,
                &test,
                &env,
                sc(move |rt, tres| match tres {
                    Err(sig) => call(&cont2, rt, Err(sig)),
                    Ok(condition) => {
                        if truthy(&condition) {
                            exec_stmt_cps(rt, &then, env2.clone(), cont2.clone())
                        } else if let Some(els) = &els {
                            exec_stmt_cps(rt, els, env2.clone(), cont2.clone())
                        } else {
                            call(&cont2, rt, Ok(Value::Undefined))
                        }
                    }
                }),
            )
        }
        Stmt::While { test, body } => {
            while_cps(rt, Arc::new(test), Arc::new(*body), env, cont)
        }
        Stmt::DoWhile { body, test } => {
            do_while_cps(rt, Arc::new(*body), Arc::new(test), env, cont)
        }
        Stmt::For { init, test, update, body } => {
            let test = Arc::new(test);
            let update = Arc::new(update);
            let body = Arc::new(*body);
            let start_loop: S<Value> = {
                let test = test.clone();
                let update = update.clone();
                let body = body.clone();
                let env2 = env.clone();
                let cont2 = cont.clone();
                sc(move |rt, result| match result {
                    Err(sig) => call(&cont2, rt, Err(sig)),
                    Ok(_) => for_loop_cps(
                        rt,
                        test.clone(),
                        update.clone(),
                        body.clone(),
                        env2.clone(),
                        cont2.clone(),
                    ),
                })
            };
            match init {
                None => for_loop_cps(rt, test, update, body, env, cont),
                Some(ForInit::Var(_, decls)) => {
                    exec_var_cps(rt, Arc::new(decls), 0, env, start_loop)
                }
                Some(ForInit::Expr(expr)) => {
                    let cont2 = cont.clone();
                    let env_init = env.clone();
                    eval_expr_cps(
                        rt,
                        &expr,
                        &env,
                        sc(move |rt, result| match result {
                            Err(sig) => call(&cont2, rt, Err(sig)),
                            Ok(_) => for_loop_cps(
                                rt,
                                test.clone(),
                                update.clone(),
                                body.clone(),
                                env_init.clone(),
                                cont2.clone(),
                            ),
                        }),
                    )
                }
            }
        }
        Stmt::Switch { test, cases } => {
            let cont2 = cont.clone();
            let env2 = env.clone();
            eval_expr_cps(
                rt,
                &test,
                &env,
                sc(move |rt, tres| match tres {
                    Err(sig) => call(&cont2, rt, Err(sig)),
                    Ok(discriminant) => {
                        let cases_rc = Arc::new(cases.clone());
                        let env3 = env2.clone();
                        let cont3 = cont2.clone();
                        let cases_for_find = cases_rc.clone();
                        switch_find_cps(
                            rt,
                            discriminant,
                            cases_for_find,
                            0,
                            None,
                            env2.clone(),
                            sc::<Option<usize>, _>(move |rt, found| match found {
                                Err(sig) => call(&cont3, rt, Err(sig)),
                                Ok(None) => call(&cont3, rt, Ok(Value::Undefined)),
                                Ok(Some(begin)) => exec_switch_cases_cps(
                                    rt,
                                    cases_rc.clone(),
                                    begin,
                                    env3.clone(),
                                    cont3.clone(),
                                ),
                            }),
                        )
                    }
                }),
            )
        }
        Stmt::ForEach { kind, target, iterable, body, .. } => {
            let cont2 = cont.clone();
            let env2 = env.clone();
            let target2 = Arc::new(target);
            let body2 = Arc::new(*body);
            eval_expr_cps(
                rt,
                &iterable,
                &env,
                sc(move |rt, ires| match ires {
                    Err(sig) => call(&cont2, rt, Err(sig)),
                    Ok(value) => {
                        if kind == ForEachKind::OfAwait {
                            return start_for_await(
                                rt,
                                value,
                                target2.clone(),
                                body2.clone(),
                                env2.clone(),
                                cont2.clone(),
                            );
                        }
                        let items: Result<Vec<Value>, Signal> = match kind {
                            ForEachKind::In => Ok(rt
                                .for_each_keys(&value)
                                .into_iter()
                                .map(Value::Str)
                                .collect()),
                            ForEachKind::Of => rt.for_each_values(&value),
                            ForEachKind::OfAwait => unreachable!(),
                        };
                        match items {
                            Err(sig) => call(&cont2, rt, Err(sig)),
                            Ok(items) => foreach_cps(
                                rt,
                                target2.clone(),
                                body2.clone(),
                                Arc::new(items),
                                0,
                                env2.clone(),
                                cont2.clone(),
                            ),
                        }
                    }
                }),
            )
        }
        Stmt::Destructure { pattern, init, .. } => {
            let cont2 = cont.clone();
            let env2 = env.clone();
            eval_expr_cps(
                rt,
                &init,
                &env,
                sc(move |rt, result| match result {
                    Err(sig) => call(&cont2, rt, Err(sig)),
                    Ok(value) => {
                        match rt.bind_pattern(&pattern, value, &env2) {
                            Ok(()) => call(&cont2, rt, Ok(Value::Undefined)),
                            Err(sig) => call(&cont2, rt, Err(sig)),
                        }
                    }
                }),
            )
        }
        Stmt::Break => call(&cont, rt, Err(Signal::Break)),
        Stmt::Continue => call(&cont, rt, Err(Signal::Continue)),
        Stmt::Try { body, catch, finally } => try_cps(
            rt,
            Arc::new(body),
            Arc::new(catch),
            Arc::new(finally),
            env,
            cont,
        ),
        other => {
            let result = rt.exec_stmt(&other, env2);
            call(&cont, rt, result)
        }
    }
}

fn while_cps(
    rt: &mut Runtime,
    test: Arc<Expr>,
    body: Arc<Stmt>,
    env: Arc<Mutex<Env>>,
    cont: S<Value>,
) -> SuspendFlow {
    if let Err(sig) = rt.tick() {
        return call(&cont, rt, Err(sig));
    }
    let cont2 = cont.clone();
    let env2 = env.clone();
    let test2 = test.clone();
    let body2 = body.clone();
    eval_expr_cps(
        rt,
        &test,
        &env,
        sc(move |rt, tres| match tres {
            Err(sig) => call(&cont2, rt, Err(sig)),
            Ok(condition) => {
                if !truthy(&condition) {
                    return call(&cont2, rt, Ok(Value::Undefined));
                }
                let test3 = test2.clone();
                let body3 = body2.clone();
                let env3 = env2.clone();
                let cont3 = cont2.clone();
                let after = sc(move |rt, bres| match bres {
                    Ok(_) | Err(Signal::Continue) => {
                        while_cps(rt, test3.clone(), body3.clone(), env3.clone(), cont3.clone())
                    }
                    Err(Signal::Break) => call(&cont3, rt, Ok(Value::Undefined)),
                    Err(other) => call(&cont3, rt, Err(other)),
                });
                exec_stmt_cps(rt, &body2, env2.clone(), after)
            }
        }),
    )
}

fn do_while_cps(
    rt: &mut Runtime,
    body: Arc<Stmt>,
    test: Arc<Expr>,
    env: Arc<Mutex<Env>>,
    cont: S<Value>,
) -> SuspendFlow {
    if let Err(sig) = rt.tick() {
        return call(&cont, rt, Err(sig));
    }
    let body_after = body.clone();
    let test_after = test.clone();
    let env_after = env.clone();
    let cont2 = cont.clone();
    let after = sc(move |rt, bres| match bres {
        Err(Signal::Break) => call(&cont2, rt, Ok(Value::Undefined)),
        Err(other) if !matches!(other, Signal::Continue) => call(&cont2, rt, Err(other)),
        _ => {
            let test3 = test_after.clone();
            let body3 = body_after.clone();
            let env3 = env_after.clone();
            let cont3 = cont2.clone();
            let after_test = sc(move |rt, tres| match tres {
                Err(sig) => call(&cont3, rt, Err(sig)),
                Ok(condition) => {
                    if truthy(&condition) {
                        do_while_cps(rt, body3.clone(), test3.clone(), env3.clone(), cont3.clone())
                    } else {
                        call(&cont3, rt, Ok(Value::Undefined))
                    }
                }
            });
            eval_expr_cps(rt, &test_after, &env_after, after_test)
        }
    });
    exec_stmt_cps(rt, &body, env, after)
}

fn for_loop_cps(
    rt: &mut Runtime,
    test: Arc<Option<Expr>>,
    update: Arc<Option<Expr>>,
    body: Arc<Stmt>,
    env: Arc<Mutex<Env>>,
    cont: S<Value>,
) -> SuspendFlow {
    if let Err(sig) = rt.tick() {
        return call(&cont, rt, Err(sig));
    }
    match test.as_ref() {
        None => {
            let test_after = test.clone();
            let update_after = update.clone();
            let body_after = body.clone();
            let env_after = env.clone();
            let cont2 = cont.clone();
            let after_body = sc(move |rt, bres| match bres {
                Ok(_) | Err(Signal::Continue) => for_after_body(
                    rt,
                    test_after.clone(),
                    update_after.clone(),
                    body_after.clone(),
                    env_after.clone(),
                    cont2.clone(),
                ),
                Err(Signal::Break) => call(&cont2, rt, Ok(Value::Undefined)),
                Err(other) => call(&cont2, rt, Err(other)),
            });
            exec_stmt_cps(rt, &body, env, after_body)
        }
        Some(test_expr) => {
            let test_expr = test_expr.clone();
            let test_branch = test.clone();
            let update_branch = update.clone();
            let body_branch = body.clone();
            let env_branch = env.clone();
            let cont_branch = cont.clone();
            eval_expr_cps(
                rt,
                &test_expr,
                &env,
                sc(move |rt, tres| match tres {
                    Err(sig) => call(&cont_branch, rt, Err(sig)),
                    Ok(condition) => {
                        if !truthy(&condition) {
                            call(&cont_branch, rt, Ok(Value::Undefined))
                        } else {
                            let test_inner = test_branch.clone();
                            let update_inner = update_branch.clone();
                            let body_inner = body_branch.clone();
                            let env_inner = env_branch.clone();
                            let cont_inner = cont_branch.clone();
                            let after = sc(move |rt, bres| match bres {
                                Ok(_) | Err(Signal::Continue) => for_after_body(
                                    rt,
                                    test_inner.clone(),
                                    update_inner.clone(),
                                    body_inner.clone(),
                                    env_inner.clone(),
                                    cont_inner.clone(),
                                ),
                                Err(Signal::Break) => call(&cont_inner, rt, Ok(Value::Undefined)),
                                Err(other) => call(&cont_inner, rt, Err(other)),
                            });
                            exec_stmt_cps(rt, &body_branch, env_branch.clone(), after)
                        }
                    }
                }),
            )
        }
    }
}

fn for_after_body(
    rt: &mut Runtime,
    test: Arc<Option<Expr>>,
    update: Arc<Option<Expr>>,
    body: Arc<Stmt>,
    env: Arc<Mutex<Env>>,
    cont: S<Value>,
) -> SuspendFlow {
    match update.as_ref() {
        None => for_loop_cps(rt, test, update, body, env, cont),
        Some(expr) => {
            let expr = expr.clone();
            let test2 = test.clone();
            let update2 = update.clone();
            let body2 = body.clone();
            let env2 = env.clone();
            let cont2 = cont.clone();
            eval_expr_cps(
                rt,
                &expr,
                &env,
                sc(move |rt, ures| match ures {
                    Err(sig) => call(&cont2, rt, Err(sig)),
                    Ok(_) => for_loop_cps(
                        rt,
                        test2.clone(),
                        update2.clone(),
                        body2.clone(),
                        env2.clone(),
                        cont2.clone(),
                    ),
                }),
            )
        }
    }
}

fn switch_find_cps(
    rt: &mut Runtime,
    discriminant: Value,
    cases: Arc<Vec<SwitchCase>>,
    index: usize,
    default_index: Option<usize>,
    env: Arc<Mutex<Env>>,
    cont: S<Option<usize>>,
) -> SuspendFlow {
    if index >= cases.len() {
        return call(&cont, rt, Ok(default_index));
    }
    let case = cases[index].clone();
    match case.test {
        None => switch_find_cps(
            rt,
            discriminant,
            cases,
            index + 1,
            Some(index),
            env,
            cont,
        ),
        Some(label) => {
            let cases2 = cases.clone();
            let env2 = env.clone();
            let cont2 = cont.clone();
            let disc = discriminant.clone();
            eval_expr_cps(
                rt,
                &label,
                &env,
                sc::<Value, _>(move |rt, lres| match lres {
                    Err(sig) => call(&cont2, rt, Err(sig)),
                    Ok(value) => {
                        if strict_eq(&disc, &value) {
                            call(&cont2, rt, Ok(Some(index)))
                        } else {
                            switch_find_cps(
                                rt,
                                disc.clone(),
                                cases2.clone(),
                                index + 1,
                                default_index,
                                env2.clone(),
                                cont2.clone(),
                            )
                        }
                    }
                }),
            )
        }
    }
}

fn exec_switch_cases_cps(
    rt: &mut Runtime,
    cases: Arc<Vec<SwitchCase>>,
    index: usize,
    env: Arc<Mutex<Env>>,
    cont: S<Value>,
) -> SuspendFlow {
    if index >= cases.len() {
        return call(&cont, rt, Ok(Value::Undefined));
    }
    let body = cases[index].body.clone();
    let cases2 = cases.clone();
    let env2 = env.clone();
    let cont2 = cont.clone();
    let after = sc(move |rt, result| match result {
        Ok(_) => exec_switch_cases_cps(rt, cases2.clone(), index + 1, env2.clone(), cont2.clone()),
        Err(Signal::Break) => call(&cont2, rt, Ok(Value::Undefined)),
        Err(other) => call(&cont2, rt, Err(other)),
    });
    exec_stmts_cps(rt, &body, env, after)
}

fn foreach_cps(
    rt: &mut Runtime,
    target: Arc<Pattern>,
    body: Arc<Stmt>,
    items: Arc<Vec<Value>>,
    index: usize,
    env: Arc<Mutex<Env>>,
    cont: S<Value>,
) -> SuspendFlow {
    if index >= items.len() {
        return call(&cont, rt, Ok(Value::Undefined));
    }
    if let Err(sig) = rt.tick() {
        return call(&cont, rt, Err(sig));
    }
    let item = items[index].clone();
    if let Err(sig) = rt.bind_pattern(&target, item, &env) {
        return call(&cont, rt, Err(sig));
    }
    let items2 = items.clone();
    let target2 = target.clone();
    let body2 = body.clone();
    let env2 = env.clone();
    let cont2 = cont.clone();
    let after = sc(move |rt, bres| match bres {
        Ok(_) | Err(Signal::Continue) => foreach_cps(
            rt,
            target2.clone(),
            body2.clone(),
            items2.clone(),
            index + 1,
            env2.clone(),
            cont2.clone(),
        ),
        Err(Signal::Break) => call(&cont2, rt, Ok(Value::Undefined)),
        Err(other) => call(&cont2, rt, Err(other)),
    });
    exec_stmt_cps(rt, &body, env, after)
}

fn start_for_await(
    rt: &mut Runtime,
    iterable: Value,
    target: Arc<Pattern>,
    body: Arc<Stmt>,
    env: Arc<Mutex<Env>>,
    cont: S<Value>,
) -> SuspendFlow {
    let mut method = match iterator_method(rt, &iterable, "Symbol(asyncIterator)") {
        Ok(found) => found,
        Err(sig) => return call(&cont, rt, Err(sig)),
    };
    if method.is_none() {
        method = match iterator_method(rt, &iterable, "Symbol(iterator)") {
            Ok(found) => found,
            Err(sig) => return call(&cont, rt, Err(sig)),
        };
    }
    if let Some(method) = method {
        let iterator = match rt.call_value(method, iterable.clone(), &[], false) {
            Ok(value) => value,
            Err(sig) => return call(&cont, rt, Err(sig)),
        };
        if !matches!(iterator, Value::Obj(_)) {
            let error = rt.error_value("TypeError", "async iterator is not an object");
            return call(&cont, rt, Err(Signal::Throw(error)));
        }
        return for_await_step(rt, iterator, target, body, env, cont);
    }
    match rt.for_each_values(&iterable) {
        Ok(items) => for_await_items_cps(rt, target, body, Arc::new(items), 0, env, cont),
        Err(sig) => call(&cont, rt, Err(sig)),
    }
}

fn for_await_step(
    rt: &mut Runtime,
    iterator: Value,
    target: Arc<Pattern>,
    body: Arc<Stmt>,
    env: Arc<Mutex<Env>>,
    cont: S<Value>,
) -> SuspendFlow {
    if let Err(sig) = rt.tick() {
        return call(&cont, rt, Err(sig));
    }
    let next = match iterator_method(rt, &iterator, "next") {
        Ok(Some(found)) => found,
        Ok(None) => {
            let error = rt.error_value("TypeError", "iterator has no next method");
            return call(&cont, rt, Err(Signal::Throw(error)));
        }
        Err(sig) => return call(&cont, rt, Err(sig)),
    };
    let result = match rt.call_value(next, iterator.clone(), &[], false) {
        Ok(value) => value,
        Err(sig) => return call(&cont, rt, Err(sig)),
    };
    let iterator2 = iterator.clone();
    let target2 = target.clone();
    let body2 = body.clone();
    let env2 = env.clone();
    let cont2 = cont.clone();
    if let Some(pid) = rt.is_promise(&result) {
        rt.mark_handled(pid);
        return SuspendFlow::Await(
            pid,
            rt.wrap_suspended_cont(vec![env.clone()], vec![iterator.clone()], Box::new(move |rt, settled| match settled {
                Err(sig) => call(&cont2, rt, Err(sig)),
                Ok(resolved) => for_await_result_cps(
                    rt,
                    iterator2.clone(),
                    target2.clone(),
                    body2.clone(),
                    env2.clone(),
                    cont2.clone(),
                    resolved,
                ),
            })),
        );
    }
    for_await_result_cps(rt, iterator, target, body, env, cont, result)
}

fn for_await_result_cps(
    rt: &mut Runtime,
    iterator: Value,
    target: Arc<Pattern>,
    body: Arc<Stmt>,
    env: Arc<Mutex<Env>>,
    cont: S<Value>,
    result: Value,
) -> SuspendFlow {
    let (value, done) = match iterator_result(rt, result) {
        Ok(pair) => pair,
        Err(sig) => return call(&cont, rt, Err(sig)),
    };
    if done {
        return call(&cont, rt, Ok(Value::Undefined));
    }
    let iterator2 = iterator.clone();
    let target2 = target.clone();
    let body2 = body.clone();
    let env2 = env.clone();
    let cont2 = cont.clone();
    if let Some(pid) = rt.is_promise(&value) {
        rt.mark_handled(pid);
        return SuspendFlow::Await(
            pid,
            rt.wrap_suspended_cont(vec![env2.clone()], vec![iterator2.clone(), value.clone()], Box::new(move |rt, settled| match settled {
                Err(sig) => call(&cont2, rt, Err(sig)),
                Ok(resolved) => for_await_body_cps(
                    rt,
                    iterator2.clone(),
                    target2.clone(),
                    body2.clone(),
                    env2.clone(),
                    cont2.clone(),
                    resolved,
                ),
            })),
        );
    }
    for_await_body_cps(rt, iterator, target, body, env, cont, value)
}

fn for_await_body_cps(
    rt: &mut Runtime,
    iterator: Value,
    target: Arc<Pattern>,
    body: Arc<Stmt>,
    env: Arc<Mutex<Env>>,
    cont: S<Value>,
    value: Value,
) -> SuspendFlow {
    if let Err(sig) = rt.bind_pattern(&target, value, &env) {
        return call(&cont, rt, Err(sig));
    }
    let iterator2 = iterator.clone();
    let target2 = target.clone();
    let body2 = body.clone();
    let env2 = env.clone();
    let cont2 = cont.clone();
    let after = sc(move |rt, bres| match bres {
        Ok(_) | Err(Signal::Continue) => for_await_step(
            rt,
            iterator2.clone(),
            target2.clone(),
            body2.clone(),
            env2.clone(),
            cont2.clone(),
        ),
        Err(Signal::Break) => {
            close_for_await(rt, iterator2.clone(), Ok(Value::Undefined), cont2.clone())
        }
        Err(sig @ Signal::Fatal(_)) => call(&cont2, rt, Err(sig)),
        Err(other) => close_for_await(rt, iterator2.clone(), Err(other), cont2.clone()),
    });
    exec_stmt_cps(rt, &body, env, after)
}

fn for_await_items_cps(
    rt: &mut Runtime,
    target: Arc<Pattern>,
    body: Arc<Stmt>,
    items: Arc<Vec<Value>>,
    index: usize,
    env: Arc<Mutex<Env>>,
    cont: S<Value>,
) -> SuspendFlow {
    if index >= items.len() {
        return call(&cont, rt, Ok(Value::Undefined));
    }
    if let Err(sig) = rt.tick() {
        return call(&cont, rt, Err(sig));
    }
    let item = items[index].clone();
    let target2 = target.clone();
    let body2 = body.clone();
    let items2 = items.clone();
    let env2 = env.clone();
    let cont2 = cont.clone();
    if let Some(pid) = rt.is_promise(&item) {
        rt.mark_handled(pid);
        return SuspendFlow::Await(
            pid,
            rt.wrap_suspended_cont(vec![env2.clone()], items.iter().cloned().collect(), Box::new(move |rt, settled| match settled {
                Err(sig) => call(&cont2, rt, Err(sig)),
                Ok(resolved) => for_await_item_cps(
                    rt,
                    target2.clone(),
                    body2.clone(),
                    items2.clone(),
                    index,
                    env2.clone(),
                    cont2.clone(),
                    resolved,
                ),
            })),
        );
    }
    for_await_item_cps(rt, target, body, items, index, env, cont, item)
}

fn for_await_item_cps(
    rt: &mut Runtime,
    target: Arc<Pattern>,
    body: Arc<Stmt>,
    items: Arc<Vec<Value>>,
    index: usize,
    env: Arc<Mutex<Env>>,
    cont: S<Value>,
    value: Value,
) -> SuspendFlow {
    if let Err(sig) = rt.bind_pattern(&target, value, &env) {
        return call(&cont, rt, Err(sig));
    }
    let target2 = target.clone();
    let body2 = body.clone();
    let items2 = items.clone();
    let env2 = env.clone();
    let cont2 = cont.clone();
    let after = sc(move |rt, bres| match bres {
        Ok(_) | Err(Signal::Continue) => for_await_items_cps(
            rt,
            target2.clone(),
            body2.clone(),
            items2.clone(),
            index + 1,
            env2.clone(),
            cont2.clone(),
        ),
        Err(Signal::Break) => call(&cont2, rt, Ok(Value::Undefined)),
        Err(other) => call(&cont2, rt, Err(other)),
    });
    exec_stmt_cps(rt, &body, env, after)
}

fn close_for_await(
    rt: &mut Runtime,
    iterator: Value,
    completion: Result<Value, Signal>,
    cont: S<Value>,
) -> SuspendFlow {
    let method = match iterator_method(rt, &iterator, "return") {
        Ok(Some(found)) => found,
        Ok(None) => {
            return match completion {
                Ok(value) => call(&cont, rt, Ok(value)),
                Err(sig) => call(&cont, rt, Err(sig)),
            };
        }
        Err(sig) => return call(&cont, rt, Err(sig)),
    };
    let ret = match rt.call_value(method, iterator.clone(), &[], false) {
        Ok(value) => value,
        Err(sig) => {
            return match completion {
                Ok(_) => call(&cont, rt, Err(sig)),
                Err(original) => call(&cont, rt, Err(original)),
            };
        }
    };
    let cont2 = cont.clone();
    if let Some(pid) = rt.is_promise(&ret) {
        rt.mark_handled(pid);
        return SuspendFlow::Await(
            pid,
            rt.wrap_suspended_cont(Vec::new(), vec![iterator.clone()], Box::new(move |rt, settled| match (completion, settled) {
                (Err(original), _) => call(&cont2, rt, Err(original)),
                (Ok(_), Err(Signal::Throw(reason))) => call(&cont2, rt, Err(Signal::Throw(reason))),
                (Ok(value), _) => call(&cont2, rt, Ok(value)),
            })),
        );
    }
    match completion {
        Ok(value) => call(&cont, rt, Ok(value)),
        Err(sig) => call(&cont, rt, Err(sig)),
    }
}

fn try_cps(
    rt: &mut Runtime,
    body: Arc<Vec<Stmt>>,
    catch: Arc<Option<(Option<String>, Vec<Stmt>)>>,
    finally: Arc<Option<Vec<Stmt>>>,
    env: Arc<Mutex<Env>>,
    cont: S<Value>,
) -> SuspendFlow {
    let env2 = env.clone();
    let catch2 = catch.clone();
    let finally2 = finally.clone();
    let cont2 = cont.clone();
    let after_body = sc(move |rt, body_result| {
        let finally3 = finally2.clone();
        let env4 = env2.clone();
        let cont4 = cont2.clone();
        match body_result {
            Err(Signal::Throw(thrown)) => {
                if let Some((param, catch_body)) = catch2.as_ref() {
                    let catch_env = Runtime::child_env(env2.clone());
                    if let Some(name) = param {
                        catch_env
                            .lock().unwrap_or_else(|p| p.into_inner())
                            .vars
                            .insert(name.clone(), thrown);
                    }
                    let catch_body = catch_body.clone();
                    let finally4 = finally3.clone();
                    let env5 = env2.clone();
                    let cont5 = cont4.clone();
                    let after_catch = sc(move |rt, catch_result| {
                        run_finally_cps(
                            rt,
                            finally4.clone(),
                            env5.clone(),
                            catch_result,
                            cont5.clone(),
                        )
                    });
                    exec_stmts_cps(rt, &catch_body, catch_env, after_catch)
                } else {
                    run_finally_cps(
                        rt,
                        finally3,
                        env4,
                        Err(Signal::Throw(thrown)),
                        cont4,
                    )
                }
            }
            other => run_finally_cps(rt, finally3, env4, other, cont4),
        }
    });
    exec_stmts_cps(rt, &body, env, after_body)
}

fn run_finally_cps(
    rt: &mut Runtime,
    finally: Arc<Option<Vec<Stmt>>>,
    env: Arc<Mutex<Env>>,
    prior: Result<Value, Signal>,
    cont: S<Value>,
) -> SuspendFlow {
    match finally.as_ref() {
        None => call(&cont, rt, prior),
        Some(finally_body) => {
            let finally_body = finally_body.clone();
            let cont2 = cont.clone();
            let after = sc(move |rt, fin_result| {
                let final_result = if fin_result.is_err() { fin_result } else { prior };
                call(&cont2, rt, final_result)
            });
            exec_stmts_cps(rt, &finally_body, env, after)
        }
    }
}

// ----- async function driver -------------------------------------------

pub(super) fn eval_user_async(
    rt: &mut Runtime,
    user: &UserFn,
    call_env: Arc<Mutex<Env>>,
) -> Result<Value, Signal> {
    let out = rt.pending_promise();
    let body = user.body.clone();
    let flow = exec_stmts_cps(
        rt,
        body.as_slice(),
        call_env,
        sc(|_rt, result| SuspendFlow::Done(result)),
    );
    drive_async_flow(rt, out, flow)?;
    Ok(Value::Obj(out))
}

fn drive_async_flow(
    rt: &mut Runtime,
    out: ObjId,
    flow: SuspendFlow,
) -> Result<(), Signal> {
    match flow {
        SuspendFlow::Done(Ok(value)) | SuspendFlow::Done(Err(Signal::Return(value))) => {
            rt.resolve_derived(out, value);
            Ok(())
        }
        SuspendFlow::Done(Err(Signal::Throw(reason))) => {
            rt.settle_promise(out, false, reason);
            Ok(())
        }
        SuspendFlow::Done(Err(Signal::Fatal(message))) => Err(Signal::Fatal(message)),
        SuspendFlow::Done(Err(_)) => {
            let error = rt.error_value(
                "SyntaxError",
                "illegal control flow in async function",
            );
            rt.settle_promise(out, false, error);
            Ok(())
        }
        SuspendFlow::Await(pid, cont) => {
            rt.mark_handled(pid);
            let shared: Arc<Mutex<Option<SuspendCont>>> = Arc::new(Mutex::new(Some(cont)));
            let s1 = shared.clone();
            let await_captures = [Value::Obj(out)];
            let await_slot: Arc<Mutex<Vec<ObjId>>> = Arc::new(Mutex::new(Vec::new()));
            let on_fulfilled = rt.native_await_closure("asyncAwaitFulfilled", &await_captures, await_slot.clone(), move |rt, args, _this, _new| {
                let value = args.first().cloned().unwrap_or(Value::Undefined);
                resume_async_await(rt, out, &s1, Ok(value))
            });
            let s2 = shared.clone();
            let on_rejected = rt.native_await_closure("asyncAwaitRejected", &await_captures, await_slot.clone(), move |rt, args, _this, _new| {
                let reason = args.first().cloned().unwrap_or(Value::Undefined);
                resume_async_await(rt, out, &s2, Err(Signal::Throw(reason)))
            });
            rt.attach_reaction(
                pid,
                Reaction {
                    on_fulfilled,
                    on_rejected,
                    derived: None,
                },
            );
            Ok(())
        }
        SuspendFlow::Yield(_, _) => {
            let error = rt.error_value(
                "SyntaxError",
                "yield outside a generator function",
            );
            rt.settle_promise(out, false, error);
            Ok(())
        }
    }
}

fn resume_async_await(
    rt: &mut Runtime,
    out: ObjId,
    shared: &Arc<Mutex<Option<SuspendCont>>>,
    result: Result<Value, Signal>,
) -> Result<Value, Signal> {
    let cont = shared.lock().unwrap_or_else(|p| p.into_inner()).take();
    if let Some(cont) = cont {
        let flow = cont(rt, result);
        drive_async_flow(rt, out, flow)?;
    }
    Ok(Value::Undefined)
}

// ----- generators -------------------------------------------------------

pub(super) fn make_generator_object(
    rt: &mut Runtime,
    user: &UserFn,
    call_env: Arc<Mutex<Env>>,
) -> ObjId {
    let body = user.body.clone();
    let root_env = call_env.clone();
    let start: SuspendCont = Box::new(move |rt, _input| {
        exec_stmts_cps(
            rt,
            body.as_slice(),
            call_env,
            sc(|_rt, result| SuspendFlow::Done(result)),
        )
    });
    // (job 00000643) An unstarted generator's frame env lives only in this
    // start closure; root it until the first next() invokes it.
    let start = rt.wrap_suspended_cont(vec![root_env], Vec::new(), start);
    let id = rt.alloc(ObjKind::Generator(GeneratorState {
        resume: Some(start),
        started: false,
        done: false,
        is_async: user.is_async,
    }));
    let generator_captures = [Value::Obj(id)];
    let next_fn = rt.native_closure_capturing("next", &generator_captures, move |rt, args, _this, _new| {
        call_generator_method(rt, id, "next", args)
    });
    let return_fn = rt.native_closure_capturing("return", &generator_captures, move |rt, args, _this, _new| {
        call_generator_method(rt, id, "return", args)
    });
    let throw_fn = rt.native_closure_capturing("throw", &generator_captures, move |rt, args, _this, _new| {
        call_generator_method(rt, id, "throw", args)
    });
    rt.set_prop(id, "next", next_fn);
    rt.set_prop(id, "return", return_fn);
    rt.set_prop(id, "throw", throw_fn);
    let self_ref = id;
    if user.is_async {
        let hook = rt.native_closure_capturing("iterator", &[Value::Obj(self_ref)], move |_rt, _args, _this, _new| {
            Ok(Value::Obj(self_ref))
        });
        rt.set_prop(id, "Symbol(asyncIterator)", hook);
    } else {
        let hook = rt.native_closure_capturing("iterator", &[Value::Obj(self_ref)], move |_rt, _args, _this, _new| {
            Ok(Value::Obj(self_ref))
        });
        rt.set_prop(id, "Symbol(iterator)", hook);
    }
    id
}

fn generator_flags(rt: &Runtime, id: ObjId) -> (bool, bool) {
    let object = rt.heap[id.0].lock().unwrap_or_else(|p| p.into_inner());
    if let ObjKind::Generator(state) = &object.kind {
        (state.started, state.done)
    } else {
        (false, true)
    }
}

fn generator_is_async(rt: &Runtime, id: ObjId) -> bool {
    let object = rt.heap[id.0].lock().unwrap_or_else(|p| p.into_inner());
    if let ObjKind::Generator(state) = &object.kind {
        state.is_async
    } else {
        false
    }
}

fn take_generator_resume(rt: &mut Runtime, id: ObjId) -> Option<SuspendCont> {
    let mut object = rt.heap[id.0].lock().unwrap_or_else(|p| p.into_inner());
    if let ObjKind::Generator(state) = &mut object.kind {
        state.resume.take()
    } else {
        None
    }
}

fn mark_generator_running(rt: &mut Runtime, id: ObjId) {
    let mut object = rt.heap[id.0].lock().unwrap_or_else(|p| p.into_inner());
    if let ObjKind::Generator(state) = &mut object.kind {
        state.started = true;
        state.resume = None;
    }
}

fn close_generator(rt: &mut Runtime, id: ObjId) {
    let mut object = rt.heap[id.0].lock().unwrap_or_else(|p| p.into_inner());
    if let ObjKind::Generator(state) = &mut object.kind {
        state.started = true;
        state.done = true;
        state.resume = None;
    }
}

fn suspend_generator(rt: &mut Runtime, id: ObjId, cont: SuspendCont) {
    let mut object = rt.heap[id.0].lock().unwrap_or_else(|p| p.into_inner());
    if let ObjKind::Generator(state) = &mut object.kind {
        state.started = true;
        state.done = false;
        state.resume = Some(cont);
    }
}

fn generator_result(rt: &mut Runtime, value: Value, done: bool) -> Value {
    let obj = rt.alloc(ObjKind::Object);
    rt.set_prop(obj, "value", value);
    rt.set_prop(obj, "done", Value::Bool(done));
    Value::Obj(obj)
}

fn resolve_generator_out(rt: &mut Runtime, out: ObjId, value: Value, done: bool) {
    let result = generator_result(rt, value, done);
    rt.resolve_derived(out, result);
}

fn finish_generator_flow(
    rt: &mut Runtime,
    id: ObjId,
    flow: SuspendFlow,
) -> Result<Value, Signal> {
    match flow {
        SuspendFlow::Yield(value, cont) => {
            suspend_generator(rt, id, cont);
            Ok(generator_result(rt, value, false))
        }
        SuspendFlow::Done(Ok(value)) | SuspendFlow::Done(Err(Signal::Return(value))) => {
            close_generator(rt, id);
            Ok(generator_result(rt, value, true))
        }
        SuspendFlow::Done(Err(Signal::Throw(reason))) => {
            close_generator(rt, id);
            Err(Signal::Throw(reason))
        }
        SuspendFlow::Done(Err(Signal::Fatal(message))) => Err(Signal::Fatal(message)),
        SuspendFlow::Done(Err(_)) => {
            let error = rt.error_value("SyntaxError", "illegal control flow in generator");
            close_generator(rt, id);
            Err(Signal::Throw(error))
        }
        SuspendFlow::Await(_, _) => {
            let error = rt.error_value("SyntaxError", "await is not allowed in a sync generator");
            close_generator(rt, id);
            Err(Signal::Throw(error))
        }
    }
}

pub(super) fn call_generator_method(
    rt: &mut Runtime,
    id: ObjId,
    key: &str,
    args: &[Value],
) -> Result<Value, Signal> {
    if generator_is_async(rt, id) {
        return call_async_generator_method(rt, id, key, args);
    }
    let (started, done) = generator_flags(rt, id);
    match key {
        "next" => {
            if done {
                return Ok(generator_result(rt, Value::Undefined, true));
            }
            let Some(cont) = take_generator_resume(rt, id) else {
                close_generator(rt, id);
                return Ok(generator_result(rt, Value::Undefined, true));
            };
            let sent = if started {
                args.first().cloned().unwrap_or(Value::Undefined)
            } else {
                Value::Undefined
            };
            mark_generator_running(rt, id);
            let flow = cont(rt, Ok(sent));
            finish_generator_flow(rt, id, flow)
        }
        "return" => {
            let value = args.first().cloned().unwrap_or(Value::Undefined);
            if done || !started {
                close_generator(rt, id);
                return Ok(generator_result(rt, value, true));
            }
            let Some(cont) = take_generator_resume(rt, id) else {
                close_generator(rt, id);
                return Ok(generator_result(rt, value, true));
            };
            mark_generator_running(rt, id);
            let flow = cont(rt, Err(Signal::Return(value)));
            finish_generator_flow(rt, id, flow)
        }
        "throw" => {
            let error_value = args.first().cloned().unwrap_or(Value::Undefined);
            if done || !started {
                close_generator(rt, id);
                return Err(Signal::Throw(error_value));
            }
            let Some(cont) = take_generator_resume(rt, id) else {
                close_generator(rt, id);
                return Err(Signal::Throw(error_value));
            };
            mark_generator_running(rt, id);
            let flow = cont(rt, Err(Signal::Throw(error_value)));
            finish_generator_flow(rt, id, flow)
        }
        _ => Err(Signal::Throw(rt.error_value(
            "TypeError",
            &format!("generator method {key} is not supported"),
        ))),
    }
}

fn call_async_generator_method(
    rt: &mut Runtime,
    id: ObjId,
    key: &str,
    args: &[Value],
) -> Result<Value, Signal> {
    let (started, done) = generator_flags(rt, id);
    let out = rt.pending_promise();
    match key {
        "next" => {
            if done {
                resolve_generator_out(rt, out, Value::Undefined, true);
                return Ok(Value::Obj(out));
            }
            let Some(cont) = take_generator_resume(rt, id) else {
                close_generator(rt, id);
                resolve_generator_out(rt, out, Value::Undefined, true);
                return Ok(Value::Obj(out));
            };
            let sent = if started {
                args.first().cloned().unwrap_or(Value::Undefined)
            } else {
                Value::Undefined
            };
            mark_generator_running(rt, id);
            let flow = cont(rt, Ok(sent));
            drive_async_generator_flow(rt, id, out, flow)?;
            Ok(Value::Obj(out))
        }
        "return" => {
            let value = args.first().cloned().unwrap_or(Value::Undefined);
            if done || !started {
                close_generator(rt, id);
                resolve_generator_out(rt, out, value, true);
                return Ok(Value::Obj(out));
            }
            let Some(cont) = take_generator_resume(rt, id) else {
                close_generator(rt, id);
                resolve_generator_out(rt, out, value, true);
                return Ok(Value::Obj(out));
            };
            mark_generator_running(rt, id);
            let flow = cont(rt, Err(Signal::Return(value)));
            drive_async_generator_flow(rt, id, out, flow)?;
            Ok(Value::Obj(out))
        }
        "throw" => {
            let error_value = args.first().cloned().unwrap_or(Value::Undefined);
            if done || !started {
                close_generator(rt, id);
                rt.settle_promise(out, false, error_value);
                return Ok(Value::Obj(out));
            }
            let Some(cont) = take_generator_resume(rt, id) else {
                close_generator(rt, id);
                rt.settle_promise(out, false, error_value);
                return Ok(Value::Obj(out));
            };
            mark_generator_running(rt, id);
            let flow = cont(rt, Err(Signal::Throw(error_value)));
            drive_async_generator_flow(rt, id, out, flow)?;
            Ok(Value::Obj(out))
        }
        _ => Err(Signal::Throw(rt.error_value(
            "TypeError",
            &format!("generator method {key} is not supported"),
        ))),
    }
}

fn drive_async_generator_flow(
    rt: &mut Runtime,
    id: ObjId,
    out: ObjId,
    flow: SuspendFlow,
) -> Result<(), Signal> {
    match flow {
        SuspendFlow::Done(Ok(value)) | SuspendFlow::Done(Err(Signal::Return(value))) => {
            close_generator(rt, id);
            resolve_generator_out(rt, out, value, true);
            Ok(())
        }
        SuspendFlow::Done(Err(Signal::Throw(reason))) => {
            close_generator(rt, id);
            rt.settle_promise(out, false, reason);
            Ok(())
        }
        SuspendFlow::Done(Err(Signal::Fatal(message))) => Err(Signal::Fatal(message)),
        SuspendFlow::Done(Err(_)) => {
            let error = rt.error_value("SyntaxError", "illegal control flow in async generator");
            close_generator(rt, id);
            rt.settle_promise(out, false, error);
            Ok(())
        }
        SuspendFlow::Await(pid, cont) => {
            rt.mark_handled(pid);
            let shared: Arc<Mutex<Option<SuspendCont>>> = Arc::new(Mutex::new(Some(cont)));
            let s1 = shared.clone();
            let await_captures = [Value::Obj(out), Value::Obj(id)];
            let await_slot: Arc<Mutex<Vec<ObjId>>> = Arc::new(Mutex::new(Vec::new()));
            let on_fulfilled = rt.native_await_closure(
                "asyncGeneratorAwaitFulfilled",
                &await_captures,
                await_slot.clone(),
                move |rt, args, _this, _new| {
                    let value = args.first().cloned().unwrap_or(Value::Undefined);
                    resume_async_generator(rt, id, out, &s1, Ok(value))
                },
            );
            let s2 = shared.clone();
            let on_rejected = rt.native_await_closure(
                "asyncGeneratorAwaitRejected",
                &await_captures,
                await_slot.clone(),
                move |rt, args, _this, _new| {
                    let reason = args.first().cloned().unwrap_or(Value::Undefined);
                    resume_async_generator(rt, id, out, &s2, Err(Signal::Throw(reason)))
                },
            );
            rt.attach_reaction(
                pid,
                Reaction {
                    on_fulfilled,
                    on_rejected,
                    derived: None,
                },
            );
            Ok(())
        }
        SuspendFlow::Yield(value, cont) => {
            if let Some(pid) = rt.is_promise(&value) {
                rt.mark_handled(pid);
                let shared: Arc<Mutex<Option<SuspendCont>>> =
                    Arc::new(Mutex::new(Some(cont)));
                let s1 = shared.clone();
                let yield_captures = [Value::Obj(out), Value::Obj(id)];
                let yield_slot: Arc<Mutex<Vec<ObjId>>> = Arc::new(Mutex::new(Vec::new()));
                let on_fulfilled = rt.native_await_closure(
                    "asyncGeneratorYieldFulfilled",
                    &yield_captures,
                    yield_slot.clone(),
                    move |rt, args, _this, _new| {
                        let value = args.first().cloned().unwrap_or(Value::Undefined);
                        let cont = s1.lock().unwrap_or_else(|p| p.into_inner()).take();
                        if let Some(cont) = cont {
                            suspend_generator(rt, id, cont);
                            resolve_generator_out(rt, out, value, false);
                        }
                        Ok(Value::Undefined)
                    },
                );
                let s2 = shared.clone();
                let on_rejected = rt.native_await_closure(
                    "asyncGeneratorYieldRejected",
                    &yield_captures,
                    yield_slot.clone(),
                    move |rt, args, _this, _new| {
                        let reason = args.first().cloned().unwrap_or(Value::Undefined);
                        resume_async_generator(rt, id, out, &s2, Err(Signal::Throw(reason)))
                    },
                );
                rt.attach_reaction(
                    pid,
                    Reaction {
                        on_fulfilled,
                        on_rejected,
                        derived: None,
                    },
                );
                Ok(())
            } else {
                suspend_generator(rt, id, cont);
                resolve_generator_out(rt, out, value, false);
                Ok(())
            }
        }
    }
}

fn resume_async_generator(
    rt: &mut Runtime,
    id: ObjId,
    out: ObjId,
    shared: &Arc<Mutex<Option<SuspendCont>>>,
    result: Result<Value, Signal>,
) -> Result<Value, Signal> {
    let cont = shared.lock().unwrap_or_else(|p| p.into_inner()).take();
    if let Some(cont) = cont {
        let flow = cont(rt, result);
        drive_async_generator_flow(rt, id, out, flow)?;
    }
    Ok(Value::Undefined)
}

