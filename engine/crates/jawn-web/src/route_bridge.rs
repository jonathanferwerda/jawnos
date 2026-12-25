//! The typed route bridge for `jawn-web`.
//!
//! Page script calls a Manager route through one host function:
//!     jawnos_route('email.count', 'folder', 'inbox')
//! The route name is the declared `app.do` action from `routes.rs`; the
//! catalogue supplies the route's method, path, kind and declared/required
//! parameters, so unknown routes, unknown parameters and missing required
//! values are refused before a transport is asked to call anything.
//!
//! `RouteTransport` is the seam to the Manager: `LineRouteTransport` speaks the
//! line protocol in `scripts/engine_route_bridge.pl` (one JSON request in,
//! `ok<TAB>json` or `error<TAB>message` out). A future HTTP or Rust transport
//! implements the same trait, and a route moved into Rust keeps the same JS
//! call.
//!
//! # Trust boundary
//!
//! `jawnos_route` is a privileged house surface: the catalogue validates a
//! call's *shape* (known route, declared parameters, required values) but not
//! whether the caller is trusted. It must only be installed on runtimes that
//! drive the Manager's own first-party house-UI / protocol screens. Arbitrary
//! remote web content goes through `Page::run_scripts_for_url`, which installs
//! storage, cookie, fetch and XHR host functions but intentionally does **not**
//! install this bridge. Installing `jawnos_route` for untrusted page script
//! would let that script invoke any of the 196 Manager routes, including
//! writes, with the engine process's privileges.

use std::io::{BufRead, BufReader, Write};
use std::process::{Child, ChildStdin, ChildStdout, Command, Stdio};

use crate::routes::{self, RouteKind, RouteSpec};
use crate::runtime::{JsError, JsRuntime, JsValue};

/// The JS global function name the bridge installs.
pub const ROUTE_HOST_FUNCTION: &str = "jawnos_route";

/// JavaScript that exposes `jawnos.route(name, params)` over the
/// `jawnos_route` host function; params become name/value pairs and the JSON
/// answer is parsed for page script.
pub const ROUTE_SHIM_JS: &str = r#"
(function () {
  function text(value) {
    if (value === null || value === undefined) return '';
    if (typeof value === 'object') return JSON.stringify(value);
    return String(value);
  }
  function route(name, params) {
    var args = [String(name)];
    if (params !== null && typeof params === 'object') {
      Object.keys(params).forEach(function (key) {
        args.push(String(key), text(params[key]));
      });
    }
    var body = jawnos_route.apply(null, args);
    if (body === null || body === undefined || body === '') return null;
    return JSON.parse(String(body));
  }
  if (!globalThis.jawnos || typeof globalThis.jawnos !== 'object') {
    globalThis.jawnos = {};
  }
  globalThis.jawnos.route = route;
})();
"#;

/// One validated route call ready for a transport.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct RouteCall {
    pub spec: &'static RouteSpec,
    pub params: Vec<(String, String)>,
}

impl RouteCall {
    pub fn name(&self) -> &'static str {
        self.spec.name
    }

    pub fn param(&self, name: &str) -> Option<&str> {
        self.params
            .iter()
            .find(|(key, _)| key == name)
            .map(|(_, value)| value.as_str())
    }

    pub fn is_write(&self) -> bool {
        self.spec.kind == RouteKind::Write
    }
}

/// The host seam a route call crosses.
pub trait RouteTransport {
    fn call(&mut self, call: &RouteCall) -> Result<String, JsError>;
}

