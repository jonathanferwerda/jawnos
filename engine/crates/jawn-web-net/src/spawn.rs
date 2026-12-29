//! Thread boundary for jawn-web host functions (A4.9.3).
//!
//! A page thread may call only host functions tagged thread-safe; a DOM or
//! route host function is main-thread-only and is refused cleanly off the page
//! thread (or posted back to the page loop as an async job). No raw `DomSlot`
//! pointer is ever touched off the main thread — see `dom_bindings.rs`.
//! Hardening checks (`hardening.rs`) use a thread-local re-entrancy depth, so
//! they apply per thread. Route bridge calls are main-thread-only.

use std::collections::{BTreeMap, VecDeque};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};
use std::thread::{JoinHandle, ThreadId};

use jawn_web_core::containment::CrashLog;
use crate::policy::PagePolicy;
use jawn_web_core::runtime::{HostFunction, JsError, JsRuntime, JsValue};

/// Whether a host function may run on a spawned thread.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum HostThreadPolicy {
    /// DOM, route and other raw-pointer host functions stay on the page turn.
    MainThreadOnly,
    /// Pure host work that is safe to call from a worker thread.
    ThreadSafe,
}

/// One host call posted from a worker thread back to the page loop.
#[derive(Clone, Debug, PartialEq)]
pub struct PostedHostCall {
    pub name: String,
    pub args: Vec<JsValue>,
}

#[derive(Clone)]
struct BoundaryState {
    main_thread: ThreadId,
    policies: Arc<Mutex<BTreeMap<String, HostThreadPolicy>>>,
    posted: Arc<Mutex<VecDeque<PostedHostCall>>>,
    threads_admitted: Arc<AtomicBool>,
}

/// The per-page host/thread boundary (A4.9.3). Cloned into host wrappers.
#[derive(Clone)]
pub struct ThreadBoundary {
    state: Arc<BoundaryState>,
}

impl ThreadBoundary {
    /// Capture the current thread as the page's main thread. Call this on the
    /// page turn before installing host functions.
    pub fn new() -> ThreadBoundary {
        ThreadBoundary {
            state: Arc::new(BoundaryState {
                main_thread: std::thread::current().id(),
                policies: Arc::new(Mutex::new(BTreeMap::new())),
                posted: Arc::new(Mutex::new(VecDeque::new())),
                threads_admitted: Arc::new(AtomicBool::new(false)),
            }),
        }
    }

    pub fn main_thread(&self) -> ThreadId {
        self.state.main_thread
    }

    pub fn is_main_thread(&self) -> bool {
        std::thread::current().id() == self.state.main_thread
    }

    /// Register a host function's thread policy.
    pub fn register(&self, name: &str, policy: HostThreadPolicy) {
        self.state
            .policies
            .lock()
            .unwrap_or_else(|p| p.into_inner())
            .insert(name.to_string(), policy);
    }

    /// The policy for a registered host function; unknown hosts are treated as
    /// main-thread-only rather than silently thread-safe.
    pub fn host_policy(&self, name: &str) -> HostThreadPolicy {
        self.state
            .policies
            .lock()
            .unwrap_or_else(|p| p.into_inner())
            .get(name)
            .copied()
            .unwrap_or(HostThreadPolicy::MainThreadOnly)
    }

    /// Refuse a main-thread-only host function called from another thread.
    pub fn check_host(&self, name: &str) -> Result<(), JsError> {
        if self.host_policy(name) == HostThreadPolicy::MainThreadOnly && !self.is_main_thread() {
            return Err(JsError::with_name(
                "SecurityError",
                format!("host function '{name}' is main-thread-only; refused off the page thread"),
            ));
        }
        Ok(())
    }

    /// Register a host function and wrap it with the thread check, so a DOM or
    /// route call from a worker is refused before it can touch a raw pointer.
    pub fn define_host(
        &self,
        runtime: &mut dyn JsRuntime,
        name: &str,
        policy: HostThreadPolicy,
        func: HostFunction,
    ) -> Result<(), JsError> {
        self.register(name, policy);
        let boundary = self.clone();
        let key = name.to_string();
        let callback = Arc::new(Mutex::new(func));
        runtime.define_host_function(
            name,
            Box::new(move |args| {
                boundary.check_host(&key)?;
                let mut callback = callback
                    .lock()
                    .map_err(|_| JsError::new("host function lock poisoned"))?;
                callback(args)
            }),
        )
    }

    /// Post a host call from a worker thread to the page loop as an async job;
    /// the host drains these with [`ThreadBoundary::take_posted`] on the turn.
    pub fn post_host_call(&self, name: &str, args: &[JsValue]) -> Result<(), JsError> {
        self.state
            .posted
            .lock()
            .unwrap_or_else(|p| p.into_inner())
            .push_back(PostedHostCall {
                name: name.to_string(),
                args: args.to_vec(),
            });
        Ok(())
    }

    pub fn take_posted(&self) -> Vec<PostedHostCall> {
        let mut posted = self.state.posted.lock().unwrap_or_else(|p| p.into_inner());
        posted.drain(..).collect()
    }

    /// Admit threads only for a first-party page; untrusted content never
    /// gets spawn or shared memory (A4.9).
    pub fn admit_for_policy(&self, policy: &PagePolicy) -> bool {
        let admitted = matches!(policy.trust, crate::policy::PageTrust::FirstParty);
        self.state
            .threads_admitted
            .store(admitted, Ordering::SeqCst);
        admitted
    }

