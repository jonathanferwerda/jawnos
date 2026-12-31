//! `jawn-utility`: the utility controller model as a JSON filter, so a
//! fixture can be diffed against the Perl output byte for byte.
//!
//! Usage: `jawn-utility <mode> < request.json > response.json`
//!
//! Modes (request on stdin, response JSON on stdout):
//! - `plan`        — `{controls, machine, now, pass_cap?, callable?}` ->
//!   `{machine, now, pass_cap, pools, jobs, selected, pending, fingerprint}`
//! - `fingerprint` — a controls blob (or `{controls}`) ->
//!   `{fingerprint, stable}`
//! - `encode`      — any JSON value -> `{encoded}` (canonical encoding)
//! - `window`      — `{samples, new, limit?}` -> `{window, average}`
//! - `apply-run`   — `{job, run:{started_ms, finished_ms, success, effect?,
//!   runtime_ms, cpu_ms}}` -> the stamped job object
//! - `policy`      — `{job, base_interval?, policy?, line?, due_ms?, period_ms?,
//!   now?, nudge_ms?}` -> the caller-policy pace (`interval`), the gate
//!   verdict (`gate_verdict`/`gate_hold_ms`), `clamp_due_ms` and
//!   `nudge_due_ms`. `plan` also accepts an optional `policy` object.
//! - `bridge` (alias `--bridge`) — persistent line mode: one JSON request
//!   per line on stdin, one flushed JSON response per line on stdout until
//!   EOF (see `src/bridge.rs`).

mod bridge;

use jawn_utility::{
    apply_run, clamp_due_ms, controls_fingerprint, encode_canonical, gate_hold_ms,
    gate_verdict, nudge_due_ms, perl_int, plan, plan_with_policy, policy_interval,
    runtime_window, stable_controls, JobPlan, Policy, RunUpdate,
};
use serde_json::{json, Map, Value};
use std::collections::HashSet;
use std::io::Read;

fn job_json(j: &JobPlan) -> Value {
    json!({
        "name": j.name,
        "pool": j.pool,
        "interval_seconds": j.interval_seconds,
        "effective_seconds": j.effective_seconds,
        "anchor_ms": j.anchor_ms,
        "due_ms": j.due_ms,
        "due": j.due,
    })
}

fn pool_json(p: &jawn_utility::Pool) -> Value {
    json!({"id": p.id, "label": p.label, "seconds": p.seconds})
}

fn num_or(n: f64, _v: &Value) -> Value {
    if n.fract() == 0.0 && n.abs() < 9.007_199_254_740_992e15 {
        json!(n as i64)
    } else {
        serde_json::Number::from_f64(n).map_or(Value::Null, Value::Number)
    }
}

fn run_mode(mode: &str, input: &Value) -> Result<Value, String> {
    match mode {
        "plan" => run_plan(input),
        "policy" => run_policy(input),
        "fingerprint" => {
            let controls = unwrap_controls(input);
            Ok(json!({
                "fingerprint": controls_fingerprint(controls),
                "stable": stable_controls(controls),
            }))
        }
        "encode" => Ok(json!({"encoded": encode_canonical(input)})),
        "window" => {
            let obj = input
                .as_object()
                .ok_or_else(|| "window needs an object".to_string())?;
            let (window, average) = runtime_window(
                obj.get("samples"),
                obj.get("new"),
                obj.get("limit"),
            );
            Ok(json!({
                "window": window.iter().map(|n| num_or(*n, input)).collect::<Vec<_>>(),
                "average": average,
            }))
        }
        "apply-run" => {
            let obj = input
                .as_object()
                .ok_or_else(|| "apply-run needs an object".to_string())?;
            let mut job = obj
                .get("job")
                .cloned()
                .ok_or_else(|| "apply-run needs a job".to_string())?;
            let run = obj
                .get("run")
                .and_then(Value::as_object)
                .ok_or_else(|| "apply-run needs a run object".to_string())?;
            let get_i64 = |k: &str| -> Result<i64, String> {
                run.get(k)
                    .and_then(Value::as_i64)
                    .ok_or_else(|| format!("run.{k} is not an integer"))
            };
            apply_run(
                &mut job,
                &RunUpdate {
                    started_ms: get_i64("started_ms")?,
                    finished_ms: get_i64("finished_ms")?,
                    success: run
                        .get("success")
                        .and_then(Value::as_bool)
                        .ok_or_else(|| "run.success is not a boolean".to_string())?,
                    effect: run.get("effect").and_then(Value::as_str).map(str::to_string),
                    runtime_ms: get_i64("runtime_ms")?,
                    cpu_ms: get_i64("cpu_ms")?,
                },
            );
            Ok(job)
        }
        _ => Err(format!("unknown mode {mode}")),
    }
}

