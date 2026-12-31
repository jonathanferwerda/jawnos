//! The JawnOS utility controller's schedule/control model, in pure Rust.
//!
//! This is slice E of the Perl -> Rust move (job 00000901): the model the
//! Perl controller in `lib/JawnOS/Domain/Render.pm` (`batch_pools`,
//! `batch_interval`, `utility_runtime_window`,
//! `utility_controller_fingerprint`, `utility_pass_cap_value`) and the
//! runner in `perl/utility_jobs.pl` (`utility_runner`) already implement.
//! Nothing here is wired into the Perl runtime yet; the CLI in `main.rs`
//! exists so the output can be diffed against the Perl for a fixture
//! (`fixtures/golden.json` was generated from the Perl subs).
//!
//! Times are epoch milliseconds, the unit the stored stamps use. A job's
//! pace is its batch pool's seconds when it names a pool, otherwise its
//! own interval; slots align to the epoch grid, so a restart rebuilds the
//! same next slot from `last_run`/`last_attempt`.

use serde_json::{Map, Value};
use std::collections::HashSet;

// ---------------------------------------------------------------- scalars

/// Perl-style numification: a JSON number is itself, a string contributes
/// its leading numeric prefix (`"2m"` is 2, `"nope"` is 0), anything else
/// is 0. This is the coercion every `$row->{...} || 0` in Perl performs.
pub fn perl_num(v: &Value) -> f64 {
    match v {
        Value::Number(n) => n.as_f64().unwrap_or(0.0),
        Value::String(s) => {
            let s = s.trim_start();
            let mut end = 0;
            let bytes = s.as_bytes();
            if end < bytes.len() && (bytes[end] == b'-' || bytes[end] == b'+') {
                end += 1;
            }
            let mut seen_digit = false;
            let mut seen_dot = false;
            while end < bytes.len() {
                let b = bytes[end];
                if b.is_ascii_digit() {
                    seen_digit = true;
                } else if b == b'.' && !seen_dot {
                    seen_dot = true;
                } else {
                    break;
                }
                end += 1;
            }
            if !seen_digit {
                return 0.0;
            }
            // An exponent, when well formed, is part of Perl's number too.
            if end < bytes.len() && (bytes[end] == b'e' || bytes[end] == b'E') {
                let mut e = end + 1;
                if e < bytes.len() && (bytes[e] == b'-' || bytes[e] == b'+') {
                    e += 1;
                }
                let exp_start = e;
                while e < bytes.len() && bytes[e].is_ascii_digit() {
                    e += 1;
                }
                if e > exp_start {
                    end = e;
                }
            }
            s[..end].parse::<f64>().unwrap_or(0.0)
        }
        Value::Bool(b) => {
            if *b {
                1.0
            } else {
                0.0
            }
        }
        _ => 0.0,
    }
}

/// Perl `int()` on the numified value: truncation toward zero.
pub fn perl_int(v: &Value) -> i64 {
    perl_num(v) as i64
}

fn as_obj(v: &Value) -> Option<&Map<String, Value>> {
    v.as_object()
}

fn field<'a>(obj: &'a Map<String, Value>, key: &str) -> Option<&'a Value> {
    obj.get(key)
}

/// The value as the string Perl would see it in a regex, if it is a plain
/// scalar at all. Numbers render the way Perl stringifies them for the
/// values this blob carries (integers and short decimals).
fn scalar_string(v: &Value) -> Option<String> {
    match v {
        Value::String(s) => Some(s.clone()),
        Value::Number(n) => {
            if let Some(i) = n.as_i64() {
                Some(i.to_string())
            } else if let Some(u) = n.as_u64() {
                Some(u.to_string())
            } else {
                n.as_f64().map(|f| {
                    if f.fract() == 0.0 && f.abs() < 9.007_199_254_740_992e15 {
                        format!("{}", f as i64)
                    } else {
                        format!("{f}")
                    }
                })
            }
        }
        Value::Bool(b) => Some(if *b { "1".to_string() } else { String::new() }),
        _ => None,
    }
}

fn digits_only(s: &str) -> bool {
    !s.is_empty() && s.bytes().all(|b| b.is_ascii_digit())
}

/// `^\d+(?:\.\d+)?$` — the shape the runtime-window filter accepts.
fn window_number(v: &Value) -> Option<f64> {
    let s = scalar_string(v)?;
    let (int, frac_ok) = match s.split_once('.') {
        Some((i, f)) => (i, !f.is_empty() && f.bytes().all(|b| b.is_ascii_digit())),
        None => (s.as_str(), true),
    };
    if frac_ok && digits_only(int) {
        s.parse::<f64>().ok()
    } else {
        None
    }
}

fn int_value(n: i64) -> Value {
    Value::Number(n.into())
}

fn num_value(f: f64) -> Value {
    if f.fract() == 0.0 && f.abs() < 9.007_199_254_740_992e15 {
        int_value(f as i64)
    } else {
        serde_json::Number::from_f64(f).map_or(Value::Null, Value::Number)
    }
}

// ------------------------------------------------------------------- pools

/// One batch pool: a group of utilities that wake together on one pace.
#[derive(Debug, Clone, PartialEq)]
pub struct Pool {
    pub id: String,
    pub label: String,
    pub seconds: i64,
}

/// gb.pl's built-in pools (`perl/gb/01_state_and_defaults.pl`):
/// `@batch_order` with each label/seconds. A stored row that has never
/// been edited takes these.
pub const GB_DEFAULT_POOLS: &[(&str, &str, i64)] = &[
    ("navigation", "Navigation", 4 * 60),
    ("fast", "Fast", 15 * 60),
    ("slow", "Slow", 60 * 60),
    ("daily", "Daily", 24 * 60 * 60),
];

fn gb_default(id: &str) -> Option<(&'static str, i64)> {
    GB_DEFAULT_POOLS
        .iter()
        .find(|(gid, _, _)| *gid == id)
        .map(|(_, label, seconds)| (*label, *seconds))
}

fn pool_seconds(raw: Option<&Value>, id: &str) -> i64 {
    let seconds = raw.map(perl_int).unwrap_or(0);
    if seconds > 0 {
        seconds
    } else {
        gb_default(id).map(|(_, s)| s).unwrap_or(900)
    }
}

/// A stored pace value (`interval` or a pool's `seconds`) as whole seconds:
/// Perl's `batch_pools` truncates a pool's `seconds` with `int()`.
pub fn pace_seconds(v: &Value) -> i64 {
    perl_int(v)
}

/// A stored pace value as milliseconds: the Perl number times 1000, rounded
/// to the nearest millisecond. A fractional pace such as `0.5` keeps its
/// 500 ms grid instead of truncating to a zero-second never-due job (F11).
pub fn pace_ms(v: &Value) -> i64 {
    (perl_num(v) * 1000.0).round() as i64
}

fn interval_ms(raw: Option<&Value>) -> i64 {
    raw.map(pace_ms).unwrap_or(0)
}

fn trimmed(s: &str) -> String {
    s.trim().to_string()
}

