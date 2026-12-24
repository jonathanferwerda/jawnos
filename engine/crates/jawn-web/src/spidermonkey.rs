//! SpiderMonkey 128 backend for the `JsRuntime` seam (feature `spidermonkey`).
//!
//! The Rust side owns host callbacks and value conversion; `c/spidermonkey_shim.cpp`
//! translates between the small C ABI and SpiderMonkey's C++ API. The default
//! build never compiles the shim, so offline tests keep their zero-dependency
//! build.

use std::cell::RefCell;
use std::ffi::{CStr, CString};
use std::os::raw::{c_char, c_int, c_void};
use std::ptr;

use crate::route_bridge::{LineRouteTransport, RouteBridge, RouteTransport};
use crate::runtime::{
    HostFunction, JsError, JsObject, JsRuntime, JsValue, RuntimeCapabilities,
};
use crate::watchdog::WatchdogBudget;

#[repr(C)]
struct JwJsEngine {
    _private: [u8; 0],
}

#[repr(C)]
#[derive(Clone, Copy)]
struct JwJsValue {
    tag: u32,
    boolean: u32,
    number: f64,
    object: u64,
    string: *mut c_char,
    string_len: usize,
}

impl JwJsValue {
    fn empty() -> JwJsValue {
        JwJsValue {
            tag: 0,
            boolean: 0,
            number: 0.0,
            object: 0,
            string: ptr::null_mut(),
            string_len: 0,
        }
    }
}

type JwHostCallback = extern "C" fn(
    user: *mut c_void,
    id: u64,
    args: *const JwJsValue,
    argc: usize,
    out: *mut JwJsValue,
    error_buf: *mut c_char,
    error_len: usize,
);

extern "C" {
    fn jw_js_new(
        callback: JwHostCallback,
        user: *mut c_void,
        error: *mut *mut c_char,
    ) -> *mut JwJsEngine;
    fn jw_js_free(engine: *mut JwJsEngine);
    fn jw_js_define_function(
        engine: *mut JwJsEngine,
        name: *const c_char,
        id: u64,
        error: *mut *mut c_char,
    ) -> c_int;
    fn jw_js_eval(
        engine: *mut JwJsEngine,
        source: *const c_char,
        len: usize,
        out: *mut JwJsValue,
        error: *mut *mut c_char,
    ) -> c_int;
    fn jw_js_call_global(
        engine: *mut JwJsEngine,
        name: *const c_char,
        args: *const JwJsValue,
        argc: usize,
        out: *mut JwJsValue,
        error: *mut *mut c_char,
    ) -> c_int;
    fn jw_js_drain_jobs(engine: *mut JwJsEngine, error: *mut *mut c_char) -> c_int;
    fn jw_js_set_time_budget(engine: *mut JwJsEngine, time_ms: u64);
    fn jw_js_value_free(value: *mut JwJsValue);
    fn jw_js_string_free(string: *mut c_char);
}

struct HostTable {
    funcs: RefCell<Vec<HostFunction>>,
}

/// The SpiderMonkey implementation of `JsRuntime`.
pub struct SpiderMonkeyRuntime {
    engine: *mut JwJsEngine,
    host: Box<HostTable>,
}

impl SpiderMonkeyRuntime {
    pub fn new() -> Result<SpiderMonkeyRuntime, JsError> {
        let host = Box::new(HostTable {
            funcs: RefCell::new(Vec::new()),
        });
        let user = (&*host as *const HostTable) as *mut c_void;
        let mut error: *mut c_char = ptr::null_mut();
        let engine = unsafe { jw_js_new(host_callback, user, &mut error) };
        if engine.is_null() {
            return Err(unsafe { take_shim_error(error) });
        }
        Ok(SpiderMonkeyRuntime { engine, host })
    }

    /// Create a runtime with the typed route bridge installed so page script
    /// sees `jawnos.route(name, params)`.
    pub fn with_route_bridge<T: RouteTransport + Send + 'static>(
        transport: T,
    ) -> Result<SpiderMonkeyRuntime, JsError> {
        let mut runtime = SpiderMonkeyRuntime::new()?;
        runtime.install_route_bridge(transport)?;
        Ok(runtime)
    }

    /// Create a runtime wired to the Manager line bridge
    /// (`scripts/engine_route_bridge.pl`, from `JAWNOS_ROOT` or the cwd).
    pub fn with_default_route_bridge() -> Result<SpiderMonkeyRuntime, JsError> {
        SpiderMonkeyRuntime::with_route_bridge(LineRouteTransport::spawn_default()?)
    }

    /// Install the typed route bridge on an existing runtime.
    pub fn install_route_bridge<T: RouteTransport + Send + 'static>(
        &mut self,
        transport: T,
    ) -> Result<(), JsError> {
        RouteBridge::new(transport).install(self)
    }
}

