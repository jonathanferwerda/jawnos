//! Service-worker guard for `jawn-web` (A5).
//!
//! Service workers are refused by default. A page's origin must be explicitly
//! allowed by the host (`allow_origin`) before `navigator.serviceWorker.register`
//! succeeds; every attempt, allowed or refused, is recorded with its reason.
//! A registration's script and scope must stay on the page's origin; the
//! scope may not reach above the script's directory unless the response sent
//! `Service-Worker-Allowed`. Host functions (`__jawn_sw_*`) expose the guard
//! through the `JsRuntime` seam and `SERVICE_WORKER_SHIM_JS` installs a small
//! promise-based `navigator.serviceWorker` over them. `run_lifecycle` fetches
//! the worker script through the page `Network`, runs its `install`/`activate`
//! handlers through the runtime seam and dispatches `fetch` events against
//! Cache Storage.

use std::collections::{BTreeMap, BTreeSet};
use std::fmt;
use std::sync::{Arc, Mutex, MutexGuard};

use crate::cache_storage::CacheStorage;
use crate::net::{resolve_url, Credentials, Network, RequestInit, RequestMode, HttpResponse};
use crate::runtime::{JsError, JsRuntime, JsValue};
use crate::storage::{parse_origin, url_path, CookieJar, Origin};

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum ServiceWorkerError {
    RefusedOrigin(String),
    InvalidUrl(String),
    CrossOrigin(String),
    InvalidScope(String),
    FetchFailed(String),
    Script(String),
}

impl fmt::Display for ServiceWorkerError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            ServiceWorkerError::RefusedOrigin(origin) => write!(
                f,
                "service worker registration refused for untrusted origin {origin}"
            ),
            ServiceWorkerError::InvalidUrl(url) => write!(f, "invalid service worker URL: {url}"),
            ServiceWorkerError::CrossOrigin(url) => write!(
                f,
                "service worker script must share the page origin: {url}"
            ),
            ServiceWorkerError::InvalidScope(scope) => {
                write!(f, "invalid service worker scope: {scope}")
            }
            ServiceWorkerError::FetchFailed(message) => {
                write!(f, "service worker script fetch failed: {message}")
            }
            ServiceWorkerError::Script(message) => {
                write!(f, "service worker script failed: {message}")
            }
        }
    }
}

impl std::error::Error for ServiceWorkerError {}

/// One active registration: its scope URL, script URL, origin and state.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct ServiceWorkerRegistration {
    pub scope: String,
    pub script_url: String,
    pub origin: String,
    pub active: bool,
    pub installed: bool,
    pub activated: bool,
}

/// The result of running a registered worker's install/activate lifecycle.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct ServiceWorkerRun {
    pub scope: String,
    pub script_url: String,
    pub installed: bool,
    pub activated: bool,
}

/// One registration attempt kept for the host log.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct ServiceWorkerAttempt {
    pub origin: String,
    pub scope: String,
    pub script_url: String,
    pub allowed: bool,
    pub reason: Option<String>,
}

#[derive(Debug, Default)]
struct ServiceWorkerState {
    allowed_origins: BTreeSet<String>,
    registrations: BTreeMap<String, ServiceWorkerRegistration>,
    attempts: Vec<ServiceWorkerAttempt>,
}

/// Per-page service-worker guard; clones share the same state so host functions
/// and the host shell see one registry.
#[derive(Clone, Debug, Default)]
pub struct ServiceWorkerGuard {
    inner: Arc<Mutex<ServiceWorkerState>>,
}

impl ServiceWorkerGuard {
    pub fn new() -> ServiceWorkerGuard {
        ServiceWorkerGuard::default()
    }