/// `subs::batch_pools`: the pools a stored machine row resolves to.
///
/// An array `__batch_groups` keeps the person's order (ids stripped to
/// `[a-z0-9_]`, duplicates dropped, a non-positive pace replaced by the
/// gb default for that id or 900, an empty label becomes the id). A hash
/// map keeps sorted-key order with the gb label. An absent
/// `__batch_groups` takes the gb defaults in `@batch_order`. Any other
/// stored shape resolves to no pools.
pub fn batch_pools(row: &Value) -> Vec<Pool> {
    let stored = as_obj(row).and_then(|o| field(o, "__batch_groups"));
    let mut pools: Vec<Pool> = Vec::new();
    match stored {
        Some(Value::Array(list)) => {
            let mut seen: HashSet<String> = HashSet::new();
            for pool in list {
                let Some(p) = as_obj(pool) else { continue };
                let raw_id = field(p, "id").and_then(scalar_string).unwrap_or_default();
                let id: String = raw_id
                    .chars()
                    .filter(|c| c.is_ascii_lowercase() || c.is_ascii_digit() || *c == '_')
                    .collect();
                if id.is_empty() || !seen.insert(id.clone()) {
                    continue;
                }
                let label_raw = field(p, "label").and_then(scalar_string).unwrap_or_default();
                let mut label = trimmed(&label_raw);
                if label.is_empty() {
                    label = id.clone();
                }
                pools.push(Pool {
                    seconds: pool_seconds(field(p, "seconds"), &id),
                    id,
                    label,
                });
            }
        }
        Some(Value::Object(map)) => {
            let mut ids: Vec<&String> = map.keys().collect();
            ids.sort();
            for id in ids {
                let label = gb_default(id)
                    .map(|(l, _)| l.to_string())
                    .unwrap_or_else(|| id.clone());
                pools.push(Pool {
                    seconds: pool_seconds(map.get(id), id),
                    id: id.clone(),
                    label,
                });
            }
        }
        None => {
            for (id, label, seconds) in GB_DEFAULT_POOLS {
                pools.push(Pool {
                    id: id.to_string(),
                    label: label.to_string(),
                    seconds: *seconds,
                });
            }
        }
        Some(_) => {}
    }
    pools
}

/// `subs::batch_pool_of`: the pool a job belongs to, if it names one that
/// exists. An empty or unknown group runs on the job's own interval.
pub fn batch_pool_of(row: &Value, job: &str) -> Option<Pool> {
    let obj = as_obj(row)?;
    let job_obj = as_obj(obj.get(job)?)?;
    let group = field(job_obj, "group")
        .and_then(scalar_string)
        .unwrap_or_default();
    if group.is_empty() {
        return None;
    }
    batch_pools(row).into_iter().find(|p| p.id == group)
}

/// `subs::batch_interval`: the pool's pace, or `None` when the job is in
/// no pool (the caller then uses the job's own interval).
pub fn batch_interval(row: &Value, job: &str) -> Option<i64> {
    batch_pool_of(row, job).map(|p| p.seconds)
}

// ------------------------------------------------------------- pass sizing

/// `subs::utility_pass_cap_value`: how many due jobs one tick may start.
/// An absent, zero or non-numeric cap means the default of two — the
/// runner once read an undefined cap as zero and started nothing.
pub fn pass_cap_value(raw: Option<&Value>) -> i64 {
    if let Some(v) = raw {
        if let Some(s) = scalar_string(v) {
            if digits_only(&s) {
                if let Ok(n) = s.parse::<i64>() {
                    if n > 0 {
                        return n;
                    }
                }
            }
        }
    }
    2
}

// -------------------------------------------------------------- due slots

/// The stamp a job's grid is anchored on: `last_run`, or `last_attempt`
/// when the failing-job stamp is newer (a failed attempt is held to its
/// interval, not retried every tick).
pub fn anchor_ms(job: &Value) -> i64 {
    let Some(o) = as_obj(job) else { return 0 };
    let last_run = field(o, "last_run").map(perl_int).unwrap_or(0);
    let last_attempt = field(o, "last_attempt").map(perl_int).unwrap_or(0);
    last_attempt.max(last_run)
}

/// The next epoch-aligned slot after `anchor_ms` at `interval_seconds`:
/// `(int(anchor/period)+1)*period`, or `now` when there is no anchor yet.
pub fn slot_due_ms(interval_seconds: i64, anchor_ms: i64, now_ms: i64) -> i64 {
    slot_due_ms_at(interval_seconds.saturating_mul(1000), anchor_ms, now_ms)
}

/// The epoch-aligned slot at a period already in milliseconds: the Perl
/// runner's `(int(anchor/period)+1)*period`, or `now` when there is no
/// anchor or the period is non-positive. A fractional interval keeps its
/// sub-second grid here (F11).
pub fn slot_due_ms_at(period_ms: i64, anchor_ms: i64, now_ms: i64) -> i64 {
    if anchor_ms > 0 && period_ms > 0 {
        (anchor_ms / period_ms + 1) * period_ms
    } else {
        now_ms
    }
}

/// One job's resolved pace and slot for this tick.
#[derive(Debug, Clone, PartialEq)]
pub struct JobPlan {
    pub name: String,
    pub pool: Option<String>,
    /// The job's own `interval` at millisecond precision and whole seconds.
    pub interval_ms: i64,
    pub interval_seconds: i64,
    /// The resolved pace (pool or own, plus caller policy) in ms and seconds.
    pub effective_ms: i64,
    pub effective_seconds: i64,
    pub anchor_ms: i64,
    pub due_ms: i64,
    pub due: bool,
}

/// The outcome of one pass over a machine row.
#[derive(Debug, Clone, PartialEq)]
pub struct Plan {
    pub pools: Vec<Pool>,
    pub jobs: Vec<JobPlan>,
    pub selected: Vec<String>,
    pub pending: Vec<String>,
    pub pass_cap: i64,
}

/// `utility_runner`'s selection over the row's own pace: the pure model
/// with no live caller-policy overrides (see `plan_with_policy`).
///
/// Jobs are visited in sorted name order. A job is due when its
/// effective pace is positive and the tick has reached its slot. Due
/// jobs that are switched on and callable start in that order up to the
/// pass cap; the rest stay pending for the next tick.
pub fn plan(
    row: &Value,
    now_ms: i64,
    pass_cap_raw: Option<&Value>,
    callable: Option<&HashSet<String>>,
) -> Plan {
    plan_with_policy(row, now_ms, pass_cap_raw, callable, None)
}

/// `utility_runner`'s selection with the live caller-policy overrides
/// (`perl/utility_jobs.pl`: the `git_sync` cadence, the navigation pace,
/// the phone saver and the `remote_machine_sync` peer nudge) layered on
/// each job's resolved pace before the slot is computed. With `policy`
/// `None` this is byte-identical to the pure `plan`.
pub fn plan_with_policy(
    row: &Value,
    now_ms: i64,
    pass_cap_raw: Option<&Value>,
    callable: Option<&HashSet<String>>,
    policy: Option<&Policy>,
) -> Plan {
    let pools = batch_pools(row);
    let pass_cap = pass_cap_value(pass_cap_raw);
    let mut jobs = Vec::new();
    let mut selected = Vec::new();
    let mut pending = Vec::new();
    if let Some(obj) = as_obj(row) {
        let mut names: Vec<&String> = obj.keys().collect();
        names.sort();
        for name in names {
            if name.starts_with("__") {
                continue;
            }
            let Some(job) = as_obj(&obj[name]) else {
                continue;
            };
            let interval_seconds = field(job, "interval").map(perl_int).unwrap_or(0);
            let own_ms = interval_ms(field(job, "interval"));
            let pool = batch_pool_of(row, name);
            let mut effective_ms = pool
                .as_ref()
                .map(|p| p.seconds.saturating_mul(1000))
                .unwrap_or(own_ms);
            if let Some(pol) = policy {
                effective_ms = policy_interval_ms(name, effective_ms, pol);
            }
            let anchor = anchor_ms(&obj[name]);
            // A non-positive pace never falls due; its displayed slot is
            // now, where the runner simply skips it. The runner clamps a
            // stored slot to now + period so a clock stepped backwards
            // cannot park a job longer than its interval.
            let mut due_ms = if effective_ms > 0 {
                clamp_due_ms(
                    slot_due_ms_at(effective_ms, anchor, now_ms),
                    now_ms,
                    effective_ms,
                )
            } else {
                now_ms
            };
            if let Some(pol) = policy {
                if let Some(nudged) = nudge_due_ms(name, now_ms, pol.remote_nudge_ms) {
                    due_ms = nudged;
                }
            }
            let due = effective_ms > 0 && now_ms >= due_ms;
            let toggle_on =
                field(job, "toggle").and_then(scalar_string).unwrap_or_default() == "on";
            let is_callable = callable
                .map(|set| set.contains(name))
                .unwrap_or(true);
            if due && toggle_on && is_callable {
                if (selected.len() as i64) < pass_cap {
                    selected.push(name.clone());
                } else {
                    pending.push(name.clone());
                }
            }
            jobs.push(JobPlan {
                name: name.clone(),
                pool: pool.map(|p| p.id),
                interval_ms: own_ms,
                interval_seconds,
                effective_ms,
                effective_seconds: effective_ms / 1000,
                anchor_ms: anchor,
                due_ms,
                due,
            });
        }
    }
    Plan {
        pools,
        jobs,
        selected,
        pending,
        pass_cap,
    }
}