impl Drop for SpiderMonkeyRuntime {
    fn drop(&mut self) {
        unsafe { jw_js_free(self.engine) };
    }
}

impl JsRuntime for SpiderMonkeyRuntime {
    fn name(&self) -> &str {
        "spidermonkey"
    }

    fn capabilities(&self) -> RuntimeCapabilities {
        RuntimeCapabilities::new("spidermonkey", "128")
            .with_feature("classic-scripts")
            .with_feature("host-functions")
            .with_feature("promises")
            .with_feature("objects")
    }

    fn eval(&mut self, source: &str) -> Result<JsValue, JsError> {
        let mut out = JwJsValue::empty();
        let mut error: *mut c_char = ptr::null_mut();
        let status = unsafe {
            jw_js_eval(
                self.engine,
                source.as_ptr() as *const c_char,
                source.len(),
                &mut out,
                &mut error,
            )
        };
        if status != 0 {
            return Err(unsafe { take_shim_error(error) });
        }
        let value = unsafe { value_from_raw(&out) };
        unsafe { jw_js_value_free(&mut out) };
        Ok(value)
    }

    fn define_host_function(&mut self, name: &str, func: HostFunction) -> Result<(), JsError> {
        let c_name = CString::new(name).map_err(|_| {
            JsError::new(format!("host function name contains a NUL byte: {name:?}"))
        })?;
        let id = {
            let mut funcs = self.host.funcs.borrow_mut();
            funcs.push(func);
            (funcs.len() - 1) as u64
        };
        let mut error: *mut c_char = ptr::null_mut();
        let status = unsafe { jw_js_define_function(self.engine, c_name.as_ptr(), id, &mut error) };
        if status != 0 {
            self.host.funcs.borrow_mut().pop();
            return Err(unsafe { take_shim_error(error) });
        }
        Ok(())
    }

    fn call_global(&mut self, name: &str, args: &[JsValue]) -> Result<JsValue, JsError> {
        let c_name = CString::new(name)
            .map_err(|_| JsError::new(format!("global function name contains a NUL byte: {name:?}")))?;
        let raw_args: Vec<JwJsValue> = args.iter().map(raw_input).collect();
        let mut out = JwJsValue::empty();
        let mut error: *mut c_char = ptr::null_mut();
        let status = unsafe {
            jw_js_call_global(
                self.engine,
                c_name.as_ptr(),
                raw_args.as_ptr(),
                raw_args.len(),
                &mut out,
                &mut error,
            )
        };
        if status != 0 {
            return Err(unsafe { take_shim_error(error) });
        }
        let value = unsafe { value_from_raw(&out) };
        unsafe { jw_js_value_free(&mut out) };
        Ok(value)
    }

    fn drain_jobs(&mut self) -> Result<(), JsError> {
        let mut error: *mut c_char = ptr::null_mut();
        let status = unsafe { jw_js_drain_jobs(self.engine, &mut error) };
        if status != 0 {
            return Err(unsafe { take_shim_error(error) });
        }
        Ok(())
    }

    fn set_watchdog(&mut self, budget: WatchdogBudget) -> Result<(), JsError> {
        let time_ms = budget.max_time_ms.unwrap_or(0);
        unsafe { jw_js_set_time_budget(self.engine, time_ms) };
        Ok(())
    }
}

unsafe fn take_shim_error(error: *mut c_char) -> JsError {
    if error.is_null() {
        return JsError::new("SpiderMonkey error");
    }
    let message = CStr::from_ptr(error).to_string_lossy().into_owned();
    jw_js_string_free(error);
    JsError::new(message)
}