    fn lock(&self) -> MutexGuard<'_, ServiceWorkerState> {
        self.inner
            .lock()
            .unwrap_or_else(|poison| poison.into_inner())
    }

    /// Allow service-worker registration for an `http://` or `https://` origin.
    /// Accepts a bare origin or any URL on it; returns whether it parsed.
    pub fn allow_origin(&self, origin: &str) -> bool {
        let Some(origin) = web_origin(origin) else {
            return false;
        };
        self.lock().allowed_origins.insert(origin.as_string());
        true
    }

    /// Remove an origin from the allowlist; returns whether it was present.
    pub fn disallow_origin(&self, origin: &str) -> bool {
        let Some(origin) = web_origin(origin) else {
            return false;
        };
        self.lock().allowed_origins.remove(&origin.as_string())
    }

    pub fn is_origin_allowed(&self, origin: &str) -> bool {
        let Some(origin) = web_origin(origin).or_else(|| web_origin(origin.trim())) else {
            return false;
        };
        self.lock().allowed_origins.contains(&origin.as_string())
    }

    /// Register `script` for `page_url` (with an optional scope, defaulting to
    /// the script's directory). Refused origins and invalid scopes are recorded
    /// in `attempts` and return an error.
    pub fn register(
        &self,
        page_url: &str,
        script: &str,
        scope: Option<&str>,
    ) -> Result<ServiceWorkerRegistration, ServiceWorkerError> {
        self.register_with_allowed(page_url, script, scope, None)
    }

    /// Register with an optional `Service-Worker-Allowed` path from the worker
    /// script response; a wider scope is accepted only below that path.
    pub fn register_with_allowed(
        &self,
        page_url: &str,
        script: &str,
        scope: Option<&str>,
        allowed_header: Option<&str>,
    ) -> Result<ServiceWorkerRegistration, ServiceWorkerError> {
        let Some(page_origin) = web_origin(page_url) else {
            return Err(ServiceWorkerError::InvalidUrl(page_url.to_string()));
        };
        let page_origin_text = page_origin.as_string();
        let Some(script_url) = resolve_url(page_url, script) else {
            return Err(ServiceWorkerError::InvalidUrl(script.to_string()));
        };
        let Some(script_origin) = web_origin(&script_url) else {
            self.note_attempt(
                &page_origin_text,
                "",
                &script_url,
                false,
                Some(format!("invalid service worker script URL: {script_url}")),
            );
            return Err(ServiceWorkerError::InvalidUrl(script_url));
        };
        if script_origin.as_string() != page_origin_text {
            let error = ServiceWorkerError::CrossOrigin(script_url.clone());
            self.note_attempt(
                &page_origin_text,
                "",
                &script_url,
                false,
                Some(error.to_string()),
            );
            return Err(error);
        }
        let script_dir = directory_url(&page_origin, &script_url);
        let scope_url = match scope {
            Some(raw) if !raw.trim().is_empty() => {
                let Some(resolved) = resolve_url(page_url, raw) else {
                    let error = ServiceWorkerError::InvalidScope(raw.to_string());
                    self.note_attempt(
                        &page_origin_text,
                        "",
                        &script_url,
                        false,
                        Some(error.to_string()),
                    );
                    return Err(error);
                };
                let Some(scope_origin) = web_origin(&resolved) else {
                    let error = ServiceWorkerError::InvalidScope(resolved);
                    self.note_attempt(
                        &page_origin_text,
                        "",
                        &script_url,
                        false,
                        Some(error.to_string()),
                    );
                    return Err(error);
                };
                if scope_origin.as_string() != page_origin_text {
                    let error = ServiceWorkerError::InvalidScope(resolved);
                    self.note_attempt(
                        &page_origin_text,
                        "",
                        &script_url,
                        false,
                        Some(error.to_string()),
                    );
                    return Err(error);
                }
                let scope_path = url_path(&resolved);
                let script_dir_path = url_path(&script_dir);
                let allowed_path = allowed_header
                    .map(str::trim)
                    .filter(|value| !value.is_empty())
                    .and_then(|value| {
                        if value.starts_with('/') {
                            Some(value.to_string())
                        } else if let Some(resolved_allowed) = resolve_url(page_url, value) {
                            let allowed_origin = web_origin(&resolved_allowed)?;
                            if allowed_origin.as_string() != page_origin_text {
                                return None;
                            }
                            Some(url_path(&resolved_allowed))
                        } else {
                            None
                        }
                    });
                let within_script_dir = scope_path.starts_with(&script_dir_path);
                let within_allowed = allowed_path
                    .as_deref()
                    .map_or(false, |allowed| scope_path.starts_with(allowed));
                if !within_script_dir && !within_allowed {
                    let error = ServiceWorkerError::InvalidScope(resolved);
                    self.note_attempt(
                        &page_origin_text,
                        "",
                        &script_url,
                        false,
                        Some(error.to_string()),
                    );
                    return Err(error);
                }
                format!("{page_origin_text}{scope_path}")
            }
            _ => script_dir,
        };

        let mut state = self.lock();
        if !state.allowed_origins.contains(&page_origin_text) {
            let error = ServiceWorkerError::RefusedOrigin(page_origin_text.clone());
            state.attempts.push(ServiceWorkerAttempt {
                origin: page_origin_text,
                scope: scope_url,
                script_url,
                allowed: false,
                reason: Some(error.to_string()),
            });
            return Err(error);
        }
        let registration = ServiceWorkerRegistration {
            scope: scope_url.clone(),
            script_url: script_url.clone(),
            origin: page_origin_text.clone(),
            active: true,
            installed: false,
            activated: false,
        };
        state.registrations.insert(scope_url.clone(), registration.clone());
        state.attempts.push(ServiceWorkerAttempt {
            origin: page_origin_text,
            scope: scope_url,
            script_url,
            allowed: true,
            reason: None,
        });
        Ok(registration)
    }

    /// Look up a registration by scope (relative to `page_url`); with no scope,
    /// return the first registration for the page's origin.
    pub fn registration(
        &self,
        page_url: &str,
        scope: Option<&str>,
    ) -> Option<ServiceWorkerRegistration> {
        let page_origin = web_origin(page_url)?.as_string();
        let state = self.lock();
        if let Some(raw) = scope.filter(|value| !value.trim().is_empty()) {
            let resolved = resolve_url(page_url, raw)?;
            let scope_origin = web_origin(&resolved)?;
            if scope_origin.as_string() != page_origin {
                return None;
            }
            let key = format!("{page_origin}{}", url_path(&resolved));
            return state.registrations.get(&key).cloned();
        }
        state
            .registrations
            .values()
            .filter(|registration| registration.origin == page_origin)
            .min_by(|left, right| left.scope.cmp(&right.scope))
            .cloned()
    }

    /// All registrations for the page's origin, sorted by scope.
    pub fn registrations_for(&self, page_url: &str) -> Vec<ServiceWorkerRegistration> {
        let Some(page_origin) = web_origin(page_url).map(|origin| origin.as_string()) else {
            return Vec::new();
        };
        self.lock()
            .registrations
            .values()
            .filter(|registration| registration.origin == page_origin)
            .cloned()
            .collect()
    }

    /// All registrations across origins, sorted by scope.
    pub fn registrations(&self) -> Vec<ServiceWorkerRegistration> {
        self.lock().registrations.values().cloned().collect()
    }

    /// Remove a registration by scope (resolved relative to `page_url`).
    pub fn unregister(&self, page_url: &str, scope: Option<&str>) -> bool {
        let Some(page_origin) = web_origin(page_url).map(|origin| origin.as_string()) else {
            return false;
        };
        let key = match scope.filter(|value| !value.trim().is_empty()) {
            Some(raw) => {
                let Some(resolved) = resolve_url(page_url, raw) else {
                    return false;
                };
                let Some(scope_origin) = web_origin(&resolved) else {
                    return false;
                };
                if scope_origin.as_string() != page_origin {
                    return false;
                }
                format!("{page_origin}{}", url_path(&resolved))
            }
            None => {
                let mut state = self.lock();
                let key = state
                    .registrations
                    .values()
                    .filter(|registration| registration.origin == page_origin)
                    .min_by(|left, right| left.scope.cmp(&right.scope))
                    .map(|registration| registration.scope.clone());
                return key.is_some_and(|key| state.registrations.remove(&key).is_some());
            }
        };
        self.lock().registrations.remove(&key).is_some()
    }

    /// Every registration attempt, oldest first.
    pub fn attempts(&self) -> Vec<ServiceWorkerAttempt> {
        self.lock().attempts.clone()
    }

    pub fn clear_attempts(&self) {
        self.lock().attempts.clear();
    }

    /// Fetch the registered worker script, run its `install` and `activate`
    /// handlers through `runtime`, and mark the registration installed and
    /// activated. The script runs in `SERVICE_WORKER_WORKER_SHIM_JS`.
    pub fn run_lifecycle(
        &self,
        page_url: &str,
        script: &str,
        scope: Option<&str>,
        allowed_header: Option<&str>,
        network: &Network,
        cookies: &CookieJar,
        runtime: &mut dyn JsRuntime,
        now: u64,
    ) -> Result<ServiceWorkerRun, ServiceWorkerError> {
        let registration = self.register_with_allowed(page_url, script, scope, allowed_header)?;
        let mut init = RequestInit::default();
        init.credentials = Credentials::SameOrigin;
        init.mode = RequestMode::SameOrigin;
        let response = network
            .fetch(page_url, &registration.script_url, &init, cookies, now)
            .map_err(|error| {
                ServiceWorkerError::FetchFailed(format!("{}: {error}", registration.script_url))
            })?;
        if !(200..300).contains(&response.status) {
            return Err(ServiceWorkerError::FetchFailed(format!(
                "{} returned HTTP {}",
                registration.script_url, response.status
            )));
        }
        let script_text = String::from_utf8_lossy(&response.body).into_owned();
        runtime
            .eval(SERVICE_WORKER_WORKER_SHIM_JS)
            .map_err(|error| ServiceWorkerError::Script(error.message))?;
        runtime
            .eval(&script_text)
            .map_err(|error| ServiceWorkerError::Script(error.message))?;
        runtime
            .eval("__sw_fire('install')")
            .map_err(|error| ServiceWorkerError::Script(error.message))?;
        runtime
            .drain_jobs()
            .map_err(|error| ServiceWorkerError::Script(error.message))?;
        runtime
            .eval("__sw_fire('activate')")
            .map_err(|error| ServiceWorkerError::Script(error.message))?;
        runtime
            .drain_jobs()
            .map_err(|error| ServiceWorkerError::Script(error.message))?;
        {
            let mut state = self.lock();
            if let Some(existing) = state.registrations.get_mut(&registration.scope) {
                existing.installed = true;
                existing.activated = true;
                existing.active = true;
            }
        }
        Ok(ServiceWorkerRun {
            scope: registration.scope,
            script_url: registration.script_url,
            installed: true,
            activated: true,
        })
    }

    /// Dispatch a `fetch` event to the page's registered worker and answer
    /// from Cache Storage when a matching response is cached.
    pub fn dispatch_fetch(
        &self,
        page_url: &str,
        request_url: &str,
        cache: &CacheStorage,
        runtime: &mut dyn JsRuntime,
    ) -> Option<HttpResponse> {
        let _registration = self.registration(page_url, None)?;
        let script = format!("__sw_fetch_event({})", json_quote(request_url));
        let _ = runtime.eval(&script);
        let _ = runtime.drain_jobs();
        let origin = web_origin(page_url)?.as_string();
        for name in cache.keys(&origin) {
            if let Some(response) = cache.open(&origin, &name).match_response(request_url) {
                return Some(response);
            }
        }
        None
    }

    fn note_attempt(
        &self,
        origin: &str,
        scope: &str,
        script_url: &str,
        allowed: bool,
        reason: Option<String>,
    ) {
        self.lock().attempts.push(ServiceWorkerAttempt {
            origin: origin.to_string(),
            scope: scope.to_string(),
            script_url: script_url.to_string(),
            allowed,
            reason,
        });
    }

    /// Register the `__jawn_sw_*` host functions for `page_url` and evaluate
    /// `SERVICE_WORKER_SHIM_JS`.
    pub fn install_host_functions(
        &self,
        page_url: &str,
        runtime: &mut dyn JsRuntime,
    ) -> Result<(), JsError> {
        let guard = self.clone();
        let page = page_url.to_string();
        runtime.define_host_function(
            "__jawn_sw_register",
            crate::hardening::guard_host(Box::new(move |args| {
                let script = service_worker_string_arg(args.first(), "service worker script URL")?;
                let scope = args
                    .get(1)
                    .and_then(JsValue::as_str)
                    .map(|value| value.to_string());
                let registration = guard
                    .register(&page, &script, scope.as_deref())
                    .map_err(|error| JsError::new(error.to_string()))?;
                Ok(JsValue::String(registration_json(&registration)))
            })),
        )?;
        let guard = self.clone();
        let page = page_url.to_string();
        runtime.define_host_function(
            "__jawn_sw_get_registration",
            crate::hardening::guard_host(Box::new(move |args| {
                let scope = args.get(0).and_then(JsValue::as_str);
                Ok(match guard.registration(&page, scope) {
                    Some(registration) => JsValue::String(registration_json(&registration)),
                    None => JsValue::Null,
                })
            })),
        )?;
        let guard = self.clone();
        let page = page_url.to_string();
        runtime.define_host_function(
            "__jawn_sw_get_registrations",
            crate::hardening::guard_host(Box::new(move |_args| {
                let list = guard.registrations_for(&page);
                Ok(JsValue::String(registrations_json(&list)))
            })),
        )?;
        let guard = self.clone();
        let page = page_url.to_string();
        runtime.define_host_function(
            "__jawn_sw_unregister",
            crate::hardening::guard_host(Box::new(move |args| {
                let scope = args.get(0).and_then(JsValue::as_str);
                Ok(JsValue::Bool(guard.unregister(&page, scope)))
            })),
        )?;
        runtime.eval(SERVICE_WORKER_SHIM_JS)?;
        Ok(())
    }
}