// ------------------------------------------------------------ caller policy

/// `subs::utility_gate_verdict`'s slot hold: a verdict that names this
/// machine (not `not in view`) holds the watcher's next slot this far out
/// (`$utility_gate_hold_ms`).
pub const GATE_HOLD_MS: i64 = 60 * 1000;

/// `remote_machine_sync`'s peer-announce nudge window (`now - nudge <
/// 120000`).
pub const NUDGE_WINDOW_MS: i64 = 120 * 1000;

/// The live caller-policy overrides the Perl runner layers on a job's pace
/// before selection (`perl/utility_jobs.pl`, `utility_runner`). The pure
/// `plan` takes none; a caller that has the live values passes them.
#[derive(Debug, Clone, Default, PartialEq)]
pub struct Policy {
    /// `subs::sync_update_interval_get()` — the Dev panel's check cadence
    /// for `git_sync`; overrides the slot's pace when > 0.
    pub sync_cadence_seconds: i64,
    /// `subs::navigation_pace()` — a running appointment's requested pace;
    /// moves `navigation` down to min(interval, pace) when positive.
    pub navigation_pace_seconds: i64,
    /// `subs::power_phone_saver_active()` — stretches every utility except
    /// navigation by 4x with a 300 s floor while the screen has been off.
    pub phone_saver: bool,
    /// The `remote_nudge` cache stamp in epoch ms (0 = none).
    pub remote_nudge_ms: i64,
}

impl Policy {
    /// Read a policy object the way the JSON CLI receives it. Missing
    /// fields are zero/false, and Perl truthiness applies to `phone_saver`.
    pub fn from_value(v: &Value) -> Policy {
        let Some(o) = as_obj(v) else {
            return Policy::default();
        };
        let saver = match field(o, "phone_saver") {
            Some(Value::Bool(b)) => *b,
            Some(other) => {
                let s = scalar_string(other).unwrap_or_default();
                !(s.is_empty() || s == "0")
            }
            None => false,
        };
        Policy {
            sync_cadence_seconds: field(o, "sync_cadence_seconds").map(perl_int).unwrap_or(0),
            navigation_pace_seconds: field(o, "navigation_pace_seconds")
                .map(perl_int)
                .unwrap_or(0),
            phone_saver: saver,
            remote_nudge_ms: field(o, "remote_nudge_ms").map(perl_int).unwrap_or(0),
        }
    }
}

/// The caller-policy pace for one job at millisecond precision: the same
/// rules as `policy_interval` on a pace already in ms, so a fractional
/// interval keeps its grid.
pub fn policy_interval_ms(job: &str, base_ms: i64, policy: &Policy) -> i64 {
    let mut interval = base_ms;
    if job == "git_sync" && policy.sync_cadence_seconds > 0 {
        interval = policy.sync_cadence_seconds.saturating_mul(1000);
    }
    if job == "navigation"
        && interval > 0
        && policy.navigation_pace_seconds != 0
        && policy.navigation_pace_seconds.saturating_mul(1000) < interval
    {
        interval = policy.navigation_pace_seconds.saturating_mul(1000);
    }
    if policy.phone_saver && job != "navigation" && interval > 0 {
        interval = interval.saturating_mul(4);
        if interval < 300_000 {
            interval = 300_000;
        }
    }
    interval
}

/// The caller-policy pace for one job, applied in the runner's order:
/// `git_sync` takes the Dev panel's check cadence when > 0; `navigation`
/// takes a smaller appointment pace when non-zero; then the phone saver
/// stretches every job except navigation by 4x with a 300 s floor. A
/// non-positive pace is left as it is (the runner skips the job).
pub fn policy_interval(job: &str, base_interval_seconds: i64, policy: &Policy) -> i64 {
    policy_interval_ms(job, base_interval_seconds.saturating_mul(1000), policy) / 1000
}

/// `subs::utility_gate_verdict`: a watcher tick that only returned its gate
/// verdict did no work and gives its pass slot back. `line` is the job's
/// returned effect; a missing or non-string line never refunds.
pub fn gate_verdict(job: &str, line: Option<&str>) -> bool {
    let Some(line) = line else {
        return false;
    };
    if job == "land_queue_watch" {
        return matches!(
            line,
            "land queue: not a computer or server"
                | "land queue: not the coding box"
                | "land queue: not in view"
        );
    }
    if job == "intelligence_claim_watch" {
        return matches!(
            line,
            "claim board: not a computer or server"
                | "claim board: not the coding box"
                | "claim board: not in view"
                | "claim board: not a checkout"
        );
    }
    false
}

/// The gate verdict's slot hold: 60 s when the verdict names this machine
/// but not a pane (`... not in view` holds nothing), else 0.
pub fn gate_hold_ms(job: &str, line: Option<&str>) -> i64 {
    let Some(line) = line else {
        return 0;
    };
    if !gate_verdict(job, Some(line)) || line.ends_with("not in view") {
        0
    } else {
        GATE_HOLD_MS
    }
}

/// A clock stepped backwards must not park a job longer than its interval:
/// the runner clamps a stored slot `due` to `now + period`.
pub fn clamp_due_ms(due_ms: i64, now_ms: i64, period_ms: i64) -> i64 {
    let ceiling = now_ms.saturating_add(period_ms);
    if due_ms > ceiling {
        now_ms
    } else {
        due_ms
    }
}

/// `remote_machine_sync`'s peer-announce nudge: a fresh `remote_nudge`
/// stamp (`nudge != 0 && now - nudge < 120000`) moves the slot to `now`.
pub fn nudge_due_ms(job: &str, now_ms: i64, nudge_ms: i64) -> Option<i64> {
    if job == "remote_machine_sync"
        && nudge_ms != 0
        && now_ms.saturating_sub(nudge_ms) < NUDGE_WINDOW_MS
    {
        Some(now_ms)
    } else {
        None
    }
}

// --------------------------------------------------------- runtime stamps

