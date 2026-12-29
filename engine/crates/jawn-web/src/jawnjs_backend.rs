//! `jawnjs` backend behind the neutral `JsRuntime` seam (A4.6/A4.7).
//!
//! This adapter lets the dependency-free own runtime (`engine/crates/jawnjs`)
//! run the conformance corpus and host-function ABI behind the seam, with no C
//! shim. It is compiled only under the
//! `jawnjs` Cargo feature so the default `jawn-web` build stays free of even
//! the local path dependency. Values and host callbacks cross by conversion;
//! object handles are runtime-local ids mapped 1:1 across the seam.

use std::sync::atomic::AtomicBool;
use std::sync::Arc;

use jawnjs::{JsError as JawnJsError, ObjId, SharedRuntime as JawnJs, Value as JawnValue};

use jawn_web_core::runtime::{
    HostFunction, JsConsoleLevel, JsConsoleLine, JsError, JsObject, JsRuntime, JsValue,
    RuntimeCapabilities,
};
use jawn_web_core::watchdog::WatchdogBudget;

/// Mirrors `jawnjs`'s default per-eval instruction budget; used when the host
/// watchdog leaves steps unlimited.
const JAWNJS_DEFAULT_MAX_STEPS: u64 = 50_000_000;

/// Mirrors `jawnjs`'s default live heap-object cap; a policy of 0 keeps it.
const JAWNJS_DEFAULT_MAX_HEAP_OBJECTS: usize = 500_000;

/// A [`JsRuntime`] backed by the own `jawnjs` interpreter.
pub struct JawnJsRuntime {
    inner: JawnJs,
}

impl JawnJsRuntime {
    /// Construct the backend. Infallible today; returns a [`JsError`] to match
    /// the other backends' constructor shape and future initialization budgets.
    pub fn new() -> Result<Self, JsError> {
        Ok(JawnJsRuntime {
            inner: JawnJs::new(),
        })
    }
}

fn to_seam(value: &JawnValue) -> JsValue {
    match value {
        JawnValue::Undefined => JsValue::Undefined,
        JawnValue::Null => JsValue::Null,
        JawnValue::Bool(b) => JsValue::Bool(*b),
        JawnValue::Num(n) => JsValue::Number(*n),
        JawnValue::Str(s) => JsValue::String(s.clone()),
        // The neutral seam has no BigInt/Symbol variants yet; carry the
        // primitive's textual form across it (job 00000074).
        JawnValue::BigInt(n) => JsValue::String(n.to_string()),
        JawnValue::Symbol(_, description) => JsValue::String(format!("Symbol({description})")),
        JawnValue::Obj(id) => JsValue::Object(JsObject(id.0 as u64)),
    }
}

fn from_seam(value: &JsValue) -> JawnValue {
    match value {
        JsValue::Undefined => JawnValue::Undefined,
        JsValue::Null => JawnValue::Null,
        JsValue::Bool(b) => JawnValue::Bool(*b),
        JsValue::Number(n) => JawnValue::Num(*n),
        JsValue::String(s) => JawnValue::Str(s.clone()),
        JsValue::Object(object) => JawnValue::Obj(ObjId(object.0 as usize)),
    }
}

fn map_error(error: JawnJsError) -> JsError {
    let mut mapped = JsError::with_name(error.name, error.message);
    if let Some(stack) = error.stack {
        mapped = mapped.with_stack(stack);
    }
    mapped.line = error.line;
    mapped.column = error.column;
    if error.incomplete {
        mapped = mapped.with_incomplete();
    }
    mapped
}

impl JsRuntime for JawnJsRuntime {
    fn name(&self) -> &str {
        "jawnjs"
    }

    fn capabilities(&self) -> RuntimeCapabilities {
        let mut caps = RuntimeCapabilities::new("jawnjs", self.inner.version());
        for feature in self.inner.features() {
            caps = caps.with_feature(feature);
        }
        caps
    }

    fn eval(&mut self, source: &str) -> Result<JsValue, JsError> {
        self.inner
            .eval(source)
            .map(|value| to_seam(&value))
            .map_err(map_error)
    }

    fn define_host_function(&mut self, name: &str, func: HostFunction) -> Result<(), JsError> {
        // The seam callback is `Send`; jawnjs stores a single-threaded boxed
        // closure. Moving the Send box into the non-Send closure is sound: the
        // resulting closure is simply never sent across threads, which jawnjs
        // does not require.
        let mut callback = func;
        self.inner.define_host_function(
            name,
            Box::new(move |args: &[JawnValue]| {
                let seam_args: Vec<JsValue> = args.iter().map(to_seam).collect();
                match callback(&seam_args) {
                    Ok(value) => Ok(from_seam(&value)),
                    Err(error) => {
                        let mut mapped = JawnJsError::with_name(error.name, error.message);
                        if let Some(stack) = error.stack {
                            mapped = mapped.with_stack(stack);
                        }
                        Err(mapped)
                    }
                }
            }),
        )
        .map_err(map_error)?;
        Ok(())
    }