/// JavaScript that installs the worker-side `self`/`addEventListener` surface
/// used by `run_lifecycle`.
pub const SERVICE_WORKER_WORKER_SHIM_JS: &str = r#"
(function () {
  if (!globalThis.self) { globalThis.self = globalThis; }
  globalThis.__sw_handlers = {};
  globalThis.__sw_lifecycle = [];
  globalThis.__sw_errors = [];
  globalThis.__sw_skip_waiting = false;
  globalThis.__sw_clients_claim = false;
  globalThis.__sw_response = null;
  var addEventListenerFn = function (type, fn) {
    var key = String(type);
    globalThis.__sw_handlers[key] = globalThis.__sw_handlers[key] || [];
    if (typeof fn === "function") {
      globalThis.__sw_handlers[key].push(fn);
    }
  };
  globalThis.addEventListener = addEventListenerFn;
  self.addEventListener = addEventListenerFn;
  globalThis.skipWaiting = function () {
    globalThis.__sw_skip_waiting = true;
    return Promise.resolve();
  };
  self.skipWaiting = globalThis.skipWaiting;
  globalThis.clients = {
    claim: function () {
      globalThis.__sw_clients_claim = true;
      return Promise.resolve();
    }
  };
  self.clients = globalThis.clients;
  globalThis.__sw_fire = function (type, event) {
    var key = String(type);
    var list = globalThis.__sw_handlers[key] || [];
    var target = event || {
      type: key,
      waitUntil: function (promise) { return promise; }
    };
    for (var i = 0; i < list.length; i++) {
      try {
        list[i].call(self, target);
      } catch (error) {
        globalThis.__sw_errors.push(String(error));
      }
    }
    globalThis.__sw_lifecycle.push(key);
  };
  globalThis.__sw_fetch_event = function (url) {
    var event = {
      type: "fetch",
      request: { url: String(url) },
      responded: null,
      respondWith: function (promise) {
        event.responded = promise;
        globalThis.__sw_response = promise;
      },
      waitUntil: function (promise) { return promise; }
    };
    globalThis.__sw_fire("fetch", event);
    return event.responded !== null;
  };
})();
"#;