fn unwrap_controls(input: &Value) -> &Value {
    input
        .as_object()
        .and_then(|o| o.get("controls"))
        .unwrap_or(input)
}

fn run_policy(input: &Value) -> Result<Value, String> {
    let obj: &Map<String, Value> = input
        .as_object()
        .ok_or_else(|| "policy needs an object".to_string())?;
    let job = obj.get("job").and_then(Value::as_str).unwrap_or("");
    let base = obj
        .get("base_interval")
        .or_else(|| obj.get("interval"))
        .map(perl_int)
        .unwrap_or(0);
    let policy = obj.get("policy").map(Policy::from_value).unwrap_or_default();
    let line = obj.get("line").and_then(Value::as_str);
    let nudge = match (
        obj.get("now").and_then(Value::as_i64),
        obj.get("nudge_ms").and_then(Value::as_i64),
    ) {
        (Some(now), Some(stamp)) => nudge_due_ms(job, now, stamp),
        _ => None,
    };
    let clamp = match (
        obj.get("due_ms").and_then(Value::as_i64),
        obj.get("now").and_then(Value::as_i64),
        obj.get("period_ms").and_then(Value::as_i64),
    ) {
        (Some(due), Some(now), Some(period)) => Some(clamp_due_ms(due, now, period)),
        _ => None,
    };
    Ok(json!({
        "job": job,
        "interval": policy_interval(job, base, &policy),
        "gate_verdict": gate_verdict(job, line),
        "gate_hold_ms": gate_hold_ms(job, line),
        "nudge_due_ms": nudge,
        "clamp_due_ms": clamp,
    }))
}

fn run_plan(input: &Value) -> Result<Value, String> {
    let obj: &Map<String, Value> = input
        .as_object()
        .ok_or_else(|| "plan needs an object".to_string())?;
    let controls = unwrap_controls(input);
    let machine = obj
        .get("machine")
        .and_then(Value::as_str)
        .ok_or_else(|| "plan needs a machine".to_string())?;
    let now = obj
        .get("now")
        .and_then(Value::as_i64)
        .ok_or_else(|| "plan needs now (epoch ms)".to_string())?;
    let row = controls
        .as_object()
        .and_then(|c| c.get(machine))
        .cloned()
        .unwrap_or(Value::Null);
    let callable: Option<HashSet<String>> = obj.get("callable").and_then(|v| {
        v.as_array().map(|list| {
            list.iter()
                .filter_map(Value::as_str)
                .map(str::to_string)
                .collect()
        })
    });
    let plan = match obj.get("policy") {
        Some(policy_value) => {
            let policy = Policy::from_value(policy_value);
            plan_with_policy(&row, now, obj.get("pass_cap"), callable.as_ref(), Some(&policy))
        }
        None => plan(&row, now, obj.get("pass_cap"), callable.as_ref()),
    };
    Ok(json!({
        "machine": machine,
        "now": now,
        "pass_cap": plan.pass_cap,
        "pools": plan.pools.iter().map(pool_json).collect::<Vec<_>>(),
        "jobs": plan.jobs.iter().map(job_json).collect::<Vec<_>>(),
        "selected": plan.selected,
        "pending": plan.pending,
        "fingerprint": controls_fingerprint(controls),
    }))
}

fn main() {
    let mode = std::env::args().nth(1).unwrap_or_else(|| "plan".to_string());
    if mode == "bridge" || mode == "--bridge" {
        let stdin = std::io::stdin();
        let stdout = std::io::stdout();
        match bridge::serve(stdin.lock(), stdout.lock()) {
            Ok(_) => return,
            Err(e) => {
                eprintln!("jawn-utility: bridge: {e}");
                std::process::exit(2);
            }
        }
    }
    let mut text = String::new();
    if std::io::stdin().read_to_string(&mut text).is_err() {
        eprintln!("jawn-utility: cannot read stdin");
        std::process::exit(2);
    }
    let input: Value = match serde_json::from_str(&text) {
        Ok(v) => v,
        Err(e) => {
            eprintln!("jawn-utility: stdin is not JSON: {e}");
            std::process::exit(2);
        }
    };
    match run_mode(&mode, &input) {
        Ok(out) => {
            println!(
                "{}",
                serde_json::to_string(&out).unwrap_or_else(|_| "null".to_string())
            );
        }
        Err(e) => {
            eprintln!("jawn-utility: {e}");
            std::process::exit(2);
        }
    }
}