/// `subs::utility_runtime_window`: keep the last `limit` attempts (a
/// timeout or a throw counts), and return the window with its average,
/// `int(sum/n + 0.5)`. An absent history and a non-number add nothing,
/// and an empty window has no average.
pub fn runtime_window(
    samples: Option<&Value>,
    new: Option<&Value>,
    limit_raw: Option<&Value>,
) -> (Vec<f64>, Option<i64>) {
    let limit = match limit_raw.and_then(scalar_string) {
        Some(s) if digits_only(&s) => s.parse::<i64>().ok().filter(|n| *n > 0),
        _ => None,
    }
    .unwrap_or(10) as usize;
    let mut window: Vec<f64> = Vec::new();
    if let Some(Value::Array(list)) = samples {
        for item in list {
            if let Some(n) = window_number(item) {
                window.push(n);
            }
        }
    }
    if let Some(v) = new {
        if let Some(n) = window_number(v) {
            window.push(n);
        }
    }
    while window.len() > limit {
        window.remove(0);
    }
    let average = if window.is_empty() {
        None
    } else {
        let sum: f64 = window.iter().sum();
        Some((sum / window.len() as f64 + 0.5) as i64)
    };
    (window, average)
}

/// One finished attempt, as `utility_runner` measures it: the stamps it
/// read around the call (epoch ms, CPU already rounded by the caller).
#[derive(Debug, Clone, PartialEq)]
pub struct RunUpdate {
    pub started_ms: i64,
    pub finished_ms: i64,
    pub success: bool,
    pub effect: Option<String>,
    pub runtime_ms: i64,
    pub cpu_ms: i64,
}

/// Collapse whitespace runs to one space and keep the first 200
/// characters — the `last_effect` stamp the runner writes.
fn effect_stamp(effect: &str) -> String {
    let mut out = String::new();
    let mut in_space = false;
    for c in effect.chars() {
        if c.is_whitespace() {
            if !in_space {
                out.push(' ');
                in_space = true;
            }
        } else {
            out.push(c);
            in_space = false;
        }
    }
    out.chars().take(200).collect()
}

/// Apply one finished attempt to a job row, exactly as the runner stamps
/// it: `last_attempt` at the start, the runtime/CPU windows at their
/// 10-entry limit with averages, and on success `last_run` at the finish
/// plus the collapsed `last_effect` when the job returned a line.
pub fn apply_run(job: &mut Value, run: &RunUpdate) {
    let Some(obj) = as_obj_mut(job) else { return };
    obj.insert("last_attempt".into(), int_value(run.started_ms));
    let runtime = if run.runtime_ms >= 0 { run.runtime_ms } else { 0 };
    let cpu = if run.cpu_ms >= 0 { run.cpu_ms } else { 0 };
    obj.insert("last_runtime".into(), int_value(runtime));
    obj.insert("last_cpu".into(), int_value(cpu));
    let (rt_window, rt_avg) = runtime_window(
        obj.get("last_runtimes").cloned().as_ref(),
        Some(&int_value(runtime)),
        None,
    );
    obj.insert(
        "last_runtimes".into(),
        Value::Array(rt_window.iter().map(|n| num_value(*n)).collect()),
    );
    obj.insert(
        "runtime_avg".into(),
        rt_avg.map(int_value).unwrap_or(Value::Null),
    );
    let (cpu_window, cpu_avg) = runtime_window(
        obj.get("last_cpus").cloned().as_ref(),
        Some(&int_value(cpu)),
        None,
    );
    obj.insert(
        "last_cpus".into(),
        Value::Array(cpu_window.iter().map(|n| num_value(*n)).collect()),
    );
    obj.insert("cpu_avg".into(), cpu_avg.map(int_value).unwrap_or(Value::Null));
    if run.success {
        obj.insert("last_run".into(), int_value(run.finished_ms));
        if let Some(effect) = &run.effect {
            if !effect.is_empty() {
                obj.insert("last_effect".into(), Value::String(effect_stamp(effect)));
            }
        }
    }
}

fn as_obj_mut(v: &mut Value) -> Option<&mut Map<String, Value>> {
    v.as_object_mut()
}

// -------------------------------------------------- fingerprint and encode

/// The per-run stamps the fingerprint drops
/// (`@UTILITY_CONTROLLER_VOLATILE` in Render.pm).
pub const VOLATILE_FIELDS: &[&str] = &[
    "last_run",
    "last_attempt",
    "last_runtime",
    "last_runtimes",
    "runtime_avg",
    "last_cpu",
    "last_cpus",
    "cpu_avg",
    "lasted_run",
];

/// The stable copy behind `utility_controller_fingerprint`: machine rows
/// sorted, `__settings` dropped, volatile per-job stamps dropped. A
/// non-object blob fingerprints as nothing (the empty string).
pub fn stable_controls(controls: &Value) -> Value {
    let mut stable = Map::new();
    let Some(obj) = as_obj(controls) else {
        return Value::Object(stable);
    };
    let mut machines: Vec<&String> = obj.keys().collect();
    machines.sort();
    for machine in machines {
        let Some(row) = as_obj(&obj[machine]) else {
            continue;
        };
        let mut out = Map::new();
        let mut keys: Vec<&String> = row.keys().collect();
        keys.sort();
        for key in keys {
            if key == "__settings" {
                continue;
            }
            let v = &row[key];
            if let Some(job) = as_obj(v) {
                let mut kept = Map::new();
                let mut jkeys: Vec<&String> = job.keys().collect();
                jkeys.sort();
                for jk in jkeys {
                    if VOLATILE_FIELDS.contains(&jk.as_str()) {
                        continue;
                    }
                    kept.insert(jk.clone(), job[jk].clone());
                }
                out.insert(key.clone(), Value::Object(kept));
            } else {
                out.insert(key.clone(), v.clone());
            }
        }
        stable.insert(machine.clone(), Value::Object(out));
    }
    Value::Object(stable)
}

/// Canonical JSON: object keys sorted at every depth, no insignificant
/// whitespace — the encoding `JSON::PP->canonical` produces for the
/// fingerprint, so a Rust encode diffs equal to the Perl one.
pub fn encode_canonical(v: &Value) -> String {
    match v {
        Value::Null => "null".to_string(),
        Value::Bool(b) => {
            if *b {
                "true".to_string()
            } else {
                "false".to_string()
            }
        }
        Value::Number(n) => n.to_string(),
        Value::String(s) => serde_json::to_string(s).unwrap_or_else(|_| "\"\"".into()),
        Value::Array(list) => {
            let parts: Vec<String> = list.iter().map(encode_canonical).collect();
            format!("[{}]", parts.join(","))
        }
        Value::Object(map) => {
            let mut keys: Vec<&String> = map.keys().collect();
            keys.sort();
            let parts: Vec<String> = keys
                .iter()
                .map(|k| {
                    format!(
                        "{}:{}",
                        serde_json::to_string(k.as_str()).unwrap_or_default(),
                        encode_canonical(&map[*k])
                    )
                })
                .collect();
            format!("{{{}}}", parts.join(","))
        }
    }
}

/// `subs::utility_controller_fingerprint`: the canonical encoding of the
/// stable copy, or the empty string for a non-object blob.
pub fn controls_fingerprint(controls: &Value) -> String {
    if as_obj(controls).is_none() {
        return String::new();
    }
    encode_canonical(&stable_controls(controls))
}

/// The canonical encoding of a whole controls blob, for a persist that
/// diffs equal whichever side wrote it.
pub fn encode_controls(controls: &Value) -> String {
    encode_canonical(controls)
}

// --------------------------------------------- adoption and migration (F6)

/// Perl truthiness of a JSON value: `undef`/null, `false`, `0`, `"0"` and
/// `""` are false; every other number, string, array or object is true.
pub fn perl_truthy(v: &Value) -> bool {
    match v {
        Value::Null => false,
        Value::Bool(b) => *b,
        Value::Number(n) => n.as_f64().map(|f| f != 0.0).unwrap_or(false),
        Value::String(s) => !(s.is_empty() || s == "0"),
        Value::Array(_) | Value::Object(_) => true,
    }
}

fn obj_truthy(obj: &Map<String, Value>, key: &str) -> bool {
    obj.get(key).map(perl_truthy).unwrap_or(false)
}