/// JavaScript that installs `navigator.serviceWorker` over the `__jawn_sw_*`
/// host functions. Registration rejects unless the host allowed the origin.
pub const SERVICE_WORKER_SHIM_JS: &str = r#"
(function () {
  var readyPromise = null;
  var container = {
    register: function (scriptURL, options) {
      try {
        var scope = (options && options.scope !== undefined && options.scope !== null)
          ? String(options.scope)
          : null;
        return Promise.resolve(JSON.parse(String(__jawn_sw_register(String(scriptURL), scope))));
      } catch (error) {
        return Promise.reject(error && error.message ? error : new Error(String(error)));
      }
    },
    getRegistration: function (scope) {
      var value = __jawn_sw_get_registration(scope === undefined || scope === null ? null : String(scope));
      return Promise.resolve(value === null || value === undefined ? undefined : JSON.parse(String(value)));
    },
    getRegistrations: function () {
      return Promise.resolve(JSON.parse(String(__jawn_sw_get_registrations())));
    },
    unregister: function (scope) {
      try {
        var done = !!__jawn_sw_unregister(scope === undefined || scope === null ? null : String(scope));
        return Promise.resolve(done);
      } catch (error) {
        return Promise.reject(error && error.message ? error : new Error(String(error)));
      }
    }
  };
  Object.defineProperty(container, "controller", {
    get: function () { return null; },
    enumerable: true
  });
  Object.defineProperty(container, "ready", {
    get: function () {
      if (!readyPromise) {
        readyPromise = container.getRegistrations().then(function (list) {
          return list.length ? list[0] : undefined;
        });
      }
      return readyPromise;
    },
    enumerable: true
  });
  globalThis.navigator = globalThis.navigator || {};
  try {
    Object.defineProperty(globalThis.navigator, "serviceWorker", {
      value: container,
      enumerable: true,
      configurable: true
    });
  } catch (error) {
    globalThis.navigator.serviceWorker = container;
  }
})();
"#;