    pub fn set_threads_admitted(&self, admitted: bool) {
        self.state
            .threads_admitted
            .store(admitted, Ordering::SeqCst);
    }

    pub fn threads_admitted(&self) -> bool {
        self.state.threads_admitted.load(Ordering::SeqCst)
    }

    /// Push the admission decision onto a runtime seam.
    pub fn apply_to_runtime(&self, runtime: &mut dyn JsRuntime) -> Result<(), JsError> {
        runtime.set_thread_admission(self.threads_admitted())
    }
}

impl Default for ThreadBoundary {
    fn default() -> ThreadBoundary {
        ThreadBoundary::new()
    }
}

/// Run host work on a worker thread with crash containment (A4.9.4): a panic
/// is caught through `containment.rs`, recorded in `log`, and returned as a
/// `JsError` instead of unwinding through the host or poisoning the log.
pub fn spawn_contained_worker<T, F>(
    log: CrashLog,
    phase: &'static str,
    action: F,
) -> JoinHandle<Result<T, JsError>>
where
    T: Send + 'static,
    F: FnOnce() -> Result<T, JsError> + Send + 'static,
{
    std::thread::Builder::new()
        .name(format!("jawn-web-{phase}"))
        .spawn(move || match jawn_web_core::containment::contain(phase, action) {
            Ok(result) => result,
            Err(message) => {
                log.record(phase, message.clone());
                Err(JsError::new(format!(
                    "contained panic during {phase}: {message}"
                )))
            }
        })
        .expect("failed to start jawn-web worker")
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::policy::PagePolicy;
    use jawn_web_core::runtime::test_support::RecordingRuntime;

    #[test]
    fn main_thread_only_host_is_refused_off_the_page_thread() {
        let boundary = ThreadBoundary::new();
        let seen = Arc::new(Mutex::new(0usize));
        let counter = seen.clone();
        let mut runtime = RecordingRuntime::new();
        boundary
            .define_host(
                &mut runtime,
                "domCall",
                HostThreadPolicy::MainThreadOnly,
                Box::new(move |_| {
                    *counter.lock().unwrap() += 1;
                    Ok(JsValue::Number(1.0))
                }),
            )
            .unwrap();
        // On the page thread it runs; off it, the wrapper refuses first.
        assert_eq!(runtime.eval("domCall()").unwrap(), JsValue::Number(1.0));
        let off_main = boundary.clone();
        let error = std::thread::spawn(move || off_main.check_host("domCall"))
            .join()
            .unwrap()
            .unwrap_err();
        assert!(error.is_named("SecurityError"), "{}", error.message);
        assert!(error.message.contains("main-thread-only"));
        assert_eq!(*seen.lock().unwrap(), 1);
    }

    #[test]
    fn thread_safe_host_runs_off_the_page_thread_and_main_only_can_post() {
        let boundary = ThreadBoundary::new();
        let mut runtime = RecordingRuntime::new();
        boundary
            .define_host(
                &mut runtime,
                "pureWork",
                HostThreadPolicy::ThreadSafe,
                Box::new(|args| Ok(JsValue::Number(args.len() as f64))),
            )
            .unwrap();
        let worker_boundary = boundary.clone();
        let result = std::thread::spawn(move || {
            worker_boundary.check_host("pureWork")?;
            worker_boundary.post_host_call("domCall", &[JsValue::Number(7.0)])?;
            Ok::<_, JsError>(())
        })
        .join()
        .unwrap();
        assert!(result.is_ok());
        let posted = boundary.take_posted();
        assert_eq!(posted.len(), 1);
        assert_eq!(posted[0].name, "domCall");
        assert_eq!(posted[0].args, vec![JsValue::Number(7.0)]);
        assert!(boundary.take_posted().is_empty());
    }

    #[test]
    fn threads_are_admitted_only_for_first_party_policy() {
        let boundary = ThreadBoundary::new();
        assert!(!boundary.admit_for_policy(&PagePolicy::untrusted()));
        assert!(!boundary.threads_admitted());
        assert!(boundary.admit_for_policy(&PagePolicy::first_party()));
        assert!(boundary.threads_admitted());
    }

    #[test]
    fn hardened_worker_panic_is_contained_and_reported() {
        let log = CrashLog::new();
        let join = spawn_contained_worker(log.clone(), "thread", || -> Result<u32, JsError> {
            panic!("thread host exploded");
        });
        let error = join.join().unwrap().unwrap_err();
        assert!(error.message.contains("contained panic"), "{}", error.message);
        assert!(log.needs_reload());
        assert!(log.last().unwrap().message.contains("thread host exploded"));
        // A later clean worker is unaffected.
        let join = spawn_contained_worker(CrashLog::new(), "thread", || Ok(41 + 1));
        assert_eq!(join.join().unwrap().unwrap(), 42);
    }

    #[test]
    fn reentrancy_depth_is_per_thread() {
        use jawn_web_core::hardening::{host_call_depth, ReentrancyGuard};
        let guard = ReentrancyGuard::enter().unwrap();
        assert_eq!(host_call_depth(), 1);
        let depth = std::thread::spawn(|| {
            let inner = ReentrancyGuard::enter().unwrap();
            let observed = host_call_depth();
            drop(inner);
            observed
        })
        .join()
        .unwrap();
        assert_eq!(depth, 1, "a worker thread gets its own re-entrancy depth");
        drop(guard);
        assert_eq!(host_call_depth(), 0);
    }
}