/// Validate a route name and parameter pairs against the typed catalogue.
pub fn build_call(name: &str, params: &[(String, String)]) -> Result<RouteCall, JsError> {
    let spec = routes::find(name).ok_or_else(|| JsError::new(format!("unknown route: {name}")))?;
    let mut seen: Vec<&str> = Vec::with_capacity(params.len());
    for (key, _) in params {
        if !spec.params.contains(&key.as_str()) {
            let known = if spec.params.is_empty() {
                "takes no parameters".to_string()
            } else {
                format!("takes {}", spec.params.join(", "))
            };
            return Err(JsError::new(format!(
                "route {name} does not take parameter \"{key}\" ({known})"
            )));
        }
        if seen.contains(&key.as_str()) {
            return Err(JsError::new(format!(
                "route {name} parameter \"{key}\" appears more than once"
            )));
        }
        seen.push(key.as_str());
    }
    for required in spec.required {
        let present = params
            .iter()
            .any(|(key, value)| key == required && !value.is_empty());
        if !present {
            return Err(JsError::new(format!(
                "route {name} needs the \"{required}\" parameter"
            )));
        }
    }
    Ok(RouteCall {
        spec,
        params: params.to_vec(),
    })
}

/// A route bridge over one transport.
pub struct RouteBridge<T: RouteTransport> {
    transport: T,
}

impl<T: RouteTransport> RouteBridge<T> {
    pub fn new(transport: T) -> RouteBridge<T> {
        RouteBridge { transport }
    }

    pub fn transport(&self) -> &T {
        &self.transport
    }

    pub fn transport_mut(&mut self) -> &mut T {
        &mut self.transport
    }

    /// Validate a route call and hand it to the transport.
    pub fn call(&mut self, name: &str, params: &[(String, String)]) -> Result<String, JsError> {
        let call = build_call(name, params)?;
        self.transport.call(&call)
    }

    /// Handle the JS host-function arguments and return the route's JSON body.
    pub fn handle_js(&mut self, args: &[JsValue]) -> Result<JsValue, JsError> {
        let (name, params) = parse_js_args(args)?;
        let body = self.call(&name, &params)?;
        Ok(JsValue::String(body))
    }
}

impl<T: RouteTransport + Send + 'static> RouteBridge<T> {
    /// Register `jawnos_route` on the runtime seam and evaluate `ROUTE_SHIM_JS`
    /// so page script sees `jawnos.route(name, params)`.
    ///
    /// Security: this is a privileged house surface. Only install it for
    /// trusted first-party house-UI / native route-page hosts
    /// (`Page::install_route_bridge` / `Page::run_scripts_with_routes`). Do not
    /// install it on a runtime that evaluates arbitrary remote web content;
    /// `Page::run_scripts_for_url` deliberately omits it. See the module-level
    /// trust boundary.
    pub fn install(mut self, runtime: &mut dyn JsRuntime) -> Result<(), JsError> {
        let main_thread = std::thread::current().id();
        runtime.define_host_function(
            ROUTE_HOST_FUNCTION,
            Box::new(move |args| {
                if std::thread::current().id() != main_thread {
                    return Err(JsError::with_name(
                        "SecurityError",
                        "jawnos_route is main-thread-only; refused off the page thread",
                    ));
                }
                self.handle_js(args)
            }),
        )?;
        runtime.eval(ROUTE_SHIM_JS)?;
        runtime.drain_jobs()
    }
}

fn parse_js_args(args: &[JsValue]) -> Result<(String, Vec<(String, String)>), JsError> {
    let name = match args.first() {
        Some(JsValue::String(name)) => name.clone(),
        Some(_) => return Err(JsError::new("jawnos_route route name must be a string")),
        None => return Err(JsError::new("jawnos_route needs a route name")),
    };
    let rest = &args[1..];
    if rest.len() % 2 != 0 {
        return Err(JsError::new(
            "jawnos_route parameters must be name/value pairs",
        ));
    }
    let mut params = Vec::with_capacity(rest.len() / 2);
    let mut index = 0;
    while index < rest.len() {
        let key = match &rest[index] {
            JsValue::String(key) => key.clone(),
            _ => {
                return Err(JsError::new(
                    "jawnos_route parameter names must be strings",
                ))
            }
        };
        let value = match &rest[index + 1] {
            JsValue::String(value) => value.clone(),
            JsValue::Number(number) => number.to_string(),
            JsValue::Bool(flag) => flag.to_string(),
            JsValue::Null | JsValue::Undefined => String::new(),
            JsValue::Object(_) => {
                return Err(JsError::new(format!(
                    "jawnos_route parameter \"{key}\" must be text"
                )))
            }
        };
        params.push((key, value));
        index += 2;
    }
    Ok((name, params))
}