/// `($v || 'off')` as Perl string-compares it: a falsy toggle is `off`.
fn toggle_or_off(v: Option<&Value>) -> String {
    match v {
        Some(v) if perl_truthy(v) => scalar_string(v).unwrap_or_default(),
        _ => "off".to_string(),
    }
}

/// `subs::utility_relay_ungroup`: the headless relay and the sync pass were
/// introduced inside the Fast pool, so their own minute and two minutes were
/// swallowed by the pool's fifteen. An untouched default row (`group` `fast`,
/// the job's own interval: 60 s for the relay, 120 s for the sync pass)
/// returns to the regular bin; a job a person moved to another pool or paced
/// differently is left alone. Only writes when the row actually changes.
pub fn relay_ungroup(row: &mut Value) -> bool {
    let Some(obj) = row.as_object_mut() else {
        return false;
    };
    let mut changed = false;
    for (job, interval) in [("remote_relay", 60.0), ("remote_machine_sync", 120.0)] {
        let Some(Value::Object(u)) = obj.get_mut(job) else {
            continue;
        };
        let group = u.get("group").and_then(scalar_string).unwrap_or_default();
        if group != "fast" {
            continue;
        }
        let got = u.get("interval").map(perl_num).unwrap_or(0.0);
        if got != interval {
            continue;
        }
        u.insert("group".into(), Value::String(String::new()));
        changed = true;
    }
    changed
}

/// The clothesline used to ride the Fast pool, whose fifteen minutes woke
/// it four times an hour; an untouched old default (`group` `fast`, 300 s)
/// leaves the pool and takes its own thirty-minute beat. A row the person
/// moved or paced is kept.
pub fn clothesline_retire(row: &mut Value) -> bool {
    let Some(obj) = row.as_object_mut() else {
        return false;
    };
    let Some(Value::Object(job)) = obj.get_mut("clothesline") else {
        return false;
    };
    let group = job
        .get("group")
        .and_then(scalar_string)
        .unwrap_or_default();
    if group != "fast" {
        return false;
    }
    let interval = job.get("interval").map(perl_num).unwrap_or(0.0);
    if interval != 300.0 {
        return false;
    }
    job.insert("group".into(), Value::String(String::new()));
    job.insert("interval".into(), int_value(1800));
    true
}

/// The navigation default moved from ten minutes to four when the app's GPS
/// service began writing fixes on its own: a row still carrying the old
/// default (`toggle` `off` or absent, 600 s) with no truthy `__batch_groups`
/// takes 240 s; a row the person configured keeps its value.
pub fn navigation_default_migration(row: &mut Value) -> bool {
    let Some(obj) = row.as_object_mut() else {
        return false;
    };
    if obj_truthy(obj, "__batch_groups") {
        return false;
    }
    let Some(Value::Object(nav)) = obj.get_mut("navigation") else {
        return false;
    };
    if toggle_or_off(nav.get("toggle")) != "off" {
        return false;
    }
    let interval = nav.get("interval").map(perl_num).unwrap_or(0.0);
    if interval != 600.0 {
        return false;
    }
    nav.insert("interval".into(), int_value(240));
    true
}

/// Carry in every job the defaults blob (`$gb::utility_defaults`) names that
/// the row lacks, cloning the default row. Returns whether anything was
/// added; a non-object row or falsy defaults changes nothing.
pub fn merge_defaults(row: &mut Value, defaults: &Value) -> bool {
    if !perl_truthy(defaults) {
        return false;
    }
    let Some(def) = as_obj(defaults) else {
        return false;
    };
    let Some(obj) = row.as_object_mut() else {
        return false;
    };
    let mut changed = false;
    let mut keys: Vec<&String> = def.keys().collect();
    keys.sort();
    for key in keys {
        if !obj.contains_key(key) {
            obj.insert(key.clone(), def[key].clone());
            changed = true;
        }
    }
    changed
}

/// A row that was never edited through Configure is only the built-in
/// defaults cloned in when it was first created: for every job the defaults
/// name, the row's toggle (missing reads `off`) equals the default's toggle
/// (missing reads `off`).
pub fn is_pristine_row(row: &Value, defaults: &Value) -> bool {
    let Some(def) = as_obj(defaults) else {
        return true;
    };
    let row_obj = as_obj(row);
    for (job, def_row) in def {
        let def_toggle = toggle_or_off(as_obj(def_row).and_then(|o| field(o, "toggle")));
        let cur_toggle = toggle_or_off(
            row_obj
                .and_then(|o| field(o, job))
                .and_then(as_obj)
                .and_then(|o| field(o, "toggle")),
        );
        if cur_toggle != def_toggle {
            return false;
        }
    }
    true
}

/// Re-keying the rows from device types to signatorials left the person's
/// switches on the legacy device-type row, so a machine silently reverted to
/// the defaults. When the own row was never edited (`__settings.last_change`
/// falsy), a legacy row exists and the own row is pristine, copy each
/// default job's defined `toggle`/`interval` from the legacy row. Returns
/// whether it copied; the caller stamps `__settings.last_change`.
pub fn inherit_pristine(own_row: &mut Value, legacy_row: &Value, defaults: &Value) -> bool {
    let Some(obj) = own_row.as_object_mut() else {
        return false;
    };
    // Perl's `!$row->{'__settings'}->{'last_change'}` autovivifies an empty
    // `__settings` hash on a row that lacked it; mirror that so the row
    // matches the Perl output byte for byte.
    let settings = obj
        .entry("__settings".to_string())
        .or_insert_with(|| Value::Object(Map::new()));
    if !settings.is_object() {
        *settings = Value::Object(Map::new());
    }
    let has_last_change = settings
        .as_object()
        .and_then(|o| field(o, "last_change"))
        .map(perl_truthy)
        .unwrap_or(false);
    if has_last_change || !perl_truthy(legacy_row) {
        return false;
    }
    if !is_pristine_row(own_row, defaults) {
        return false;
    }
    let Some(def) = as_obj(defaults) else {
        return false;
    };
    let Some(legacy) = as_obj(legacy_row) else {
        return false;
    };
    for (job, _) in def {
        let Some(Value::Object(legacy_job)) = legacy.get(job) else {
            continue;
        };
        let copies: Vec<(String, Value)> = ["toggle", "interval"]
            .iter()
            .filter_map(|k| match legacy_job.get(*k) {
                Some(v) if !v.is_null() => Some((k.to_string(), v.clone())),
                _ => None,
            })
            .collect();
        if copies.is_empty() {
            continue;
        }
        let Some(obj) = own_row.as_object_mut() else {
            return false;
        };
        let slot = obj
            .entry(job.clone())
            .or_insert_with(|| Value::Object(Map::new()));
        if !slot.is_object() {
            *slot = Value::Object(Map::new());
        }
        if let Some(slot_obj) = slot.as_object_mut() {
            for (k, v) in copies {
                slot_obj.insert(k, v);
            }
        }
    }
    true
}

/// Prune the vestigial device-type rows once no machine's row is still
/// pristine: they exist only as the carry-over source for
/// `inherit_pristine`. When any `device_types` key is present (truthy) on
/// `controls` and no other lowercase 32-hex row is pristine, delete every
/// truthy device-type key and return them sorted. Keep them while any row
/// is still pristine so an unset machine can still inherit.
pub fn prune_device_rows(
    controls: &mut Value,
    device_types: &[String],
    defaults: &Value,
) -> Vec<String> {
    let Some(obj) = controls.as_object_mut() else {
        return Vec::new();
    };
    if !device_types
        .iter()
        .any(|dt| obj.get(dt).map(perl_truthy).unwrap_or(false))
    {
        return Vec::new();
    }
    let any_pristine = obj.iter().any(|(key, value)| {
        if device_types.iter().any(|dt| dt == key) {
            return false;
        }
        key.len() == 32
            && key
                .bytes()
                .all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b))
            && is_pristine_row(value, defaults)
    });
    if any_pristine {
        return Vec::new();
    }
    let mut removed: Vec<String> = Vec::new();
    for dt in device_types {
        if obj.get(dt).map(perl_truthy).unwrap_or(false) {
            obj.remove(dt);
            removed.push(dt.clone());
        }
    }
    removed.sort();
    removed
}

