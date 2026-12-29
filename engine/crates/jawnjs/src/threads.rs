//! A4.9 shared-heap multithreading for `jawnjs`.
//!
//! One [`SharedRuntime`] holds the shared heap, environments, globals and
//! promise jobs; every thread runs a [`ThreadContext`] over it. Heap objects
//! and lexical environments live behind `Arc<Mutex<..>>` cells (A4.9.0), a
//! runtime gate serializes interpreter turns, and per-object locks protect the
//! cells under the lock-order rules documented in `docs/compositor-backed-engine.md`:
//! a thread never holds two object locks at once, a turn observes the GC
//! request at its next tick safepoint, and the stop-the-world pass happens at
//! the turn boundary while other threads are parked at the gate.

use std::collections::VecDeque;
use std::sync::atomic::{AtomicBool, AtomicU64, AtomicUsize, Ordering};
use std::sync::{Arc, Condvar, Mutex, Weak};
use std::thread::JoinHandle;

use super::*;

/// Opaque handle to an environment record shared across threads (A4.9.0).
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub struct EnvId(pub usize);

/// Admission policy for a thread execution context (A4.9).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum ThreadPolicy {
    /// Concurrent callbacks and `jawnos.spawn` for a first-party page.
    ConcurrentCallbacks,
    /// Host boundary functions that must stay on the page turn.
    MainThreadOnly,
}

struct ThreadTask {
    func: Value,
    args: Vec<Value>,
    completion: Option<ObjId>,
}

struct TaskQueue {
    tasks: VecDeque<ThreadTask>,
    closing: bool,
}

pub struct ThreadControl {
    id: u64,
    shared: Weak<SharedInner>,
    cancel: Arc<AtomicBool>,
    queue: Mutex<TaskQueue>,
    cv: Condvar,
    done: AtomicBool,
    last: Mutex<Option<Result<Value, String>>>,
    joiner: Mutex<Option<JoinHandle<()>>>,
}

/// Rust-side handle for a spawned jawnjs thread (A4.9.2).
#[derive(Clone)]
pub struct ThreadHandle {
    control: Arc<ThreadControl>,
    completion: Value,
}

impl ThreadControl {
    /// Heap values this control's queued tasks and last outcome still hold
    /// (job 00000636 (b)): GC roots for as long as the control is live.
    pub(crate) fn gc_root_values(&self) -> Vec<Value> {
        let mut values = Vec::new();
        {
            let queue = self.queue.lock().unwrap_or_else(|p| p.into_inner());
            for task in &queue.tasks {
                values.push(task.func.clone());
                values.extend(task.args.iter().cloned());
                if let Some(completion) = task.completion {
                    values.push(Value::Obj(completion));
                }
            }
        }
        {
            let last = self.last.lock().unwrap_or_else(|p| p.into_inner());
            if let Some(Ok(value)) = &*last {
                values.push(value.clone());
            }
        }
        values
    }
}

impl ThreadHandle {
    pub fn id(&self) -> u64 {
        self.control.id
    }

    /// Promise value settled when the initial callback finishes.
    pub fn promise(&self) -> Value {
        self.completion.clone()
    }

    pub fn is_done(&self) -> bool {
        self.control.done.load(Ordering::SeqCst) || self.last_set()
    }

    fn last_set(&self) -> bool {
        self.control
            .last
            .lock()
            .unwrap_or_else(|p| p.into_inner())
            .is_some()
    }

    pub fn terminate(&self) {
        self.control.cancel.store(true, Ordering::SeqCst);
        let mut queue = self.control.queue.lock().unwrap_or_else(|p| p.into_inner());
        queue.closing = true;
        self.control.cv.notify_all();
    }
}

/// Minimum post-GC live-object growth that triggers another turn collection,
/// so small heaps do not scan on every handful of temporary objects.
const TURN_GC_MIN_GROWTH_OBJECTS: usize = 4_096;
/// Garbage-growth fraction of the post-GC live set that triggers a turn GC.
/// For the ~195k-object Manager bundle this is ~19.5k garbage objects, turning
/// ~60 full collections/s during a 60 fps companion animation into a handful.
const TURN_GC_GROWTH_FRACTION_NUM: usize = 1;
const TURN_GC_GROWTH_FRACTION_DEN: usize = 10;
/// Longest gap between turn-boundary collections while turns are flowing: a
/// safety/hygiene bound for low-rate long-lived pages and slow leaks.
const TURN_GC_MAX_INTERVAL_MS: u64 = 2_000;
/// Start a collection at this fraction of the hard per-tick cap, reclaiming
/// before the fatal heap-budget stop can trip for a long-lived companion page.
const TURN_GC_NEAR_CAP_NUM: usize = 85;
const TURN_GC_NEAR_CAP_DEN: usize = 100;

/// Heap snapshot recorded just after an adaptive turn collection.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
struct TurnGcBaseline {
    at_ms: u64,
    live_objects: usize,
}

