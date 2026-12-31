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
//! - `schedule`    — `{key, row}` or `{key, controls, machine?}` -> caches
//!   the machine row in the process under `key` (the bridge keeps it across
//!   lines) -> `{ok, key, jobs}`.
//! - `due`         — `{key, now, pass_cap?, policy?, anchors?: [[name,
//!   last_run, last_attempt], ...], selection?}` -> one runner tick from the
//!   cached schedule (a `row`/`controls` inline is allowed when there is no
//!   cached key): `{ok, key?, now, pass_cap, jobs:[[name, effective_ms,
//!   due_ms], ...], selected?, pending?}`.

mod bridge;

use jawn_utility::{
    apply_run, clamp_due_ms, controls_fingerprint, encode_canonical, gate_hold_ms,
    gate_verdict, nudge_due_ms, perl_int, plan, plan_with_policy, policy_interval,
    runtime_window, stable_controls, JobPlan, Policy, RunUpdate,
};
use serde_json::{json, Map, Value};
use std::collections::{HashMap, HashSet};
use std::io::Read;

/// Per-process state for the stateful cutover modes (`schedule` / `due`):
/// the machine row the bridge was given under each key, and the last
/// effective/due values it sent so a tick answers only the deltas.
#[derive(Default)]
pub(crate) struct State {
    schedules: HashMap<String, CachedSchedule>,
}

#[derive(Default, Clone)]
struct CachedSchedule {
    row: Value,
    eff: HashMap<String, i64>,
    due: HashMap<String, i64>,
}

pub(crate) fn run_mode_state(mode: &str, input: &Value, state: &mut State) -> Result<Value, String> {
    match mode {
        "schedule" => run_schedule(input, state),
        "due" => run_due(input, state),
        "apply-run" => run_apply_run_state(input, state),
        _ => run_mode(mode, input),
    }
}

fn parse_run(obj: &Map<String, Value>) -> Result<RunUpdate, String> {
    let run = obj
        .get("run")
        .and_then(Value::as_object)
        .ok_or_else(|| "apply-run needs a run object".to_string())?;
    let get_i64 = |k: &str| -> Result<i64, String> {
        run.get(k)
            .and_then(Value::as_i64)
            .ok_or_else(|| format!("run.{k} is not an integer"))
    };
    Ok(RunUpdate {
        started_ms: get_i64("started_ms")?,
        finished_ms: get_i64("finished_ms")?,
        success: run
            .get("success")
            .and_then(Value::as_bool)
            .ok_or_else(|| "run.success is not a boolean".to_string())?,
        effect: run
            .get("effect")
            .and_then(Value::as_str)
            .map(str::to_string),
        runtime_ms: get_i64("runtime_ms")?,
        cpu_ms: get_i64("cpu_ms")?,
    })
}

/// `apply-run` with a cached schedule: `{key, name, run}` stamps the cached job
/// in place and answers only the stamped fields (not the whole job), so the
/// per-run round trip stays small and the cache's anchors follow the runs.
fn run_apply_run_state(input: &Value, state: &mut State) -> Result<Value, String> {
    let obj = input
        .as_object()
        .ok_or_else(|| "apply-run needs an object".to_string())?;
    let key = obj.get("key").and_then(Value::as_str).filter(|k| !k.is_empty());
    let name = obj.get("name").and_then(Value::as_str).filter(|n| !n.is_empty());
    if let (Some(key), Some(name)) = (key, name) {
        if let Some(cache) = state.schedules.get_mut(key) {
            let mut job = cache
                .row
                .as_object()
                .and_then(|r| r.get(name))
                .cloned()
                .unwrap_or(Value::Null);
            if job.is_object() {
                let run = parse_run(obj)?;
                apply_run(&mut job, &run);
                if let Some(row) = cache.row.as_object_mut() {
                    row.insert(name.to_string(), job.clone());
                }
                let mut out = Map::new();
                if let Some(job_obj) = job.as_object() {
                    for k in [
                        "last_attempt",
                        "last_run",
                        "last_runtime",
                        "last_cpu",
                        "last_runtimes",
                        "last_cpus",
                        "runtime_avg",
                        "cpu_avg",
                        "last_effect",
                    ] {
                        if let Some(v) = job_obj.get(k) {
                            out.insert(k.to_string(), v.clone());
                        }
                    }
                }
                return Ok(Value::Object(out));
            }
        }
    }
    run_mode("apply-run", input)
}