unsafe fn value_from_raw(raw: &JwJsValue) -> JsValue {
    match raw.tag {
        0 => JsValue::Undefined,
        1 => JsValue::Null,
        2 => JsValue::Bool(raw.boolean != 0),
        3 => JsValue::Number(raw.number),
        4 => {
            let bytes = if raw.string.is_null() || raw.string_len == 0 {
                &[][..]
            } else {
                std::slice::from_raw_parts(raw.string as *const u8, raw.string_len)
            };
            JsValue::String(String::from_utf8_lossy(bytes).into_owned())
        }
        5 => JsValue::Object(JsObject(raw.object)),
        _ => JsValue::Undefined,
    }
}

fn raw_input(value: &JsValue) -> JwJsValue {
    let mut raw = JwJsValue::empty();
    match value {
        JsValue::Undefined => raw.tag = 0,
        JsValue::Null => raw.tag = 1,
        JsValue::Bool(flag) => {
            raw.tag = 2;
            raw.boolean = u32::from(*flag);
        }
        JsValue::Number(number) => {
            raw.tag = 3;
            raw.number = *number;
        }
        JsValue::String(text) => {
            raw.tag = 4;
            raw.string = text.as_ptr() as *mut c_char;
            raw.string_len = text.len();
        }
        JsValue::Object(object) => {
            raw.tag = 5;
            raw.object = object.0;
        }
    }
    raw
}

fn raw_output(value: JsValue) -> JwJsValue {
    let mut raw = JwJsValue::empty();
    match value {
        JsValue::Undefined => raw.tag = 0,
        JsValue::Null => raw.tag = 1,
        JsValue::Bool(flag) => {
            raw.tag = 2;
            raw.boolean = u32::from(flag);
        }
        JsValue::Number(number) => {
            raw.tag = 3;
            raw.number = number;
        }
        JsValue::String(text) => {
            raw.tag = 4;
            let bytes: Vec<u8> = text
                .as_bytes()
                .iter()
                .map(|&byte| if byte == 0 { b' ' } else { byte })
                .collect();
            match CString::new(bytes) {
                Ok(cstring) => {
                    raw.string_len = cstring.as_bytes().len();
                    raw.string = cstring.into_raw();
                }
                Err(_) => raw.tag = 0,
            }
        }
        JsValue::Object(object) => {
            raw.tag = 5;
            raw.object = object.0;
        }
    }
    raw
}

unsafe fn write_error_buf(buf: *mut c_char, len: usize, message: &str) {
    if buf.is_null() || len == 0 {
        return;
    }
    let bytes = message.as_bytes();
    let take = bytes.len().min(len - 1);
    if take > 0 {
        ptr::copy_nonoverlapping(bytes.as_ptr(), buf as *mut u8, take);
    }
    *buf.add(take) = 0;
}

extern "C" fn host_callback(
    user: *mut c_void,
    id: u64,
    args: *const JwJsValue,
    argc: usize,
    out: *mut JwJsValue,
    error_buf: *mut c_char,
    error_len: usize,
) {
    let result = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
        if user.is_null() || out.is_null() {
            return Err(JsError::new("host callback received a null pointer"));
        }
        let table = unsafe { &*(user as *const HostTable) };
        let raw_args: &[JwJsValue] = if argc == 0 || args.is_null() {
            &[]
        } else {
            unsafe { std::slice::from_raw_parts(args, argc) }
        };
        let values: Vec<JsValue> = raw_args
            .iter()
            .map(|raw| unsafe { value_from_raw(raw) })
            .collect();
        let mut funcs = table.funcs.borrow_mut();
        let index = usize::try_from(id).map_err(|_| JsError::new("host function id out of range"))?;
        let func = funcs
            .get_mut(index)
            .ok_or_else(|| JsError::new("host function id out of range"))?;
        func(&values)
    }));

    match result {
        Ok(Ok(value)) => unsafe {
            *out = raw_output(value);
        },
        Ok(Err(error)) => unsafe {
            write_error_buf(error_buf, error_len, &error.message);
        },
        Err(_) => unsafe {
            write_error_buf(error_buf, error_len, "host function panicked");
        },
    }
}

#[no_mangle]
pub extern "C" fn jw_rs_string_free(string: *mut c_char) {
    if !string.is_null() {
        unsafe { drop(CString::from_raw(string)) };
    }
}

#[cfg(test)]
mod tests {
    use std::sync::{Arc, Mutex};

    use super::SpiderMonkeyRuntime;
    use crate::runtime::{JsError, JsRuntime, JsValue};