/// Decide whether a full mark/sweep is due at a host pump turn.
///
/// `baseline` is `None` before the first adaptive collection; the first turn
/// always collects to establish one. `max_heap_objects == 0` means there is no
/// hard cap. Pure so the cadence policy is unit-testable without a runtime or
/// a live clock (job 00000397: companion animation / turn-end GC CPU cost).
fn turn_gc_is_due(
    now_ms: u64,
    heap_objects: usize,
    max_heap_objects: usize,
    baseline: Option<TurnGcBaseline>,
) -> bool {
    let Some(base) = baseline else {
        return true;
    };
    if max_heap_objects > 0
        && heap_objects
            >= max_heap_objects
                .saturating_mul(TURN_GC_NEAR_CAP_NUM)
                / TURN_GC_NEAR_CAP_DEN
    {
        return true;
    }
    let garbage = heap_objects.saturating_sub(base.live_objects);
    let growth_threshold = base
        .live_objects
        .saturating_mul(TURN_GC_GROWTH_FRACTION_NUM)
        / TURN_GC_GROWTH_FRACTION_DEN;
    let growth_threshold = growth_threshold.max(TURN_GC_MIN_GROWTH_OBJECTS);
    if garbage >= growth_threshold {
        return true;
    }
    now_ms.saturating_sub(base.at_ms) >= TURN_GC_MAX_INTERVAL_MS
}

#[cfg(test)]
mod turn_gc_policy_tests {
    use super::*;

    fn base(at_ms: u64, live: usize) -> Option<TurnGcBaseline> {
        Some(TurnGcBaseline { at_ms, live_objects: live })
    }

    #[test]
    fn first_turn_always_collects() {
        assert!(turn_gc_is_due(100, 10, 500_000, None));
    }

    #[test]
    fn stable_heap_within_interval_skips() {
        // 195k live, 500 garbage, 100 ms after the last GC: nothing to do.
        assert!(!turn_gc_is_due(2_100, 195_500, 500_000, base(2_000, 195_000)));
    }

    #[test]
    fn garbage_growth_triggers() {
        // ~19.5k growth threshold for a 195k live heap; 20k garbage at 100 ms.
        assert!(turn_gc_is_due(2_100, 215_000, 500_000, base(2_000, 195_000)));
        // 15k garbage is just under the threshold and the interval is fresh.
        assert!(!turn_gc_is_due(2_100, 210_000, 500_000, base(2_000, 195_000)));
    }

    #[test]
    fn max_interval_triggers_on_low_growth() {
        // Only 100 garbage, but 3 s since the last turn collection.
        assert!(turn_gc_is_due(5_000, 195_100, 500_000, base(2_000, 195_000)));
    }

    #[test]
    fn near_cap_triggers_before_the_fatal_stop() {
        // Large post-GC live set (420k); 10k new garbage is under the 42k
        // growth threshold and the turn is fresh, but 430k >= 85% of 500k.
        assert!(turn_gc_is_due(2_050, 430_000, 500_000, base(2_000, 420_000)));
        // With no cap (0), the same fresh, below-growth numbers skip.
        assert!(!turn_gc_is_due(2_050, 430_000, 0, base(2_000, 420_000)));
    }

    #[test]
    fn queued_thread_task_values_survive_collection() {
        // (job 00000636 (b)) Values held only by a queued ThreadTask /
        // ThreadControl.last are GC roots via the registry collect_garbage
        // consults.
        let mut rt = Runtime::new();
        rt.eval("function taskFn(a) { return a.label; } var taskArg = { label: 'queued' }; var lastObj = { label: 'last' }; var compObj = Promise.resolve(1);")
            .unwrap();
        let func = rt.eval("taskFn").unwrap();
        let arg = rt.eval("taskArg").unwrap();
        let last = rt.eval("lastObj").unwrap();
        let completion = match rt.eval("compObj").unwrap() {
            Value::Obj(id) => Some(id),
            _ => None,
        };
        let control = Arc::new(ThreadControl {
            id: 999,
            shared: Weak::new(),
            cancel: Arc::new(AtomicBool::new(false)),
            queue: Mutex::new(TaskQueue {
                tasks: VecDeque::from([ThreadTask {
                    func: func.clone(),
                    args: vec![arg.clone()],
                    completion,
                }]),
                closing: false,
            }),
            cv: Condvar::new(),
            done: AtomicBool::new(false),
            last: Mutex::new(Some(Ok(last.clone()))),
            joiner: Mutex::new(None),
        });
        rt.thread_controls = Some(Arc::new(Mutex::new(vec![control.clone()])));
        rt.eval("taskFn = undefined; taskArg = undefined; lastObj = undefined; compObj = undefined;")
            .unwrap();
        for _ in 0..10 {
            rt.eval("for (var j = 0; j < 200; j++) { ({ junk: j }); }").unwrap();
            rt.collect_garbage();
        }
        let roots = control.gc_root_values();
        assert!(roots.contains(&func), "func task value collected");
        assert!(roots.contains(&arg), "arg task value collected");
        assert!(roots.contains(&last), "last outcome value collected");
        assert_eq!(
            rt.call_value(func, Value::Undefined, &[arg], false).ok().unwrap(),
            Value::Str("queued".to_string())
        );
    }

    #[test]
    fn small_heap_uses_the_growth_floor() {
        // live=100 -> 10% is 10, floored to 4096; 1000 garbage, fresh: skip.
        assert!(!turn_gc_is_due(2_050, 1_100, 500_000, base(2_000, 100)));
        // 5000 garbage crosses the floor: collect.
        assert!(turn_gc_is_due(2_050, 5_100, 500_000, base(2_000, 100)));
    }
}