/// A transport that speaks `scripts/engine_route_bridge.pl`'s line protocol.
pub struct LineRouteTransport {
    child: Child,
    stdin: ChildStdin,
    stdout: BufReader<ChildStdout>,
}

impl LineRouteTransport {
    pub fn spawn(program: &str, args: &[&str]) -> Result<LineRouteTransport, JsError> {
        let mut child = Command::new(program)
            .args(args)
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::null())
            .spawn()
            .map_err(|error| JsError::new(format!("cannot start route bridge {program}: {error}")))?;
        let stdin = child
            .stdin
            .take()
            .ok_or_else(|| JsError::new("route bridge has no stdin"))?;
        let stdout = child
            .stdout
            .take()
            .ok_or_else(|| JsError::new("route bridge has no stdout"))?;
        Ok(LineRouteTransport {
            child,
            stdin,
            stdout: BufReader::new(stdout),
        })
    }

    pub fn spawn_default() -> Result<LineRouteTransport, JsError> {
        let root = std::env::var("JAWNOS_ROOT").unwrap_or_else(|_| ".".to_string());
        let script = format!("{root}/scripts/engine_route_bridge.pl");
        LineRouteTransport::spawn("perl", &[script.as_str()])
    }
}

impl RouteTransport for LineRouteTransport {
    fn call(&mut self, call: &RouteCall) -> Result<String, JsError> {
        let request = encode_request(call);
        writeln!(self.stdin, "{request}")
            .and_then(|_| self.stdin.flush())
            .map_err(|error| JsError::new(format!("route bridge write failed: {error}")))?;
        let mut line = String::new();
        let read = self
            .stdout
            .read_line(&mut line)
            .map_err(|error| JsError::new(format!("route bridge read failed: {error}")))?;
        if read == 0 {
            return Err(JsError::new("route bridge exited without a reply"));
        }
        let reply = line.trim_end_matches(|ch| ch == '\n' || ch == '\r');
        if reply == "ok" {
            return Ok(String::new());
        }
        if let Some(body) = reply.strip_prefix("ok\t") {
            return Ok(body.to_string());
        }
        if let Some(message) = reply.strip_prefix("error\t") {
            return Err(JsError::new(message));
        }
        Err(JsError::new(format!(
            "unexpected route bridge reply: {reply}"
        )))
    }
}

impl Drop for LineRouteTransport {
    fn drop(&mut self) {
        let _ = self.child.kill();
        let _ = self.child.wait();
    }
}

fn encode_request(call: &RouteCall) -> String {
    let mut out = String::from("{\"name\":");
    push_json_string(&mut out, call.spec.name);
    out.push_str(",\"params\":{");
    for (index, (key, value)) in call.params.iter().enumerate() {
        if index > 0 {
            out.push(',');
        }
        push_json_string(&mut out, key);
        out.push(':');
        push_json_string(&mut out, value);
    }
    out.push_str("}}");
    out
}