    fn runtime() -> SpiderMonkeyRuntime {
        SpiderMonkeyRuntime::new().expect("SpiderMonkey runtime")
    }

    #[test]
    fn evaluates_primitives_and_reports_errors() {
        let mut runtime = runtime();
        assert_eq!(runtime.name(), "spidermonkey");
        assert_eq!(runtime.eval("1 + 2").unwrap(), JsValue::Number(3.0));
        assert_eq!(runtime.eval("'hi'").unwrap(), JsValue::String("hi".into()));
        assert_eq!(runtime.eval("true").unwrap(), JsValue::Bool(true));
        assert_eq!(runtime.eval("null").unwrap(), JsValue::Null);
        assert_eq!(runtime.eval("undefined").unwrap(), JsValue::Undefined);
        let error = runtime.eval("(").unwrap_err();
        assert!(!error.message.is_empty());
    }

    #[test]
    fn host_functions_round_trip_values_and_errors() {
        let mut runtime = runtime();
        let seen = Arc::new(Mutex::new(0usize));
        runtime
            .define_host_function(
                "add",
                Box::new(|args| {
                    let a = args.first().and_then(JsValue::as_f64).unwrap_or(0.0);
                    let b = args.get(1).and_then(JsValue::as_f64).unwrap_or(0.0);
                    Ok(JsValue::Number(a + b))
                }),
            )
            .unwrap();
        runtime
            .define_host_function(
                "greet",
                Box::new(|args| {
                    let name = args.first().and_then(JsValue::as_str).unwrap_or("?");
                    Ok(JsValue::String(format!("hi {name}")))
                }),
            )
            .unwrap();
        let captured = Arc::clone(&seen);
        runtime
            .define_host_function(
                "record",
                Box::new(move |_| {
                    *captured.lock().unwrap() += 1;
                    Ok(JsValue::Undefined)
                }),
            )
            .unwrap();
        runtime
            .define_host_function("fail", Box::new(|_| Err(JsError::new("boom"))))
            .unwrap();

        assert_eq!(runtime.eval("add(2, 3)").unwrap(), JsValue::Number(5.0));
        assert_eq!(
            runtime.eval("greet('jawn')").unwrap(),
            JsValue::String("hi jawn".into())
        );
        runtime.eval("record()").unwrap();
        assert_eq!(*seen.lock().unwrap(), 1);
        let error = runtime.eval("fail()").unwrap_err();
        assert!(error.message.contains("boom"), "{}", error.message);
    }

    #[test]
    fn globals_promises_and_objects_cross_the_seam() {
        let mut runtime = runtime();
        runtime
            .eval("function twice(x) { return x * 2; }")
            .unwrap();
        assert_eq!(
            runtime
                .call_global("twice", &[JsValue::Number(4.0)])
                .unwrap(),
            JsValue::Number(8.0)
        );

        runtime
            .eval("Promise.resolve().then(() => { globalThis.done = 7; })")
            .unwrap();
        runtime.drain_jobs().unwrap();
        assert_eq!(runtime.eval("done").unwrap(), JsValue::Number(7.0));

        runtime
            .define_host_function(
                "identity",
                Box::new(|args| Ok(args.first().cloned().unwrap_or(JsValue::Undefined))),
            )
            .unwrap();
        assert_eq!(
            runtime.eval("let o = {}; identity(o) === o").unwrap(),
            JsValue::Bool(true)
        );
    }

    #[test]
    fn page_scripts_run_through_the_spidermonkey_backend() {
        let page = crate::Page::parse("<script>globalThis.total = 40 + 2;</script>");
        let mut runtime = runtime();
        page.run_scripts(&mut runtime).unwrap();
        assert_eq!(runtime.eval("total").unwrap(), JsValue::Number(42.0));
    }

    #[test]
    fn capabilities_and_conformance_corpus_run_on_spidermonkey() {
        let mut runtime = runtime();
        let capabilities = runtime.capabilities();
        assert_eq!(capabilities.name, "spidermonkey");
        assert!(capabilities.has("promises"));
        let values = crate::runtime::run_conformance_scripts(&mut runtime).unwrap();
        assert_eq!(values.len(), crate::runtime::CONFORMANCE_SCRIPTS.len());
        assert_eq!(values[0], JsValue::Number(2.0));
    }
}