struct SharedInner {
    runtime: Mutex<Runtime>,
    active_threads: AtomicUsize,
    thread_cap: AtomicUsize,
    next_thread: AtomicU64,
    gc_requested: Arc<AtomicBool>,
    safepoint_hits: Arc<AtomicUsize>,
    gc_collections: AtomicU64,
    turn_gc: Mutex<Option<TurnGcBaseline>>,
    panic_reports: Mutex<Vec<String>>,
    idle_threads: AtomicUsize,
    controls: Arc<Mutex<Vec<Arc<ThreadControl>>>>,
    threads_allowed: AtomicBool,
}

/// One runtime's heap, environments, globals and jobs shared by every thread
/// (A4.9.1). Each object and environment is an `Arc<Mutex<..>>`; the runtime
/// gate serializes interpreter turns while per-object locks protect the cells.
#[derive(Clone)]
pub struct SharedRuntime {
    inner: Arc<SharedInner>,
}

/// A thread execution context over one [`SharedRuntime`]. It owns its interrupt
/// flag and watchdog budgets but uses the shared heap and globals (A4.9.1).
pub struct ThreadContext {
    id: u64,
    shared: SharedRuntime,
    interrupt: Arc<AtomicBool>,
    budgets: Mutex<(Option<u64>, Option<u64>)>,
    heap_budget: Mutex<Option<usize>>,
}

impl ThreadContext {
    pub fn id(&self) -> u64 {
        self.id
    }

    /// Cooperative termination: the next interpreter tick stops the script
    /// with a `thread terminated` fatal error (A4.9.4).
    pub fn terminate(&self) {
        self.interrupt.store(true, Ordering::SeqCst);
    }

    pub fn set_budget(&self, max_steps: Option<u64>, max_time_ms: Option<u64>) {
        let mut budgets = self.budgets.lock().unwrap_or_else(|p| p.into_inner());
        *budgets = (max_steps, max_time_ms);
    }

    /// Per-thread live heap-object cap checked on every tick (A4.9.4).
    pub fn set_heap_budget(&self, max_heap_objects: Option<usize>) {
        let mut budget = self.heap_budget.lock().unwrap_or_else(|p| p.into_inner());
        *budget = max_heap_objects;
    }

    pub fn shared(&self) -> SharedRuntime {
        self.shared.clone()
    }

    fn with_runtime<R, F>(&self, f: F) -> Result<R, JsError>
    where
        F: FnOnce(&mut Runtime) -> Result<R, JsError>,
    {
        let mut rt = self
            .shared
            .inner
            .runtime
            .lock()
            .unwrap_or_else(|poison| poison.into_inner());
        let (steps, time_ms) = *self.budgets.lock().unwrap_or_else(|p| p.into_inner());
        let heap_budget = *self.heap_budget.lock().unwrap_or_else(|p| p.into_inner());
        let prev_steps = rt.max_steps;
        let prev_time = rt.max_time_ms;
        let prev_heap = rt.max_heap_objects;
        let prev_interrupt = rt.interrupt.clone();
        let prev_gc = rt.gc_requested.clone();
        let prev_hits = rt.safepoint_hits.clone();
        if let Some(steps) = steps {
            rt.set_max_steps(steps);
        }
        if let Some(time_ms) = time_ms {
            rt.set_max_time_ms(time_ms);
        }
        if let Some(heap) = heap_budget {
            rt.set_max_heap_objects(heap);
        }
        rt.interrupt = Some(self.interrupt.clone());
        rt.gc_requested = Some(self.shared.inner.gc_requested.clone());
        rt.safepoint_hits = Some(self.shared.inner.safepoint_hits.clone());
        rt.steps = 0;
        rt.started_at = Instant::now();
        let result = f(&mut rt);
        rt.interrupt = prev_interrupt;
        rt.gc_requested = prev_gc;
        rt.safepoint_hits = prev_hits;
        rt.max_steps = prev_steps;
        rt.max_time_ms = prev_time;
        rt.max_heap_objects = prev_heap;
        result
    }

    pub fn eval(&self, source: &str) -> Result<Value, JsError> {
        self.with_runtime(|rt| rt.eval(source))
    }

    pub fn call_global(&self, name: &str, args: &[Value]) -> Result<Value, JsError> {
        self.with_runtime(|rt| rt.call_global(name, args))
    }

    pub fn call_value(
        &self,
        func: Value,
        this: Value,
        args: &[Value],
        is_new: bool,
    ) -> Result<Value, JsError> {
        self.with_runtime(|rt| {
            rt.call_value(func, this, args, is_new)
                .map_err(|signal| rt.signal_to_error(signal))
        })
    }

    pub fn drain_jobs(&self) -> Result<(), JsError> {
        self.with_runtime(|rt| rt.drain_jobs())
    }
}

impl SharedRuntime {
    pub fn new() -> SharedRuntime {
        let inner = Arc::new(SharedInner {
            runtime: Mutex::new(Runtime::new()),
            active_threads: AtomicUsize::new(0),
            thread_cap: AtomicUsize::new(4),
            next_thread: AtomicU64::new(0),
            gc_requested: Arc::new(AtomicBool::new(false)),
            safepoint_hits: Arc::new(AtomicUsize::new(0)),
            gc_collections: AtomicU64::new(0),
            turn_gc: Mutex::new(None),
            panic_reports: Mutex::new(Vec::new()),
            idle_threads: AtomicUsize::new(0),
            controls: Arc::new(Mutex::new(Vec::new())),
            threads_allowed: AtomicBool::new(true),
        });
        {
            let mut rt = inner
                .runtime
                .lock()
                .unwrap_or_else(|poison| poison.into_inner());
            install_thread_api(&mut rt, &inner);
        }
        SharedRuntime { inner }
    }