fn push_json_string(out: &mut String, value: &str) {
    out.push('"');
    for ch in value.chars() {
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
}

#[cfg(test)]
mod tests {
    use std::cell::RefCell;

    use super::{
        build_call, LineRouteTransport, RouteBridge, RouteTransport, ROUTE_HOST_FUNCTION,
        ROUTE_SHIM_JS,
    };
    use crate::routes::{self, RouteKind};
    use crate::runtime::{HostFunction, JsError, JsRuntime, JsValue};

    struct Recording {
        calls: RefCell<Vec<super::RouteCall>>,
    }

    impl RouteTransport for Recording {
        fn call(&mut self, call: &super::RouteCall) -> Result<String, JsError> {
            self.calls.borrow_mut().push(call.clone());
            Ok(format!("{{\"route\":\"{}\"}}", call.name()))
        }
    }

    struct MockRuntime {
        host: Option<HostFunction>,
        host_name: Option<String>,
        evals: Vec<String>,
    }

    impl MockRuntime {
        fn new() -> MockRuntime {
            MockRuntime {
                host: None,
                host_name: None,
                evals: Vec::new(),
            }
        }
    }

    impl JsRuntime for MockRuntime {
        fn name(&self) -> &str {
            "mock"
        }

        fn eval(&mut self, source: &str) -> Result<JsValue, JsError> {
            self.evals.push(source.to_string());
            Ok(JsValue::Undefined)
        }

        fn define_host_function(
            &mut self,
            name: &str,
            func: HostFunction,
        ) -> Result<(), JsError> {
            self.host_name = Some(name.to_string());
            self.host = Some(func);
            Ok(())
        }

        fn call_global(&mut self, _name: &str, _args: &[JsValue]) -> Result<JsValue, JsError> {
            Err(JsError::new("mock runtime cannot call"))
        }
    }

    #[test]
    fn catalog_carries_the_clock_email_and_market_routes() {
        let clock = routes::find("clock.timers").expect("clock.timers in the catalogue");
        assert_eq!(clock.method, "get");
        assert_eq!(clock.path, "/manager/clock/state");
        assert_eq!(clock.kind, RouteKind::Read);
        assert!(clock.params.is_empty());

        let email = routes::find("email.count").expect("email.count in the catalogue");
        assert_eq!(email.path, "/manager/mail/email/list");
        assert_eq!(email.params, &["folder"]);

        let market = routes::find("market.add_item").expect("market.add_item in the catalogue");
        assert_eq!(market.kind, RouteKind::Write);
        assert_eq!(market.required, &["text"]);
        assert!(market.confirm.is_some());

        assert!(routes::len() >= 190, "catalogue holds the app-action routes");
        assert!(routes::find_by_path("GET", "/manager/clock/state").is_some());
        assert!(routes::find("no.such_route").is_none());
    }

    #[test]
    fn validation_refuses_unknown_routes_parameters_and_missing_required() {
        assert!(build_call("no.such_route", &[]).is_err());

        let unknown = build_call("clock.timers", &[("x".into(), "1".into())]).unwrap_err();
        assert!(unknown.message.contains("does not take parameter"));
        assert!(unknown.message.contains("takes no parameters"));

        let missing = build_call("market.add_item", &[]).unwrap_err();
        assert!(missing.message.contains("needs the \"text\""));

        let empty = build_call("market.add_item", &[("text".into(), String::new())]).unwrap_err();
        assert!(empty.message.contains("needs the \"text\""));

        let duplicate = build_call(
            "email.count",
            &[("folder".into(), "inbox".into()), ("folder".into(), "sent".into())],
        )
        .unwrap_err();
        assert!(duplicate.message.contains("more than once"));

        let ok = build_call("market.add_item", &[("text".into(), "milk".into())]).unwrap();
        assert_eq!(ok.name(), "market.add_item");
        assert_eq!(ok.param("text"), Some("milk"));
        assert!(ok.is_write());
    }

    #[test]
    fn bridge_calls_the_transport_with_validated_params() {
        let mut bridge = RouteBridge::new(Recording {
            calls: RefCell::new(Vec::new()),
        });
        let body = bridge
            .call("email.count", &[("folder".into(), "inbox".into())])
            .unwrap();
        assert_eq!(body, "{\"route\":\"email.count\"}");
        let calls = bridge.transport().calls.borrow();
        assert_eq!(calls.len(), 1);
        assert_eq!(calls[0].name(), "email.count");
        assert_eq!(calls[0].param("folder"), Some("inbox"));
        assert_eq!(calls[0].spec.path, "/manager/mail/email/list");
    }

    #[test]
    fn installing_registers_the_host_function_on_the_runtime() {
        let mut runtime = MockRuntime::new();
        RouteBridge::new(Recording {
            calls: RefCell::new(Vec::new()),
        })
        .install(&mut runtime)
        .unwrap();
        assert_eq!(runtime.host_name.as_deref(), Some(ROUTE_HOST_FUNCTION));
        assert_eq!(runtime.evals, vec![ROUTE_SHIM_JS.to_string()]);
        let mut host = runtime.host.take().expect("host function installed");
        let result = host(&[
            JsValue::String("clock.timers".into()),
        ])
        .unwrap();
        assert_eq!(result, JsValue::String("{\"route\":\"clock.timers\"}".into()));

        let pairs = host(&[
            JsValue::String("email.count".into()),
            JsValue::String("folder".into()),
            JsValue::String("inbox".into()),
        ])
        .unwrap();
        assert_eq!(pairs, JsValue::String("{\"route\":\"email.count\"}".into()));

        let odd = host(&[
            JsValue::String("email.count".into()),
            JsValue::String("folder".into()),
        ])
        .unwrap_err();
        assert!(odd.message.contains("name/value pairs"));
    }

    #[test]
    fn route_bridge_refuses_a_call_from_a_worker_thread() {
        let mut runtime = MockRuntime::new();
        RouteBridge::new(Recording {
            calls: RefCell::new(Vec::new()),
        })
        .install(&mut runtime)
        .unwrap();
        let mut host = runtime.host.take().expect("host function installed");
        let error = std::thread::spawn(move || {
            host(&[JsValue::String("clock.timers".into())])
        })
        .join()
        .unwrap()
        .unwrap_err();
        assert!(error.is_named("SecurityError"), "{}", error.message);
        assert!(error.message.contains("main-thread-only"));
    }

    #[cfg(unix)]
    #[test]
    fn line_transport_speaks_ok_and_error_replies() {
        let script = "while IFS= read -r line; do case \"$line\" in *clock.timers*) printf 'ok\\t{\"route\":\"clock.timers\"}\\n';; *) printf 'error\\tbad route\\n';; esac; done";
        let mut transport = LineRouteTransport::spawn("/bin/sh", &["-c", script]).unwrap();
        let clock = build_call("clock.timers", &[]).unwrap();
        assert_eq!(
            transport.call(&clock).unwrap(),
            "{\"route\":\"clock.timers\"}"
        );
        let email = build_call("email.count", &[("folder".into(), "inbox".into())]).unwrap();
        let error = transport.call(&email).unwrap_err();
        assert!(error.message.contains("bad route"));
    }

    #[cfg(feature = "jawnjs")]
    #[test]
    fn jawnjs_calls_the_typed_route_host_function() {
        use crate::JawnJsRuntime;

        let mut runtime = JawnJsRuntime::new().expect("jawnjs runtime");
        RouteBridge::new(Recording {
            calls: RefCell::new(Vec::new()),
        })
        .install(&mut runtime)
        .unwrap();
        let result = runtime
            .eval("jawnos.route('email.count', { folder: 'inbox' }).route")
            .unwrap();
        assert_eq!(result, JsValue::String("email.count".into()));
        let raw = runtime
            .eval("JSON.parse(jawnos_route('clock.timers')).route")
            .unwrap();
        assert_eq!(raw, JsValue::String("clock.timers".into()));
        let error = runtime.eval("jawnos.route('no.such_route')").unwrap_err();
        assert!(error.message.contains("unknown route"), "{}", error.message);
    }

    #[cfg(feature = "jawnjs")]
    #[test]
    fn jawnjs_route_bridge_constructor_wires_the_route_bridge() {
        use crate::JawnJsRuntime;

        let mut runtime = JawnJsRuntime::new().expect("jawnjs runtime");
        RouteBridge::new(Recording {
            calls: RefCell::new(Vec::new()),
        })
        .install(&mut runtime)
        .expect("route bridge on jawnjs");
        let result = runtime.eval("jawnos.route('clock.timers').route").unwrap();
        assert_eq!(result, JsValue::String("clock.timers".into()));
    }
}