fn job_json(j: &JobPlan) -> Value {
    json!({
        "name": j.name,
        "pool": j.pool,
        "interval_seconds": seconds_json(j.interval_ms),
        "effective_seconds": seconds_json(j.effective_ms),
        "interval_ms": j.interval_ms,
        "effective_ms": j.effective_ms,
        "anchor_ms": j.anchor_ms,
        "due_ms": j.due_ms,
        "due": j.due,
    })
}

/// Whole seconds as a JSON integer when the pace is a whole number of
/// seconds, else fractional seconds (e.g. 500 ms -> 0.5) so the Perl audit
/// and a fractional pace compare equal (F11).
fn seconds_json(ms: i64) -> Value {
    if ms % 1000 == 0 {
        json!(ms / 1000)
    } else {
        json!(ms as f64 / 1000.0)
    }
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

fn row_from_request(obj: &Map<String, Value>) -> Option<Value> {
    if let Some(row) = obj.get("row") {
        if row.is_object() {
            return Some(row.clone());
        }
    }
    let machine = obj.get("machine").and_then(Value::as_str).unwrap_or("self");
    obj.get("controls")
        .and_then(Value::as_object)
        .and_then(|c| c.get(machine))
        .cloned()
}

/// `schedule`: cache the machine row under the caller's key so `due` can
/// answer a tick without resending the row (the row is sent only when its
/// config changes). Request `{key, row}` or `{key, controls, machine?}`.
fn run_schedule(input: &Value, state: &mut State) -> Result<Value, String> {
    let obj = input
        .as_object()
        .ok_or_else(|| "schedule needs an object".to_string())?;
    let key = obj
        .get("key")
        .and_then(Value::as_str)
        .filter(|k| !k.is_empty())
        .ok_or_else(|| "schedule needs a key".to_string())?;
    let row = row_from_request(obj)
        .ok_or_else(|| "schedule needs a row or controls".to_string())?;
    let jobs = row
        .as_object()
        .map(|o| o.keys().filter(|k| !k.starts_with("__")).count())
        .unwrap_or(0);
    state.schedules.insert(
        key.to_string(),
        CachedSchedule {
            row,
            ..Default::default()
        },
    );
    Ok(json!({"ok": true, "key": key, "jobs": jobs}))
}

/// `due`: answer one runner tick from the cached schedule for `key`, applying
/// any `anchors` delta `[[name, last_run, last_attempt], ...]` first, with
/// the caller policy. Response: `{ok, key, now, pass_cap, eff:[[name,
/// effective_ms], ...changed], due:[[name, due_ms], ...changed]}` plus
/// `selected`/`pending` when `selection` is truthy. A `row`/`controls`
/// inline instead of a cached key is allowed for single-shot use.
fn run_due(input: &Value, state: &mut State) -> Result<Value, String> {
    let obj = input
        .as_object()
        .ok_or_else(|| "due needs an object".to_string())?;
    let now = obj
        .get("now")
        .and_then(Value::as_i64)
        .ok_or_else(|| "due needs now (epoch ms)".to_string())?;
    let key = obj.get("key").and_then(Value::as_str).filter(|k| !k.is_empty());
    let mut cache = match key.and_then(|k| state.schedules.get(k).cloned()) {
        Some(cache) => cache,
        None => match row_from_request(obj) {
            Some(row) => CachedSchedule {
                row,
                ..Default::default()
            },
            None => {
                return Err("due needs a cached key (schedule first) or a row/controls".to_string())
            }
        },
    };
    if let Some(Value::Array(list)) = obj.get("anchors") {
        if let Some(row_obj) = cache.row.as_object_mut() {
            for item in list {
                let Some(pair) = item.as_array() else { continue };
                let (Some(name), Some(last_run), Some(last_attempt)) = (
                    pair.first().and_then(Value::as_str),
                    pair.get(1).map(perl_int),
                    pair.get(2).map(perl_int),
                ) else {
                    continue;
                };
                if let Some(Value::Object(job)) = row_obj.get_mut(name) {
                    if last_run > 0 {
                        job.insert("last_run".into(), json!(last_run));
                    } else {
                        job.remove("last_run");
                    }
                    if last_attempt > 0 {
                        job.insert("last_attempt".into(), json!(last_attempt));
                    } else {
                        job.remove("last_attempt");
                    }
                }
            }
        }
    }
    let policy = obj.get("policy").map(Policy::from_value).unwrap_or_default();
    let callable: Option<HashSet<String>> = obj.get("callable").and_then(|v| {
        v.as_array().map(|list| {
            list.iter()
                .filter_map(Value::as_str)
                .map(str::to_string)
                .collect()
        })
    });
    let plan = plan_with_policy(
        &cache.row,
        now,
        obj.get("pass_cap"),
        callable.as_ref(),
        Some(&policy),
    );
    let mut eff_now: HashMap<String, i64> = HashMap::new();
    let mut due_now: HashMap<String, i64> = HashMap::new();
    for j in &plan.jobs {
        eff_now.insert(j.name.clone(), j.effective_ms);
        due_now.insert(j.name.clone(), j.due_ms);
    }
    let mut eff_delta: Vec<Value> = Vec::new();
    for (name, ms) in &eff_now {
        if cache.eff.get(name) != Some(ms) {
            eff_delta.push(json!([name, ms]));
        }
    }
    let mut due_delta: Vec<Value> = Vec::new();
    for (name, ms) in &due_now {
        if cache.due.get(name) != Some(ms) {
            due_delta.push(json!([name, ms]));
        }
    }
    cache.eff = eff_now;
    cache.due = due_now;
    if let Some(k) = key {
        state.schedules.insert(k.to_string(), cache);
    }
    let mut out = Map::new();
    out.insert("ok".into(), Value::Bool(true));
    if let Some(k) = key {
        out.insert("key".into(), Value::String(k.to_string()));
    }
    out.insert("now".into(), json!(now));
    out.insert("pass_cap".into(), json!(plan.pass_cap));
    out.insert("eff".into(), Value::Array(eff_delta));
    out.insert("due".into(), Value::Array(due_delta));
    if adopt_flag(obj, "selection") {
        out.insert("selected".into(), json!(plan.selected));
        out.insert("pending".into(), json!(plan.pending));
    }
    Ok(Value::Object(out))
}

fn run_mode(mode: &str, input: &Value) -> Result<Value, String> {
    match mode {
        "plan" => run_plan(input),
        "policy" => run_policy(input),
        "adopt" => run_adopt(input),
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
            let run = parse_run(obj)?;
            apply_run(&mut job, &run);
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

fn adopt_flag(obj: &Map<String, Value>, key: &str) -> bool {
    match obj.get(key) {
        Some(Value::Bool(flag)) => *flag,
        Some(Value::Number(n)) => n.as_f64().map(|f| f != 0.0).unwrap_or(false),
        Some(Value::String(s)) => !(s.is_empty() || s == "0"),
        Some(Value::Array(_)) | Some(Value::Object(_)) => true,
        Some(Value::Null) | None => false,
    }
}

fn adopt_int(obj: &Map<String, Value>, key: &str) -> i64 {
    obj.get(key).map(jawn_utility::perl_int).unwrap_or(0)
}

/// The `adopt` mode: the settings adoption and migration model (F6).
/// Request fields select the operations to run over the supplied row,
/// legacy row, defaults, controls and runtime; the response carries
/// `changed` (any mutation changed something), the mutated `row` / `controls`
/// / `jobs` / `runtime` when supplied, and each operation's own answer.
fn run_adopt(input: &Value) -> Result<Value, String> {
    let obj = input
        .as_object()
        .ok_or_else(|| "adopt needs an object".to_string())?;
    let mut out = Map::new();
    let mut changed = false;
    let mut row = obj.get("row").cloned();
    let defaults = obj.get("defaults").cloned().unwrap_or(Value::Null);

    let row_ops = ["relay_ungroup", "clothesline", "navigation", "merge_defaults", "inherit"];
    if row_ops.iter().any(|key| adopt_flag(obj, key)) {
        let row_ref = row
            .as_mut()
            .ok_or_else(|| "adopt needs a row object".to_string())?;
        if adopt_flag(obj, "relay_ungroup") {
            let result = jawn_utility::relay_ungroup(row_ref);
            out.insert("relay_ungroup".into(), Value::Bool(result));
            changed |= result;
        }
        if adopt_flag(obj, "clothesline") {
            let result = jawn_utility::clothesline_retire(row_ref);
            out.insert("clothesline".into(), Value::Bool(result));
            changed |= result;
        }
        if adopt_flag(obj, "navigation") {
            let result = jawn_utility::navigation_default_migration(row_ref);
            out.insert("navigation".into(), Value::Bool(result));
            changed |= result;
        }
        if adopt_flag(obj, "merge_defaults") {
            let result = jawn_utility::merge_defaults(row_ref, &defaults);
            out.insert("merge_defaults".into(), Value::Bool(result));
            changed |= result;
        }
        if adopt_flag(obj, "inherit") {
            let legacy = obj.get("legacy").cloned().unwrap_or(Value::Null);
            let result = jawn_utility::inherit_pristine(row_ref, &legacy, &defaults);
            out.insert("inherit".into(), Value::Bool(result));
            changed |= result;
        }
    }
    if adopt_flag(obj, "pristine") {
        let row_ref = row
            .as_ref()
            .ok_or_else(|| "adopt pristine needs a row object".to_string())?;
        out.insert(
            "pristine".into(),
            Value::Bool(jawn_utility::is_pristine_row(row_ref, &defaults)),
        );
    }
    if adopt_flag(obj, "bare_jobs") {
        let row_ref = row
            .as_ref()
            .ok_or_else(|| "adopt bare_jobs needs a row object".to_string())?;
        let names = jawn_utility::bare_jobs(row_ref);
        out.insert(
            "bare_jobs".into(),
            Value::Array(names.into_iter().map(Value::String).collect()),
        );
    }
    if adopt_flag(obj, "prune") {
        let device_types: Vec<String> = obj
            .get("device_types")
            .and_then(Value::as_array)
            .map(|list| {
                list.iter()
                    .filter_map(Value::as_str)
                    .map(str::to_string)
                    .collect()
            })
            .unwrap_or_default();
        let mut controls = obj
            .get("controls")
            .cloned()
            .ok_or_else(|| "adopt prune needs controls".to_string())?;
        let removed = jawn_utility::prune_device_rows(&mut controls, &device_types, &defaults);
        changed |= !removed.is_empty();
        out.insert(
            "removed".into(),
            Value::Array(removed.into_iter().map(Value::String).collect()),
        );
        out.insert("controls".into(), controls);
    }
    if adopt_flag(obj, "needs_adoption") {
        let adopted = obj
            .get("adopted")
            .map(jawn_utility::perl_truthy)
            .unwrap_or(false);
        let row_lc = adopt_int(obj, "row_lc");
        let runtime_lc = adopt_int(obj, "runtime_lc");
        out.insert(
            "needs_adoption".into(),
            Value::Bool(jawn_utility::row_needs_adoption(adopted, row_lc, runtime_lc)),
        );
    }
    if adopt_flag(obj, "adopt_runtime") {
        let mut jobs = obj
            .get("jobs")
            .cloned()
            .or_else(|| row.clone())
            .ok_or_else(|| "adopt adopt_runtime needs jobs".to_string())?;
        let count = jawn_utility::adopt_runtime(
            &mut jobs,
            adopt_int(obj, "now_ms"),
            adopt_int(obj, "process_start_ms"),
        );
        changed |= count > 0;
        out.insert("adopt_runtime".into(), json!(count));
        out.insert("jobs".into(), jobs);
    }
    if adopt_flag(obj, "status") {
        out.insert(
            "status".into(),
            Value::String(
                jawn_utility::status_for(
                    adopt_int(obj, "now_ms"),
                    adopt_int(obj, "last_run_ms"),
                    adopt_int(obj, "effective_seconds"),
                )
                .to_string(),
            ),
        );
    }
    if adopt_flag(obj, "runtime_stamped") {
        let mut runtime = obj
            .get("runtime")
            .cloned()
            .unwrap_or_else(|| Value::Object(Map::new()));
        let returned = jawn_utility::runtime_stamped(&mut runtime, adopt_int(obj, "stamp"));
        out.insert("runtime_stamped".into(), json!(returned));
        out.insert("runtime".into(), runtime);
    }
    out.insert("changed".into(), Value::Bool(changed));
    if let Some(row) = row {
        out.insert("row".into(), row);
    }
    Ok(Value::Object(out))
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
    let mut state = State::default();
    match run_mode_state(&mode, &input, &mut state) {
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