    /// Create a new thread execution context over the shared runtime.
    pub fn new_thread(&self, _name: &str) -> ThreadContext {
        let id = self.inner.next_thread.fetch_add(1, Ordering::SeqCst) + 1;
        ThreadContext {
            id,
            shared: self.clone(),
            interrupt: Arc::new(AtomicBool::new(false)),
            budgets: Mutex::new((None, None)),
            heap_budget: Mutex::new(None),
        }
    }

    pub fn eval(&self, source: &str) -> Result<Value, JsError> {
        self.new_thread("main").eval(source)
    }

    pub fn call_global(&self, name: &str, args: &[Value]) -> Result<Value, JsError> {
        self.new_thread("main").call_global(name, args)
    }

    pub fn define_host_function(
        &self,
        name: &str,
        func: Box<dyn FnMut(&[Value]) -> Result<Value, JsError> + Send>,
    ) -> Result<(), JsError> {
        let mut rt = self
            .inner
            .runtime
            .lock()
            .unwrap_or_else(|poison| poison.into_inner());
        rt.define_host_function(name, func)
    }

    pub fn drain_jobs(&self) -> Result<(), JsError> {
        self.new_thread("main").drain_jobs()
    }

    /// Non-blocking page-turn pump: drains jobs only when the runtime gate is
    /// free, so a slow host callback on a worker thread never blocks frames or
    /// input (A4.9.2).
    pub fn try_pump(&self) -> bool {
        match self.inner.runtime.try_lock() {
            Ok(mut rt) => {
                let _ = rt.drain_jobs();
                true
            }
            Err(std::sync::TryLockError::Poisoned(poison)) => {
                let mut rt = poison.into_inner();
                let _ = rt.drain_jobs();
                true
            }
            Err(std::sync::TryLockError::WouldBlock) => false,
        }
    }

    pub fn active_threads(&self) -> usize {
        self.inner.active_threads.load(Ordering::SeqCst)
    }

    pub fn thread_cap(&self) -> usize {
        self.inner.thread_cap.load(Ordering::SeqCst)
    }

    pub fn set_thread_cap(&self, cap: usize) {
        self.inner.thread_cap.store(cap.max(1), Ordering::SeqCst);
    }

    pub fn idle_threads(&self) -> usize {
        self.inner.idle_threads.load(Ordering::SeqCst)
    }

    pub fn safepoint_hits(&self) -> usize {
        self.inner.safepoint_hits.load(Ordering::SeqCst)
    }

    pub fn gc_collections(&self) -> u64 {
        self.inner.gc_collections.load(Ordering::SeqCst)
    }

    pub fn set_threads_allowed(&self, allowed: bool) {
        self.inner.threads_allowed.store(allowed, Ordering::SeqCst);
        let mut rt = self
            .inner
            .runtime
            .lock()
            .unwrap_or_else(|p| p.into_inner());
        sync_thread_api(&mut rt, &self.inner, allowed);
    }

    pub fn threads_allowed(&self) -> bool {
        self.inner.threads_allowed.load(Ordering::SeqCst)
    }

    pub fn name(&self) -> &str {
        "jawnjs"
    }

    pub fn version(&self) -> &str {
        env!("CARGO_PKG_VERSION")
    }