    fn call_global(&mut self, name: &str, args: &[JsValue]) -> Result<JsValue, JsError> {
        let js_args: Vec<JawnValue> = args.iter().map(from_seam).collect();
        self.inner
            .call_global(name, &js_args)
            .map(|value| to_seam(&value))
            .map_err(map_error)
    }

    fn drain_jobs(&mut self) -> Result<(), JsError> {
        self.inner.drain_jobs().map_err(map_error)?;
        let pending = self.inner.take_unhandled_rejections();
        for reason in pending {
            // Report through the page shim so onunhandledrejection, the
            // RejectionLog and the house console see it; a bare runtime with
            // no shim installed simply has nothing to report to.
            let _ = self
                .inner
                .call_global("__jawn_report_rejection", &[JawnValue::Str(reason)]);
            let _ = self.inner.drain_jobs();
        }
        Ok(())
    }

    fn collect_garbage(&mut self) -> usize {
        self.inner.request_gc().unwrap_or(0)
    }

    fn heap_stats(&self) -> (usize, usize) {
        (self.inner.heap_objects(), self.inner.heap_bytes())
    }

    fn heap_slots(&self) -> (usize, usize) {
        self.inner.heap_slots()
    }

    fn collect_garbage_turn(&mut self, now_ms: u64) -> usize {
        // Adaptive turn-boundary GC (job 00000397): skip the full shared-heap
        // mark/sweep while the companion/page heap is stable and recent;
        // explicit collect_garbage/request_gc and teardown stay full. Best
        // effort, matching the `let _ =` call site.
        self.inner.maybe_collect_at_turn(now_ms).unwrap_or(0)
    }

    fn set_watchdog(&mut self, budget: WatchdogBudget) -> Result<(), JsError> {
        self.inner
            .set_max_steps(budget.max_steps.unwrap_or(JAWNJS_DEFAULT_MAX_STEPS));
        self.inner.set_max_time_ms(budget.max_time_ms.unwrap_or(0));
        Ok(())
    }

    fn set_heap_objects(&mut self, max: usize) -> Result<(), JsError> {
        self.inner.set_max_heap_objects(if max > 0 {
            max
        } else {
            JAWNJS_DEFAULT_MAX_HEAP_OBJECTS
        });
        Ok(())
    }

    fn define_global(&mut self, name: &str, value: JsValue) -> Result<(), JsError> {
        self.inner.define_global(name, from_seam(&value));
        Ok(())
    }

    fn get_property(&mut self, target: &JsValue, name: &str) -> Result<JsValue, JsError> {
        let target = from_seam(target);
        self.inner
            .get_property(&target, name)
            .map(|value| to_seam(&value))
            .map_err(map_error)
    }

    fn set_property(
        &mut self,
        target: &JsValue,
        name: &str,
        value: JsValue,
    ) -> Result<(), JsError> {
        let target = from_seam(target);
        self.inner
            .set_property(&target, name, from_seam(&value))
            .map_err(map_error)
    }

    fn call_method(
        &mut self,
        target: &JsValue,
        name: &str,
        args: &[JsValue],
    ) -> Result<JsValue, JsError> {
        let target = from_seam(target);
        let js_args: Vec<JawnValue> = args.iter().map(from_seam).collect();
        self.inner
            .call_method(&target, name, &js_args)
            .map(|value| to_seam(&value))
            .map_err(map_error)
    }

    fn set_thread_admission(&mut self, admitted: bool) -> Result<(), JsError> {
        self.inner.set_threads_allowed(admitted);
        Ok(())
    }

    fn inspect(&self, value: &JsValue) -> Result<String, JsError> {
        Ok(self.inner.inspect(&from_seam(value)))
    }

    fn take_console_entries(&mut self) -> (Vec<JsConsoleLine>, usize) {
        let (entries, dropped) = self.inner.take_console_entries();
        let lines = entries
            .into_iter()
            .map(|line| JsConsoleLine {
                level: match line.level {
                    jawnjs::ConsoleLevel::Log => JsConsoleLevel::Log,
                    jawnjs::ConsoleLevel::Info => JsConsoleLevel::Info,
                    jawnjs::ConsoleLevel::Warn => JsConsoleLevel::Warn,
                    jawnjs::ConsoleLevel::Error => JsConsoleLevel::Error,
                    jawnjs::ConsoleLevel::Debug => JsConsoleLevel::Debug,
                },
                text: line.text,
            })
            .collect();
        (lines, dropped)
    }

    fn interrupt_handle(&self) -> Option<Arc<AtomicBool>> {
        Some(self.inner.interrupt_handle())
    }

    fn set_console_admission(&mut self, admitted: bool) -> Result<(), JsError> {
        self.inner.set_console_admission(admitted);
        Ok(())
    }
}