/// `subs::utility_row_needs_adoption`: adopt at boot, and after that only
/// when the stored row carries a newer `last_change` than the runtime's.
pub fn row_needs_adoption(adopted: bool, row_lc: i64, runtime_lc: i64) -> bool {
    !adopted || row_lc > runtime_lc
}

/// `subs::utility_adopt_runtime`: a job's `lasted_run` is process state, so a
/// marker written by a previous process (missing, non-digit, or before
/// `process_start_ms`) is meaningless here and becomes `now_ms`; a marker
/// this process wrote is kept. Returns the number of jobs stamped.
pub fn adopt_runtime(jobs: &mut Value, now_ms: i64, process_start_ms: i64) -> usize {
    let Some(obj) = jobs.as_object_mut() else {
        return 0;
    };
    let mut changed = 0;
    let keys: Vec<String> = obj.keys().cloned().collect();
    for t in keys {
        if t.starts_with("__") {
            continue;
        }
        let Some(job) = obj.get_mut(&t).and_then(Value::as_object_mut) else {
            continue;
        };
        let keep = job
            .get("lasted_run")
            .map(|v| {
                scalar_string(v)
                    .map(|s| digits_only(&s) && perl_num(v) >= process_start_ms as f64)
                    .unwrap_or(false)
            })
            .unwrap_or(false);
        if keep {
            continue;
        }
        job.insert("lasted_run".into(), int_value(now_ms));
        changed += 1;
    }
    changed
}

/// The controller's status dot: `bad` when the job's last run is older than
/// five effective intervals, else `good`.
pub fn status_for(now_ms: i64, last_run_ms: i64, effective_seconds: i64) -> &'static str {
    if now_ms.saturating_sub(last_run_ms) > effective_seconds.saturating_mul(5) * 1000 {
        "bad"
    } else {
        "good"
    }
}

/// `subs::utility_bare_jobs`: non-`__` job rows whose `subroutine` is falsy
/// (absent, null, false, 0, `"0"`, `""`), sorted. The definer attaches
/// missing callables on the first controller call; a bare tree would skip
/// every job in silence.
pub fn bare_jobs(row: &Value) -> Vec<String> {
    let Some(obj) = as_obj(row) else {
        return Vec::new();
    };
    let mut names: Vec<String> = obj
        .iter()
        .filter(|(key, value)| {
            !key.starts_with("__")
                && as_obj(value).is_some()
                && !as_obj(value)
                    .and_then(|o| field(o, "subroutine"))
                    .map(perl_truthy)
                    .unwrap_or(false)
        })
        .map(|(key, _)| key.clone())
        .collect();
    names.sort();
    names
}