    pub fn features(&self) -> Vec<&'static str> {
        let rt = self
            .inner
            .runtime
            .lock()
            .unwrap_or_else(|poison| poison.into_inner());
        rt.features()
    }

    pub fn set_max_steps(&self, max: u64) {
        let mut rt = self
            .inner
            .runtime
            .lock()
            .unwrap_or_else(|poison| poison.into_inner());
        rt.set_max_steps(max);
    }

    pub fn set_max_time_ms(&self, max: u64) {
        let mut rt = self
            .inner
            .runtime
            .lock()
            .unwrap_or_else(|poison| poison.into_inner());
        rt.set_max_time_ms(max);
    }

    pub fn set_max_heap_objects(&self, max: usize) {
        let mut rt = self
            .inner
            .runtime
            .lock()
            .unwrap_or_else(|poison| poison.into_inner());
        rt.set_max_heap_objects(max);
    }

    pub fn heap_objects(&self) -> usize {
        let rt = self
            .inner
            .runtime
            .lock()
            .unwrap_or_else(|poison| poison.into_inner());
        rt.heap_objects()
    }

    pub fn heap_bytes(&self) -> usize {
        let rt = self
            .inner
            .runtime
            .lock()
            .unwrap_or_else(|poison| poison.into_inner());
        rt.heap_bytes()
    }

    /// Heap slot vector length and capacity (diagnostics: a Vec that grew to a
    /// peak is the memory even when the live object count fell).
    pub fn heap_slots(&self) -> (usize, usize) {
        let rt = self
            .inner
            .runtime
            .lock()
            .unwrap_or_else(|poison| poison.into_inner());
        rt.heap_slots()
    }

    pub fn define_global(&self, name: &str, value: Value) {
        let mut rt = self
            .inner
            .runtime
            .lock()
            .unwrap_or_else(|poison| poison.into_inner());
        rt.define_global(name, value);
    }

    pub fn get_property(&self, value: &Value, key: &str) -> Result<Value, JsError> {
        let mut rt = self
            .inner
            .runtime
            .lock()
            .unwrap_or_else(|poison| poison.into_inner());
        rt.get_property(value, key)
    }

    pub fn set_property(&self, value: &Value, key: &str, next: Value) -> Result<(), JsError> {
        let mut rt = self
            .inner
            .runtime
            .lock()
            .unwrap_or_else(|poison| poison.into_inner());
        rt.set_property(value, key, next)
    }

    pub fn call_method(
        &self,
        value: &Value,
        key: &str,
        args: &[Value],
    ) -> Result<Value, JsError> {
        let mut rt = self
            .inner
            .runtime
            .lock()
            .unwrap_or_else(|poison| poison.into_inner());
        rt.call_method(value, key, args)
    }

    pub fn take_unhandled_rejections(&self) -> Vec<String> {
        let mut rt = self
            .inner
            .runtime
            .lock()
            .unwrap_or_else(|poison| poison.into_inner());
        rt.take_unhandled_rejections()
    }

    pub fn console_lines(&self) -> Vec<String> {
        let rt = self
            .inner
            .runtime
            .lock()
            .unwrap_or_else(|poison| poison.into_inner());
        rt.console_lines().to_vec()
    }

    /// Inspect a value the way a console prints it (A4.10).
    pub fn inspect(&self, value: &Value) -> String {
        let rt = self
            .inner
            .runtime
            .lock()
            .unwrap_or_else(|poison| poison.into_inner());
        rt.inspect(value)
    }

    /// Drain console lines with their levels and report how many were dropped
    /// after the cap (A4.10).
    pub fn take_console_entries(&self) -> (Vec<ConsoleLine>, usize) {
        let mut rt = self
            .inner
            .runtime
            .lock()
            .unwrap_or_else(|poison| poison.into_inner());
        let entries = rt.take_console_entries();
        let dropped = rt.console_dropped();
        if dropped > 0 {
            rt.clear_console_lines();
        }
        (entries, dropped)
    }

    /// Shared interrupt flag for the running eval (A4.10).
    pub fn interrupt_handle(&self) -> Arc<AtomicBool> {
        let rt = self
            .inner
            .runtime
            .lock()
            .unwrap_or_else(|poison| poison.into_inner());
        rt.interrupt_handle()
    }

    /// Admit or withdraw the in-page JS console host (A4.10.3).
    pub fn set_console_admission(&self, admitted: bool) {
        let mut rt = self
            .inner
            .runtime
            .lock()
            .unwrap_or_else(|poison| poison.into_inner());
        rt.set_console_admission(admitted);
    }

    pub fn panic_reports(&self) -> Vec<String> {
        self.inner
            .panic_reports
            .lock()
            .unwrap_or_else(|p| p.into_inner())
            .clone()
    }

    /// Request a stop-the-world GC (A4.9.4). The request is a safepoint: a
    /// running turn observes it on its next tick and the gate hands over at
    /// the turn boundary, so every thread is parked at the gate before the
    /// mark/sweep pass runs.
    pub fn request_gc(&self) -> Result<usize, JsError> {
        self.inner.gc_requested.store(true, Ordering::SeqCst);
        let mut rt = self
            .inner
            .runtime
            .lock()
            .unwrap_or_else(|poison| poison.into_inner());
        let reclaimed = rt.collect_garbage();
        self.inner
            .gc_collections
            .store(rt.gc_collections(), Ordering::SeqCst);
        self.inner.gc_requested.store(false, Ordering::SeqCst);
        Ok(reclaimed)
    }

    /// Best-effort collection at a host pump turn (timers, animation frames and
    /// jobs settled). The hot rAF/timer path calls this every turn; the full
    /// shared-heap mark/sweep is skipped unless heap growth, elapsed time or
    /// near-cap pressure warrants it, so an idle or companion-animated page does
    /// not run ~60 full collections per second over a stable ~195k-object live
    /// set. The first turn establishes a baseline. Explicit [`Self::request_gc`],
    /// teardown and worker/safepoint collections stay full.
    pub fn maybe_collect_at_turn(&self, now_ms: u64) -> Result<usize, JsError> {
        let baseline = self
            .inner
            .turn_gc
            .lock()
            .unwrap_or_else(|p| p.into_inner())
            .as_ref()
            .copied();
        let (heap_objects, max_heap_objects) = {
            let rt = self
                .inner
                .runtime
                .lock()
                .unwrap_or_else(|p| p.into_inner());
            (rt.heap_objects(), rt.max_heap_objects)
        };
        if !turn_gc_is_due(now_ms, heap_objects, max_heap_objects, baseline) {
            return Ok(0);
        }
        let reclaimed = self.request_gc()?;
        let live_objects = {
            let rt = self
                .inner
                .runtime
                .lock()
                .unwrap_or_else(|p| p.into_inner());
            rt.heap_objects()
        };
        *self
            .inner
            .turn_gc
            .lock()
            .unwrap_or_else(|p| p.into_inner()) = Some(TurnGcBaseline {
            at_ms: now_ms,
            live_objects,
        });
        Ok(reclaimed)
    }

    /// Spawn a thread around a JS function value on this shared runtime.
    pub fn spawn_function(&self, func: Value, args: &[Value]) -> Result<ThreadHandle, JsError> {
        let mut rt = self
            .inner
            .runtime
            .lock()
            .unwrap_or_else(|poison| poison.into_inner());
        if !rt.is_function(&func) {
            return Err(JsError::with_name(
                "TypeError",
                "jawnos.spawn expects a function",
            ));
        }
        let completion = rt.pending_promise();
        let control = self.start_worker(&mut rt, func, args.to_vec(), Some(completion))?;
        Ok(ThreadHandle {
            control,
            completion: Value::Obj(completion),
        })
    }

    fn start_worker(
        &self,
        _rt: &mut Runtime,
        func: Value,
        args: Vec<Value>,
        completion: Option<ObjId>,
    ) -> Result<Arc<ThreadControl>, JsError> {
        if !self.inner.threads_allowed.load(Ordering::SeqCst) {
            return Err(JsError::with_name(
                "SecurityError",
                "threads are not admitted for this page",
            ));
        }
        let cap = self.inner.thread_cap.load(Ordering::SeqCst).max(1);
        let reserved = loop {
            let active = self.inner.active_threads.load(Ordering::SeqCst);
            if active >= cap {
                break false;
            }
            if self
                .inner
                .active_threads
                .compare_exchange(active, active + 1, Ordering::SeqCst, Ordering::SeqCst)
                .is_ok()
            {
                break true;
            }
        };
        if !reserved {
            return Err(JsError::new(format!(
                "thread cap reached ({cap}); spawn refused"
            )));
        }
        let id = self.inner.next_thread.fetch_add(1, Ordering::SeqCst) + 1;
        let control = Arc::new(ThreadControl {
            id,
            shared: Arc::downgrade(&self.inner),
            cancel: Arc::new(AtomicBool::new(false)),
            queue: Mutex::new(TaskQueue {
                tasks: VecDeque::from([ThreadTask {
                    func,
                    args,
                    completion,
                }]),
                closing: false,
            }),
            cv: Condvar::new(),
            done: AtomicBool::new(false),
            last: Mutex::new(None),
            joiner: Mutex::new(None),
        });
        self.inner
            .controls
            .lock()
            .unwrap_or_else(|p| p.into_inner())
            .push(control.clone());
        let worker = control.clone();
        match std::thread::Builder::new()
            .name(format!("jawnjs-thread-{id}"))
            .spawn(move || run_worker(worker))
        {
            Ok(handle) => {
                *control.joiner.lock().unwrap_or_else(|p| p.into_inner()) = Some(handle);
                Ok(control)
            }
            Err(error) => {
                self.inner.active_threads.fetch_sub(1, Ordering::SeqCst);
                Err(JsError::new(format!("could not start thread: {error}")))
            }
        }
    }

    /// Close idle worker threads and join them deterministically (A4.9.4).
    pub fn shutdown(&self) {
        let controls = self
            .inner
            .controls
            .lock()
            .unwrap_or_else(|p| p.into_inner())
            .clone();
        for control in &controls {
            control.cancel.store(true, Ordering::SeqCst);
            let mut queue = control.queue.lock().unwrap_or_else(|p| p.into_inner());
            queue.closing = true;
            control.cv.notify_all();
        }
        for control in controls {
            let handle = control.joiner.lock().unwrap_or_else(|p| p.into_inner()).take();
            if let Some(handle) = handle {
                let _ = handle.join();
            }
        }
    }
}