fn web_origin(url: &str) -> Option<Origin> {
    let origin = parse_origin(url)?;
    match origin.scheme.as_str() {
        "http" | "https" => Some(origin),
        _ => None,
    }
}

fn directory_url(origin: &Origin, url: &str) -> String {
    let path = url_path(url);
    let directory = match path.rfind('/') {
        Some(0) | None => "/",
        Some(index) => &path[..=index],
    };
    format!("{}{directory}", origin.as_string())
}

fn service_worker_string_arg(value: Option<&JsValue>, what: &str) -> Result<String, JsError> {
    value
        .and_then(JsValue::as_str)
        .map(|text| text.to_string())
        .ok_or_else(|| JsError::new(format!("{what} must be a string")))
}

fn json_quote(value: &str) -> String {
    let mut out = String::from("\"");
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
    out
}

fn registration_json(registration: &ServiceWorkerRegistration) -> String {
    format!(
        "{{\"scope\":{},\"scriptURL\":{},\"active\":{},\"installed\":{},\"activated\":{}}}",
        json_quote(&registration.scope),
        json_quote(&registration.script_url),
        if registration.active { "true" } else { "false" },
        if registration.installed { "true" } else { "false" },
        if registration.activated { "true" } else { "false" }
    )
}

fn registrations_json(registrations: &[ServiceWorkerRegistration]) -> String {
    let items: Vec<String> = registrations.iter().map(registration_json).collect();
    format!("[{}]", items.join(","))
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::runtime::test_support::RecordingRuntime;
    use crate::Page;

    #[test]
    fn service_worker_guard_refuses_untrusted_origin_and_records_attempt() {
        let guard = ServiceWorkerGuard::new();
        let error = guard
            .register("https://app.test/page", "/sw.js", None)
            .unwrap_err();
        assert!(matches!(error, ServiceWorkerError::RefusedOrigin(_)), "{error}");
        assert_eq!(guard.attempts().len(), 1);
        assert!(!guard.attempts()[0].allowed);
        assert!(guard.attempts()[0].reason.is_some());

        assert!(guard.allow_origin("https://app.test/any/page"));
        assert!(guard.is_origin_allowed("https://app.test"));
        assert!(!guard.allow_origin("file:///tmp/x"));
        let registration = guard
            .register("https://app.test/page", "/sw.js", None)
            .unwrap();
        assert_eq!(registration.scope, "https://app.test/");
        assert_eq!(registration.script_url, "https://app.test/sw.js");
        assert_eq!(registration.origin, "https://app.test");
        assert!(registration.active);
        assert_eq!(guard.attempts().len(), 2);
        assert!(guard.attempts()[1].allowed);
        assert_eq!(guard.registrations().len(), 1);
        assert_eq!(
            guard.registration("https://app.test/other", None),
            Some(registration)
        );
        assert!(guard.disallow_origin("https://app.test"));
        assert!(guard
            .register("https://app.test/page", "/sw.js", None)
            .is_err());
    }

    #[test]
    fn service_worker_guard_enforces_same_origin_and_scope_below() {
        let guard = ServiceWorkerGuard::new();
        assert!(guard.allow_origin("https://app.test"));
        assert!(matches!(
            guard.register("https://app.test/page", "https://other.test/sw.js", None),
            Err(ServiceWorkerError::CrossOrigin(_))
        ));
        let script = guard
            .register("https://app.test/page", "/static/sw.js", None)
            .unwrap();
        assert_eq!(script.scope, "https://app.test/static/");
        let explicit = guard
            .register(
                "https://app.test/page",
                "/static/sw.js",
                Some("/static/app/"),
            )
            .unwrap();
        assert_eq!(explicit.scope, "https://app.test/static/app/");
        assert!(matches!(
            guard.register("https://app.test/page", "/static/sw.js", Some("/")),
            Err(ServiceWorkerError::InvalidScope(_))
        ));
        assert!(matches!(
            guard.register(
                "https://app.test/page",
                "/sw.js",
                Some("https://other.test/scope/")
            ),
            Err(ServiceWorkerError::InvalidScope(_))
        ));
        assert_eq!(guard.registrations_for("https://app.test/x").len(), 2);
        assert!(guard.registration("https://app.test/x", Some("/static/app/")).is_some());
        assert!(guard.unregister("https://app.test/x", Some("/static/app/")));
        assert!(guard.registration("https://app.test/x", Some("/static/app/")).is_none());
        assert!(guard.unregister("https://app.test/x", None));
        assert!(guard.registrations().is_empty());
    }

    #[test]
    fn service_worker_host_functions_cross_the_runtime_seam() {
        let guard = ServiceWorkerGuard::new();
        let mut runtime = RecordingRuntime::new();
        guard
            .install_host_functions("https://app.test/page", &mut runtime)
            .unwrap();
        assert!(runtime.evals.iter().any(|script| {
            script.contains("navigator") && script.contains("serviceWorker")
        }));
        let error = runtime
            .call_global("__jawn_sw_register", &["/sw.js".into(), JsValue::Null])
            .unwrap_err();
        assert!(error.message.contains("refused"), "{}", error.message);
        assert!(guard.allow_origin("https://app.test"));
        let created = runtime
            .call_global("__jawn_sw_register", &["/sw.js".into(), JsValue::Null])
            .unwrap();
        let text = created.as_str().unwrap().to_string();
        assert!(text.contains("\"scope\":\"https://app.test/\""), "{text}");
        assert_eq!(
            runtime
                .call_global("__jawn_sw_get_registration", &[JsValue::Null])
                .unwrap(),
            JsValue::String(text)
        );
        let list = runtime
            .call_global("__jawn_sw_get_registrations", &[])
            .unwrap();
        assert!(list.as_str().unwrap().starts_with('['));
        assert_eq!(
            runtime
                .call_global("__jawn_sw_unregister", &[JsValue::Null])
                .unwrap(),
            JsValue::Bool(true)
        );
        assert!(guard.registrations().is_empty());
    }

    #[test]
    fn run_scripts_for_url_installs_the_service_worker_guard() {
        let page = Page::parse("<script>var ok = !!navigator.serviceWorker;</script>");
        page.service_workers.allow_origin("https://app.test");
        let mut runtime = RecordingRuntime::new();
        page.run_scripts_for_url("https://app.test/page", &mut runtime)
            .unwrap();
        assert!(runtime.evals.iter().any(|script| {
            script.contains("navigator") && script.contains("serviceWorker")
        }));
    }

    #[test]
    fn service_worker_allowed_header_lifecycle_and_cache_fetch() {
        let guard = ServiceWorkerGuard::new();
        guard.allow_origin("https://app.test");
        assert!(guard
            .register("https://app.test/page", "/static/sw.js", Some("/"))
            .is_err());
        let widened = guard
            .register_with_allowed(
                "https://app.test/page",
                "/static/sw.js",
                Some("/"),
                Some("/"),
            )
            .unwrap();
        assert_eq!(widened.scope, "https://app.test/");

        let script = "self.addEventListener('install', function(){}); self.addEventListener('activate', function(){});";
        let body = HttpResponse {
            status: 200,
            status_text: "OK".to_string(),
            headers: crate::net::HeaderMap::new(),
            body: script.as_bytes().to_vec(),
            url: "https://app.test/sw.js".to_string(),
            from_cache: false,
        };
        let transport = crate::net::ScriptedTransport::new(vec![Ok(body)]);
        let requests = transport.requests();
        let network = Network::with_transport(transport);
        let cookies = CookieJar::new();
        let mut runtime = RecordingRuntime::new();
        let run = guard
            .run_lifecycle(
                "https://app.test/page",
                "/sw.js",
                Some("/"),
                Some("/"),
                &network,
                &cookies,
                &mut runtime,
                100,
            )
            .unwrap();
        assert!(run.installed && run.activated);
        assert_eq!(run.scope, "https://app.test/");
        assert_eq!(requests.lock().unwrap()[0].url, "https://app.test/sw.js");
        assert!(runtime.evals.iter().any(|eval| eval == script));
        assert!(runtime.evals.iter().any(|eval| eval.contains("__sw_fire('install')")));
        assert!(runtime.evals.iter().any(|eval| eval.contains("__sw_fire('activate')")));
        let registration = guard.registration("https://app.test/page", None).unwrap();
        assert!(registration.installed && registration.activated);

        let cache = CacheStorage::new();
        let origin = "https://app.test";
        let cached = HttpResponse {
            status: 200,
            status_text: "OK".to_string(),
            headers: crate::net::HeaderMap::new(),
            body: b"cached".to_vec(),
            url: "https://app.test/api".to_string(),
            from_cache: false,
        };
        cache
            .open(origin, "v1")
            .put("https://app.test/api", &cached)
            .unwrap();
        let response = guard
            .dispatch_fetch(
                "https://app.test/page",
                "https://app.test/api",
                &cache,
                &mut runtime,
            )
            .unwrap();
        assert_eq!(response.text(), "cached");
        assert!(runtime
            .evals
            .iter()
            .any(|eval| eval.contains("__sw_fetch_event")));

        let missing = crate::net::ScriptedTransport::new(vec![Ok(HttpResponse {
            status: 404,
            status_text: "Not Found".to_string(),
            headers: crate::net::HeaderMap::new(),
            body: Vec::new(),
            url: "https://app.test/missing.js".to_string(),
            from_cache: false,
        })]);
        let error = guard
            .run_lifecycle(
                "https://app.test/page",
                "/missing.js",
                None,
                None,
                &Network::with_transport(missing),
                &cookies,
                &mut runtime,
                100,
            )
            .unwrap_err();
        assert!(matches!(error, ServiceWorkerError::FetchFailed(_)));
    }
}