/// `subs::utility_runtime_stamped`: record on the runtime the last_change it
/// just persisted so the next tick's comparison sees the row it wrote
/// rather than a newer stranger's edit. A non-object runtime is untouched;
/// the stamp is returned either way.
pub fn runtime_stamped(runtime: &mut Value, stamp: i64) -> i64 {
    let Some(obj) = runtime.as_object_mut() else {
        return stamp;
    };
    let settings = obj
        .entry("__settings".to_string())
        .or_insert_with(|| Value::Object(Map::new()));
    if !settings.is_object() {
        *settings = Value::Object(Map::new());
    }
    if let Some(settings) = settings.as_object_mut() {
        settings.insert("last_change".into(), int_value(stamp));
    }
    stamp
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    fn golden() -> Value {
        serde_json::from_str(include_str!("../fixtures/golden.json")).expect("golden fixture parses")
    }

    #[test]
    fn golden_plan_matches_perl() {
        let g = golden();
        let controls = &g["controls"];
        let row = &controls["sig1"];
        let now = g["now"].as_i64().unwrap();
        let cap = &g["pass_cap"];
        let plan = plan(row, now, Some(cap), None);
        let expected = &g["expected"];

        let pools: Vec<Value> = plan
            .pools
            .iter()
            .map(|p| json!({"id": p.id, "label": p.label, "seconds": p.seconds}))
            .collect();
        assert_eq!(Value::Array(pools), expected["pools"]);

        let jobs: Vec<Value> = plan
            .jobs
            .iter()
            .map(|j| {
                json!({
                    "name": j.name,
                    "pool": j.pool,
                    "interval_seconds": j.interval_seconds,
                    "effective_seconds": j.effective_seconds,
                    "anchor_ms": j.anchor_ms,
                    "due_ms": j.due_ms,
                    "due": j.due,
                })
            })
            .collect();
        assert_eq!(Value::Array(jobs), expected["jobs"]);
        assert_eq!(
            Value::Array(plan.selected.iter().map(|s| json!(s)).collect()),
            expected["selected"]
        );
        assert_eq!(
            Value::Array(plan.pending.iter().map(|s| json!(s)).collect()),
            expected["pending"]
        );
        assert_eq!(plan.pass_cap, expected["pass_cap_value"].as_i64().unwrap());
        assert_eq!(pass_cap_value(None), expected["pass_cap_default"].as_i64().unwrap());
        assert_eq!(controls_fingerprint(controls), expected["fingerprint"].as_str().unwrap());
    }

    #[test]
    fn golden_windows_match_perl() {
        let g = golden();
        let cases = g["expected"]["windows"].as_array().unwrap();
        let inputs: [(Value, Value, Value); 3] = [
            (json!([]), json!(20000), json!(10)),
            (json!([1000, 2000, 3000]), json!(4000), json!(3)),
            (json!("nonsense"), json!("x"), json!(0)),
        ];
        for (i, (samples, new, limit)) in inputs.iter().enumerate() {
            let (window, average) = runtime_window(Some(samples), Some(new), Some(limit));
            let got: Vec<Value> = window.iter().map(|n| num_value(*n)).collect();
            assert_eq!(&got, cases[i]["window"].as_array().unwrap(), "window case {i}");
            assert_eq!(
                average.map(int_value),
                match &cases[i]["average"] {
                    Value::Null => None,
                    v => Some(v.clone()),
                },
                "average case {i}"
            );
        }
    }

    #[test]
    fn golden_apply_run_matches_perl() {
        let g = golden();
        let case = &g["expected"]["apply_run"];
        let mut job = case["input_job"].clone();
        let run = &case["run"];
        apply_run(
            &mut job,
            &RunUpdate {
                started_ms: run["started_ms"].as_i64().unwrap(),
                finished_ms: run["finished_ms"].as_i64().unwrap(),
                success: run["success"].as_bool().unwrap(),
                effect: run["effect"].as_str().map(str::to_string),
                runtime_ms: run["runtime_ms"].as_i64().unwrap(),
                cpu_ms: run["cpu_ms"].as_i64().unwrap(),
            },
        );
        assert_eq!(job, case["job"]);
    }

    #[test]
    fn pool_resolution_edges() {
        // Hash-map form: sorted ids, gb label, gb/default seconds.
        let row = json!({"__batch_groups": {"zeta": 30, "fast": 0}});
        let pools = batch_pools(&row);
        assert_eq!(pools.len(), 2);
        assert_eq!(pools[0].id, "fast");
        assert_eq!(pools[0].seconds, 900);
        assert_eq!(pools[1].label, "zeta");
        // Absent groups: the gb defaults in @batch_order.
        let pools = batch_pools(&json!({}));
        assert_eq!(pools.len(), GB_DEFAULT_POOLS.len());
        assert_eq!(pools[0].id, "navigation");
        // Array form strips ids to [a-z0-9_] (so `Fast!` is `ast`, a
        // different pool from `fast`) and drops exact duplicates.
        let row = json!({"__batch_groups": [{"id": "Fast!", "seconds": 60}, {"id": "fast", "seconds": 61}, {"id": "fast", "seconds": 62}]});
        let pools = batch_pools(&row);
        assert_eq!(pools.len(), 2);
        assert_eq!(pools[0].id, "ast");
        assert_eq!(pools[1].id, "fast");
        assert_eq!(pools[1].seconds, 61);
    }

    #[test]
    fn fingerprint_ignores_run_stamps_only() {
        let mut controls = json!({"m": {"__settings": {"last_change": 1},
            "j": {"toggle": "on", "interval": 60, "status": "good", "last_run": 5}}});
        let base = controls_fingerprint(&controls);
        controls["m"]["j"]["last_run"] = json!(999);
        controls["m"]["__settings"]["last_change"] = json!(999);
        assert_eq!(controls_fingerprint(&controls), base);
        controls["m"]["j"]["status"] = json!("bad");
        assert_ne!(controls_fingerprint(&controls), base);
        assert_eq!(controls_fingerprint(&json!([1, 2])), "");
    }

    #[test]
    fn failed_attempt_anchors_but_does_not_stamp_last_run() {
        let mut job = json!({"interval": 60});
        apply_run(
            &mut job,
            &RunUpdate {
                started_ms: 1000,
                finished_ms: 1600,
                success: false,
                effect: Some("boom".into()),
                runtime_ms: 600,
                cpu_ms: -5,
            },
        );
        assert_eq!(job["last_attempt"], json!(1000));
        assert!(job.get("last_run").is_none());
        assert!(job.get("last_effect").is_none());
        assert_eq!(job["last_cpu"], json!(0));
        assert_eq!(anchor_ms(&job), 1000);
    }

    #[test]
    fn pass_cap_defaults_to_two() {
        assert_eq!(pass_cap_value(None), 2);
        assert_eq!(pass_cap_value(Some(&json!(0))), 2);
        assert_eq!(pass_cap_value(Some(&json!("nope"))), 2);
        assert_eq!(pass_cap_value(Some(&json!(-3))), 2);
        assert_eq!(pass_cap_value(Some(&json!("4"))), 4);
        assert_eq!(pass_cap_value(Some(&json!(3))), 3);
    }

    #[test]
    fn golden_policy_matches_perl() {
        let g = golden();
        let cases = g["expected"]["policy"]["cases"].as_array().unwrap();
        for c in cases {
            let job = c["job"].as_str().unwrap();
            let base = c["base_interval"].as_i64().unwrap();
            let policy = Policy::from_value(&c["policy"]);
            assert_eq!(
                policy_interval(job, base, &policy),
                c["expected_interval"].as_i64().unwrap(),
                "policy case {job} base {base}"
            );
        }
    }

    #[test]
    fn golden_gate_matches_perl() {
        let g = golden();
        let cases = g["expected"]["gate"]["cases"].as_array().unwrap();
        for c in cases {
            let job = c["job"].as_str().unwrap();
            let line = c["line"].as_str().unwrap();
            assert_eq!(gate_verdict(job, Some(line)), c["refund"].as_bool().unwrap(), "gate {job} {line}");
            assert_eq!(gate_hold_ms(job, Some(line)), c["hold_ms"].as_i64().unwrap(), "hold {job} {line}");
        }
        assert!(!gate_verdict("land_queue_watch", None));
        assert_eq!(gate_hold_ms("land_queue_watch", None), 0);
    }

    #[test]
    fn golden_clamp_and_nudge_match_perl() {
        let g = golden();
        let clamp = &g["expected"]["clamp"];
        let now = clamp["now_ms"].as_i64().unwrap();
        let period = clamp["period_ms"].as_i64().unwrap();
        for c in clamp["cases"].as_array().unwrap() {
            assert_eq!(
                clamp_due_ms(c["due_ms"].as_i64().unwrap(), now, period),
                c["due"].as_i64().unwrap()
            );
        }
        let nudge = &g["expected"]["nudge"];
        let now = nudge["now_ms"].as_i64().unwrap();
        for c in nudge["cases"].as_array().unwrap() {
            let job = c["job"].as_str().unwrap();
            let stamp = c["nudge_ms"].as_i64().unwrap();
            assert_eq!(
                nudge_due_ms(job, now, stamp),
                c["due_ms"].as_i64(),
                "nudge {job} {stamp}"
            );
        }
    }

    #[test]
    fn golden_plan_with_policy_matches_perl() {
        let g = golden();
        let controls = &g["controls"];
        let row = &controls["sig1"];
        let now = g["now"].as_i64().unwrap();
        let cap = &g["pass_cap"];
        let case = &g["expected"]["plan_policy"];
        let policy = Policy::from_value(&case["policy"]);
        let planned = plan_with_policy(row, now, Some(cap), None, Some(&policy));
        for (i, exp) in case["jobs"].as_array().unwrap().iter().enumerate() {
            let got = &planned.jobs[i];
            assert_eq!(got.name, exp["name"].as_str().unwrap(), "job {i} name");
            assert_eq!(got.interval_seconds, exp["interval_seconds"].as_i64().unwrap(), "job {i} interval");
            assert_eq!(got.effective_seconds, exp["effective_seconds"].as_i64().unwrap(), "job {i} effective");
        }
        assert_eq!(planned.selected, vec![case["selected"][0].as_str().unwrap().to_string()]);
        assert_eq!(planned.pending, vec![case["pending"][0].as_str().unwrap().to_string()]);
        // No policy keeps the pure golden plan byte-identical.
        let plain = plan(row, now, Some(cap), None);
        assert_eq!(plain.selected, vec!["beta".to_string()]);
    }

    #[test]
    fn golden_adopt_matches_perl() {
        let g = golden();
        let adopt = &g["expected"]["adopt"];
        let defaults = &adopt["defaults"];

        for c in adopt["relay_ungroup"]["cases"].as_array().unwrap() {
            let mut row = c["row"].clone();
            assert_eq!(
                relay_ungroup(&mut row),
                c["changed"].as_bool().unwrap(),
                "relay_ungroup case {c}"
            );
            assert_eq!(row, c["after"], "relay_ungroup after {c}");
        }
        for c in adopt["clothesline"]["cases"].as_array().unwrap() {
            let mut row = c["row"].clone();
            assert_eq!(
                clothesline_retire(&mut row),
                c["changed"].as_bool().unwrap(),
                "clothesline case {c}"
            );
            assert_eq!(row, c["after"], "clothesline after {c}");
        }
        for c in adopt["navigation"]["cases"].as_array().unwrap() {
            let mut row = c["row"].clone();
            assert_eq!(
                navigation_default_migration(&mut row),
                c["changed"].as_bool().unwrap(),
                "navigation case {c}"
            );
            assert_eq!(row, c["after"], "navigation after {c}");
        }
        for c in adopt["merge_defaults"]["cases"].as_array().unwrap() {
            let mut row = c["row"].clone();
            assert_eq!(
                merge_defaults(&mut row, defaults),
                c["changed"].as_bool().unwrap(),
                "merge_defaults case {c}"
            );
            assert_eq!(row, c["after"], "merge_defaults after {c}");
        }
        for c in adopt["pristine"]["cases"].as_array().unwrap() {
            assert_eq!(
                is_pristine_row(&c["row"], defaults),
                c["expected"].as_bool().unwrap(),
                "pristine case {c}"
            );
        }
        for c in adopt["inherit"]["cases"].as_array().unwrap() {
            let mut own = c["own"].clone();
            assert_eq!(
                inherit_pristine(&mut own, &c["legacy"], defaults),
                c["changed"].as_bool().unwrap(),
                "inherit case {c}"
            );
            assert_eq!(own, c["after"], "inherit after {c}");
        }
        let device_types: Vec<String> = adopt["prune"]["device_types"]
            .as_array()
            .unwrap()
            .iter()
            .map(|v| v.as_str().unwrap().to_string())
            .collect();
        for c in adopt["prune"]["cases"].as_array().unwrap() {
            let mut controls = c["controls"].clone();
            let removed = prune_device_rows(&mut controls, &device_types, defaults);
            let expected: Vec<String> = c["removed"]
                .as_array()
                .unwrap()
                .iter()
                .map(|v| v.as_str().unwrap().to_string())
                .collect();
            assert_eq!(removed, expected, "prune case {c}");
            assert_eq!(controls, c["after"], "prune after {c}");
        }
        for c in adopt["needs_adoption"]["cases"].as_array().unwrap() {
            assert_eq!(
                row_needs_adoption(
                    c["adopted"].as_bool().unwrap(),
                    c["row_lc"].as_i64().unwrap(),
                    c["runtime_lc"].as_i64().unwrap()
                ),
                c["expected"].as_bool().unwrap(),
                "needs_adoption case {c}"
            );
        }
        let runtime_case = &adopt["adopt_runtime"];
        let mut jobs = runtime_case["jobs"].clone();
        let changed = adopt_runtime(
            &mut jobs,
            runtime_case["now_ms"].as_i64().unwrap(),
            runtime_case["process_start_ms"].as_i64().unwrap(),
        );
        assert_eq!(changed as i64, runtime_case["changed"].as_i64().unwrap());
        assert_eq!(jobs, runtime_case["after"]);
        for c in adopt["status"]["cases"].as_array().unwrap() {
            assert_eq!(
                status_for(
                    c["now_ms"].as_i64().unwrap(),
                    c["last_run_ms"].as_i64().unwrap(),
                    c["effective_seconds"].as_i64().unwrap()
                ),
                c["expected"].as_str().unwrap(),
                "status case {c}"
            );
        }
        for c in adopt["bare_jobs"]["cases"].as_array().unwrap() {
            let expected: Vec<String> = c["expected"]
                .as_array()
                .unwrap()
                .iter()
                .map(|v| v.as_str().unwrap().to_string())
                .collect();
            assert_eq!(bare_jobs(&c["row"]), expected, "bare_jobs case {c}");
        }
        for c in adopt["runtime_stamped"]["cases"].as_array().unwrap() {
            let mut runtime = c["runtime"].clone();
            let returned = runtime_stamped(&mut runtime, c["stamp"].as_i64().unwrap());
            assert_eq!(returned, c["returned"].as_i64().unwrap(), "runtime_stamped return {c}");
            assert_eq!(runtime, c["runtime_after"], "runtime_stamped after {c}");
        }
    }

    #[test]
    fn golden_plan_frac_matches_perl() {
        let g = golden();
        let pf = &g["expected"]["plan_frac"];
        let row = &pf["row"];
        let now = pf["now"].as_i64().unwrap();
        let planned = plan(row, now, Some(&pf["pass_cap"]), None);
        let expected = pf["jobs"].as_array().unwrap();
        assert_eq!(planned.jobs.len(), expected.len());
        let frac = |v: &Value| -> f64 {
            v.as_i64().map(|n| n as f64).unwrap_or_else(|| v.as_f64().unwrap())
        };
        for (i, exp) in expected.iter().enumerate() {
            let got = &planned.jobs[i];
            assert_eq!(got.name, exp["name"].as_str().unwrap(), "job {i} name");
            assert_eq!(got.pool, exp["pool"].as_str().map(str::to_string), "job {i} pool");
            assert_eq!(got.interval_ms, exp["interval_ms"].as_i64().unwrap(), "job {i} interval_ms");
            assert_eq!(got.effective_ms, exp["effective_ms"].as_i64().unwrap(), "job {i} effective_ms");
            assert_eq!(got.anchor_ms, exp["anchor_ms"].as_i64().unwrap(), "job {i} anchor_ms");
            assert_eq!(got.due_ms, exp["due_ms"].as_i64().unwrap(), "job {i} due_ms");
            assert_eq!(got.due, exp["due"].as_bool().unwrap(), "job {i} due");
            assert_eq!(got.interval_seconds, exp["interval_seconds"].as_i64().unwrap_or(0), "job {i} interval_seconds");
            assert_eq!(got.effective_seconds, exp["effective_seconds"].as_i64().unwrap_or(0), "job {i} effective_seconds");
            assert!((got.interval_ms as f64 / 1000.0 - frac(&exp["interval_seconds"])).abs() < 1e-9);
            assert!((got.effective_ms as f64 / 1000.0 - frac(&exp["effective_seconds"])).abs() < 1e-9);
        }
        assert_eq!(planned.selected, vec![pf["selected"][0].as_str().unwrap().to_string()]);
        assert_eq!(planned.pending, vec![pf["pending"][0].as_str().unwrap().to_string()]);
    }

    #[test]
    fn fractional_pace_keeps_the_millisecond_grid() {
        let row = json!({
            "__batch_groups": [{"id": "half", "label": "Half", "seconds": 0.5}],
            "pooled": {"group": "half", "interval": 30, "last_run": 0, "toggle": "on"},
            "websocket": {"interval": 0.5, "last_run": 600000, "toggle": "on"}
        });
        let before = plan(&row, 600499, Some(&json!(2)), None);
        assert_eq!(before.jobs[1].name, "websocket");
        assert_eq!(before.jobs[1].interval_ms, 500);
        assert_eq!(before.jobs[1].interval_seconds, 0);
        assert_eq!(before.jobs[1].due_ms, 600500);
        assert!(!before.jobs[1].due, "not due one ms before the 500 ms slot");

        let at = plan(&row, 600500, Some(&json!(2)), None);
        assert!(at.jobs[1].due, "due on the 500 ms slot");
        assert_eq!(at.selected, vec!["pooled".to_string(), "websocket".to_string()]);
        // A fractional pool seconds truncates like Perl's batch_pools int()
        // to the 900 s default; the job's own interval stays 30 s.
        assert_eq!(at.jobs[0].name, "pooled");
        assert_eq!(at.jobs[0].effective_ms, 900_000);
        assert_eq!(at.jobs[0].interval_ms, 30_000);

        assert_eq!(anchor_ms(&json!({"last_attempt": 600500, "last_run": 600000})), 600500);
        assert_eq!(slot_due_ms_at(500, 600500, 600500), 601000);

        let saver = Policy { phone_saver: true, ..Policy::default() };
        assert_eq!(policy_interval_ms("websocket", 500, &saver), 300_000);
        assert_eq!(policy_interval_ms("websocket", 100_000, &saver), 400_000);
        assert_eq!(policy_interval_ms("websocket", 450_000, &saver), 1_800_000);
        assert_eq!(policy_interval_ms("navigation", 500, &saver), 500);
        let sync = Policy { sync_cadence_seconds: 30, ..Policy::default() };
        assert_eq!(policy_interval_ms("git_sync", 500, &sync), 30_000);
    }
}