impl Default for SharedRuntime {
    fn default() -> SharedRuntime {
        SharedRuntime::new()
    }
}

fn install_thread_api(rt: &mut Runtime, shared: &Arc<SharedInner>) {
    // (job 00000636 (b)) Queued thread-task Values are GC roots: let
    // collect_garbage consult the live control registry.
    rt.thread_controls = Some(shared.controls.clone());
    let allowed = shared.threads_allowed.load(Ordering::SeqCst);
    sync_thread_api(rt, shared, allowed);
}

/// Install or withdraw the thread surface (`jawnos.spawn`, `jawnos.threads`
/// and `Worker`) to match `allowed` (A4.9.5): an untrusted page has no thread
/// globals at all.
fn sync_thread_api(rt: &mut Runtime, shared: &Arc<SharedInner>, allowed: bool) {
    let global = rt.global_obj;
    let ns = match rt.get_prop(global, "jawnos") {
        Value::Obj(id) => id,
        _ => {
            let id = rt.alloc(ObjKind::Object);
            rt.set_prop(global, "jawnos", Value::Obj(id));
            id
        }
    };
    if !allowed {
        rt.set_prop(ns, "spawn", Value::Undefined);
        rt.set_prop(ns, "threads", Value::Bool(false));
        rt.set_prop(global, "Worker", Value::Undefined);
        return;
    }
    let weak = Arc::downgrade(shared);
    let spawn = rt.native_closure("spawn", move |rt, args, _this, _new| {
        let func = args.first().cloned().unwrap_or(Value::Undefined);
        let rest: Vec<Value> = if args.len() > 1 {
            args[1..].to_vec()
        } else {
            Vec::new()
        };
        spawn_js_thread(rt, &weak, func, rest)
            .map_err(|error| Signal::Throw(rt.error_value("Error", &error.message)))
    });
    rt.set_prop(ns, "spawn", spawn);
    rt.set_prop(ns, "threads", Value::Bool(true));
    install_worker_api(rt, shared);
}

struct WorkerState {
    handler: Value,
    control: Mutex<Option<Arc<ThreadControl>>>,
    terminated: AtomicBool,
}

/// The thin first-party `Worker` shim over `jawnos.spawn` (A4.9.5). A worker
/// handler is a function run off the page turn on the shared heap; `postMessage`
/// queues it on the worker thread and `onmessage`/`onerror` fire on the page
/// turn when the promise settles. Installed only while threads are admitted.
fn install_worker_api(rt: &mut Runtime, shared: &Arc<SharedInner>) {
    let weak = Arc::downgrade(shared);
    let ctor = rt.native_closure("Worker", move |rt, args, _this, _new| {
        let handler = args.first().cloned().unwrap_or(Value::Undefined);
        if !rt.is_function(&handler) {
            return Err(Signal::Throw(rt.error_value(
                "TypeError",
                "Worker expects a function (first-party shim over jawnos.spawn)",
            )));
        }
        let worker = rt.alloc(ObjKind::Object);
        let state = Arc::new(WorkerState {
            handler,
            control: Mutex::new(None),
            terminated: AtomicBool::new(false),
        });
        let post_state = state.clone();
        let post_weak = weak.clone();
        let post_captures = [state.handler.clone()];
        let post_message = rt.native_closure_rooted("postMessage", &post_captures, move |rt, args, _this, _new| {
            if post_state.terminated.load(Ordering::SeqCst) {
                return Ok(Value::Undefined);
            }
            let message = args.first().cloned().unwrap_or(Value::Undefined);
            let completion = rt.pending_promise();
            let existing = post_state
                .control
                .lock()
                .unwrap_or_else(|p| p.into_inner())
                .clone();
            match existing {
                Some(control) => {
                    let mut queue = control.queue.lock().unwrap_or_else(|p| p.into_inner());
                    if queue.closing {
                        return Err(Signal::Throw(
                            rt.error_value("Error", "worker is terminated"),
                        ));
                    }
                    queue.tasks.push_back(ThreadTask {
                        func: post_state.handler.clone(),
                        args: vec![message],
                        completion: Some(completion),
                    });
                    drop(queue);
                    control.cv.notify_one();
                }
                None => {
                    let inner = post_weak.upgrade().ok_or_else(|| {
                        Signal::Throw(
                            rt.error_value("Error", "shared runtime no longer available"),
                        )
                    })?;
                    let shared = SharedRuntime { inner };
                    let control = shared
                        .start_worker(
                            rt,
                            post_state.handler.clone(),
                            vec![message],
                            Some(completion),
                        )
                        .map_err(|error| {
                            Signal::Throw(rt.error_value("Error", &error.message))
                        })?;
                    *post_state.control.lock().unwrap_or_else(|p| p.into_inner()) =
                        Some(control);
                }
            }
            let promise = Value::Obj(completion);
            let ok_worker = worker;
            let on_ok = rt.native_closure_capturing("workerMessage", &[Value::Obj(ok_worker)], move |rt, args, _this, _new| {
                let value = args.first().cloned().unwrap_or(Value::Undefined);
                let event = rt.alloc(ObjKind::Object);
                rt.set_prop(event, "data", value);
                let target = rt.get_prop(ok_worker, "onmessage");
                if rt.is_function(&target) {
                    let _ = rt.call_value(
                        target,
                        Value::Obj(ok_worker),
                        &[Value::Obj(event)],
                        false,
                    );
                }
                Ok(Value::Undefined)
            });
            let err_worker = worker;
            let on_err = rt.native_closure_capturing("workerError", &[Value::Obj(err_worker)], move |rt, args, _this, _new| {
                let value = args.first().cloned().unwrap_or(Value::Undefined);
                let message = match &value {
                    Value::Obj(id) => match rt.get_prop(*id, "message") {
                        Value::Str(text) => text.clone(),
                        _ => "worker failed".to_string(),
                    },
                    Value::Str(text) => text.clone(),
                    _ => "worker failed".to_string(),
                };
                let event = rt.alloc(ObjKind::Object);
                rt.set_prop(event, "message", Value::Str(message));
                rt.set_prop(event, "error", value);
                let target = rt.get_prop(err_worker, "onerror");
                if rt.is_function(&target) {
                    let _ = rt.call_value(
                        target,
                        Value::Obj(err_worker),
                        &[Value::Obj(event)],
                        false,
                    );
                }
                Ok(Value::Undefined)
            });
            rt.call_method(&promise, "then", &[on_ok, on_err])
                .map_err(|error| Signal::Throw(rt.error_value("Error", &error.message)))?;
            Ok(Value::Undefined)
        });
        rt.set_prop(worker, "postMessage", post_message);
        let term_state = state.clone();
        let terminate = rt.native_closure("terminate", move |_rt, _args, _this, _new| {
            term_state.terminated.store(true, Ordering::SeqCst);
            if let Some(control) = term_state
                .control
                .lock()
                .unwrap_or_else(|p| p.into_inner())
                .take()
            {
                control.cancel.store(true, Ordering::SeqCst);
                {
                    let mut queue = control.queue.lock().unwrap_or_else(|p| p.into_inner());
                    queue.closing = true;
                }
                control.cv.notify_all();
            }
            Ok(Value::Undefined)
        });
        rt.set_prop(worker, "terminate", terminate);
        rt.set_prop(worker, "onmessage", Value::Null);
        rt.set_prop(worker, "onerror", Value::Null);
        Ok(Value::Obj(worker))
    });
    let global = rt.global_obj;
    rt.set_prop(global, "Worker", ctor);
}

fn spawn_js_thread(
    rt: &mut Runtime,
    weak: &Weak<SharedInner>,
    func: Value,
    args: Vec<Value>,
) -> Result<Value, JsError> {
    if !rt.is_function(&func) {
        return Err(JsError::with_name(
            "TypeError",
            "jawnos.spawn expects a function",
        ));
    }
    let shared_inner = weak
        .upgrade()
        .ok_or_else(|| JsError::new("shared runtime no longer available"))?;
    let shared = SharedRuntime {
        inner: shared_inner,
    };
    let completion = rt.pending_promise();
    let control = shared.start_worker(rt, func, args, Some(completion))?;
    let handle = rt.alloc(ObjKind::Object);
    rt.set_prop(handle, "id", Value::Num(control.id as f64));
    rt.set_prop(handle, "promise", Value::Obj(completion));
    let join = rt.native_closure_capturing("join", &[Value::Obj(completion)], move |_rt, _args, _this, _new| {
        Ok(Value::Obj(completion))
    });
    rt.set_prop(handle, "join", join);
    let terminate_control = control.clone();
    let terminate = rt.native_closure("terminate", move |_rt, _args, _this, _new| {
        terminate_control.cancel.store(true, Ordering::SeqCst);
        {
            let mut queue = terminate_control
                .queue
                .lock()
                .unwrap_or_else(|p| p.into_inner());
            queue.closing = true;
        }
        terminate_control.cv.notify_all();
        Ok(Value::Bool(true))
    });
    rt.set_prop(handle, "terminate", terminate);
    let post_control = control.clone();
    let post = rt.native_closure("post", move |rt, args, _this, _new| {
        let func = args.first().cloned().unwrap_or(Value::Undefined);
        if !rt.is_function(&func) {
            return Err(Signal::Throw(rt.error_value(
                "TypeError",
                "thread post expects a function",
            )));
        }
        let rest: Vec<Value> = if args.len() > 1 {
            args[1..].to_vec()
        } else {
            Vec::new()
        };
        let promise = rt.pending_promise();
        {
            let mut queue = post_control.queue.lock().unwrap_or_else(|p| p.into_inner());
            if queue.closing {
                return Err(Signal::Throw(rt.error_value("Error", "thread is closed")));
            }
            queue.tasks.push_back(ThreadTask {
                func,
                args: rest,
                completion: Some(promise),
            });
        }
        post_control.cv.notify_one();
        Ok(Value::Obj(promise))
    });
    rt.set_prop(handle, "post", post);
    Ok(Value::Obj(handle))
}

fn run_worker(control: Arc<ThreadControl>) {
    let shared = match control.shared.upgrade() {
        Some(shared) => shared,
        None => return,
    };
    let ctx = ThreadContext {
        id: control.id,
        shared: SharedRuntime {
            inner: shared.clone(),
        },
        interrupt: control.cancel.clone(),
        budgets: Mutex::new((None, None)),
        heap_budget: Mutex::new(None),
    };
    loop {
        let task = {
            let mut queue = control.queue.lock().unwrap_or_else(|p| p.into_inner());
            loop {
                if let Some(task) = queue.tasks.pop_front() {
                    break task;
                }
                if queue.closing {
                    finish_worker(&control, &shared);
                    return;
                }
                shared.idle_threads.fetch_add(1, Ordering::SeqCst);
                queue = control.cv.wait(queue).unwrap_or_else(|p| p.into_inner());
                shared.idle_threads.fetch_sub(1, Ordering::SeqCst);
            }
        };
        let outcome = if control.cancel.load(Ordering::SeqCst) {
            Err("thread terminated".to_string())
        } else {
            let func = task.func.clone();
            let args = task.args.clone();
            match std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
                ctx.call_value(func, Value::Undefined, &args, false)
            })) {
                Ok(Ok(value)) => Ok(value),
                Ok(Err(error)) => Err(error.to_string()),
                Err(payload) => {
                    let message = if let Some(text) = payload.downcast_ref::<&str>() {
                        (*text).to_string()
                    } else if let Some(text) = payload.downcast_ref::<String>() {
                        text.clone()
                    } else {
                        "thread panicked".to_string()
                    };
                    shared
                        .panic_reports
                        .lock()
                        .unwrap_or_else(|p| p.into_inner())
                        .push(format!("thread {}: {message}", control.id));
                    Err(format!("thread panicked: {message}"))
                }
            }
        };
        *control.last.lock().unwrap_or_else(|p| p.into_inner()) = Some(outcome.clone());
        if let Some(promise) = task.completion {
            let mut rt = shared
                .runtime
                .lock()
                .unwrap_or_else(|poison| poison.into_inner());
            match outcome {
                Ok(value) => rt.settle_promise(promise, true, value),
                Err(message) => {
                    let error = rt.error_value("Error", &message);
                    rt.settle_promise(promise, false, error);
                }
            }
        }
    }
}

fn finish_worker(control: &ThreadControl, shared: &SharedInner) {
    control.done.store(true, Ordering::SeqCst);
    control.cv.notify_all();
    shared.active_threads.fetch_sub(1, Ordering::SeqCst);
}
