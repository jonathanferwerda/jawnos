//! `XMLHttpRequest` for `jawn-web` (A5 fetch/XHR).
//!
//! `XmlHttpRequest` is the request state machine (Unsent/Opened/
//! HeadersReceived/Loading/Done) over `Network::fetch`; `XhrHub` keeps the
//! per-page instances used by `__jawn_xhr_*` host functions and `XHR_SHIM_JS`
//! installs `globalThis.XMLHttpRequest` over them. The fetch path is
//! synchronous today, so `send` completes in one turn and the shim fires
//! `readystatechange`/`load`/`error` immediately; incremental loading and
//! async scheduling come with the async host loop.

use std::collections::BTreeMap;
use std::sync::{Arc, Mutex, MutexGuard};
use std::time::{SystemTime, UNIX_EPOCH};

use crate::net::{HeaderMap, HttpResponse, NetError, Network, RequestInit};
use crate::runtime::{JsError, JsRuntime, JsValue};
use crate::storage::CookieJar;

/// JavaScript that installs a synchronous `XMLHttpRequest` over the
/// `__jawn_xhr_*` host functions.
pub const XHR_SHIM_JS: &str = r#"
(function () {
  function XMLHttpRequest() {
    this._id = __jawn_xhr_create();
    this.readyState = 0;
    this.status = 0;
    this.statusText = "";
    this.responseText = "";
    this.response = "";
    this.responseURL = "";
    this.onreadystatechange = null;
    this.onload = null;
    this.onerror = null;
    this.onabort = null;
    this._listeners = {};
  }
  XMLHttpRequest.UNSENT = 0;
  XMLHttpRequest.OPENED = 1;
  XMLHttpRequest.HEADERS_RECEIVED = 2;
  XMLHttpRequest.LOADING = 3;
  XMLHttpRequest.DONE = 4;
  XMLHttpRequest.prototype.open = function (method, url) {
    this._method = String(method || "GET").toUpperCase();
    this._url = String(url);
    __jawn_xhr_open(this._id, this._method, this._url);
    this.readyState = 1;
    this._fire("readystatechange");
  };
  XMLHttpRequest.prototype.setRequestHeader = function (name, value) {
    __jawn_xhr_set_header(this._id, String(name), String(value));
  };
  XMLHttpRequest.prototype.send = function (body) {
    var payload = (body === undefined || body === null) ? "" : String(body);
    this._fire("loadstart");
    try {
      var status = __jawn_xhr_send(this._id, payload);
      this.readyState = 4;
      this.status = status;
      this.statusText = String(__jawn_xhr_status_text(this._id));
      this.responseText = String(__jawn_xhr_response_text(this._id));
      this.response = this.responseText;
      this.responseURL = String(__jawn_xhr_response_url(this._id));
      this._fire("readystatechange");
      this._fire("load");
      this._fire("loadend");
    } catch (error) {
      this.readyState = 4;
      this.status = 0;
      this.statusText = "";
      this._error = String(error);
      this._fire("readystatechange");
      this._fire("error");
      this._fire("loadend");
    }
  };
  XMLHttpRequest.prototype.abort = function () {
    __jawn_xhr_abort(this._id);
    this.readyState = 0;
    this.status = 0;
    this._fire("abort");
    this._fire("loadend");
  };
  XMLHttpRequest.prototype.getResponseHeader = function (name) {
    var value = __jawn_xhr_response_header(this._id, String(name));
    return value === null ? null : String(value);
  };
  XMLHttpRequest.prototype.getAllResponseHeaders = function () {
    return String(__jawn_xhr_all_response_headers(this._id));
  };
  XMLHttpRequest.prototype.addEventListener = function (type, fn) {
    if (!this._listeners[type]) { this._listeners[type] = []; }
    this._listeners[type].push(fn);
  };
  XMLHttpRequest.prototype.removeEventListener = function (type, fn) {
    var list = this._listeners[type];
    if (!list) { return; }
    var index = list.indexOf(fn);
    if (index >= 0) { list.splice(index, 1); }
  };
  XMLHttpRequest.prototype._fire = function (type) {
    var event = { type: type, target: this, currentTarget: this };
    var handler = this["on" + type];
    if (typeof handler === "function") { handler.call(this, event); }
    var list = this._listeners[type] || [];
    for (var i = 0; i < list.length; i++) { list[i].call(this, event); }
  };
  globalThis.XMLHttpRequest = XMLHttpRequest;
})();
"#;

fn now_seconds() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|elapsed| elapsed.as_secs())
        .unwrap_or(0)
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum XhrReadyState {
    Unsent = 0,
    Opened = 1,
    HeadersReceived = 2,
    Loading = 3,
    Done = 4,
}

impl XhrReadyState {
    pub fn code(self) -> u8 {
        self as u8
    }
}

/// One `XMLHttpRequest` instance.
#[derive(Clone, Debug)]
pub struct XmlHttpRequest {
    ready_state: XhrReadyState,
    method: String,
    url: String,
    request_headers: HeaderMap,
    response: Option<HttpResponse>,
    error: Option<String>,
    aborted: bool,
}

impl Default for XmlHttpRequest {
    fn default() -> XmlHttpRequest {
        XmlHttpRequest {
            ready_state: XhrReadyState::Unsent,
            method: "GET".to_string(),
            url: String::new(),
            request_headers: HeaderMap::new(),
            response: None,
            error: None,
            aborted: false,
        }
    }
}

impl XmlHttpRequest {
    pub fn new() -> XmlHttpRequest {
        XmlHttpRequest::default()
    }

    pub fn ready_state(&self) -> XhrReadyState {
        self.ready_state
    }

    pub fn method(&self) -> &str {
        &self.method
    }

    pub fn url(&self) -> &str {
        &self.url
    }

    pub fn is_aborted(&self) -> bool {
        self.aborted
    }

    pub fn response(&self) -> Option<&HttpResponse> {
        self.response.as_ref()
    }

    pub fn status(&self) -> u16 {
        self.response.as_ref().map_or(0, |response| response.status)
    }

    pub fn status_text(&self) -> String {
        self.response
            .as_ref()
            .map(|response| response.status_text.clone())
            .unwrap_or_default()
    }

    pub fn response_text(&self) -> String {
        self.response
            .as_ref()
            .map(HttpResponse::text)
            .unwrap_or_default()
    }

    pub fn response_bytes(&self) -> &[u8] {
        self.response
            .as_ref()
            .map_or(&[], |response| response.body.as_slice())
    }

    pub fn response_url(&self) -> String {
        self.response
            .as_ref()
            .map(|response| response.url.clone())
            .unwrap_or_default()
    }

    pub fn response_header(&self, name: &str) -> Option<&str> {
        self.response
            .as_ref()
            .and_then(|response| response.headers.get(name))
    }

    pub fn all_response_headers(&self) -> String {
        let Some(response) = &self.response else {
            return String::new();
        };
        let mut out = String::new();
        for (name, value) in response.headers.iter() {
            out.push_str(name);
            out.push_str(": ");
            out.push_str(value);
            out.push_str("\r\n");
        }
        out
    }

    pub fn error(&self) -> Option<&str> {
        self.error.as_deref()
    }

    /// Open the request: store the method/URL, clear any previous response and
    /// move to `Opened`.
    pub fn open(&mut self, method: &str, url: &str) {
        let trimmed = method.trim();
        self.method = if trimmed.is_empty() {
            "GET".to_string()
        } else {
            trimmed.to_ascii_uppercase()
        };
        self.url = url.to_string();
        self.request_headers = HeaderMap::new();
        self.response = None;
        self.error = None;
        self.aborted = false;
        self.ready_state = XhrReadyState::Opened;
    }

    pub fn set_request_header(&mut self, name: &str, value: &str) -> Result<(), NetError> {
        if self.ready_state != XhrReadyState::Opened {
            return Err(NetError::Http(
                "setRequestHeader requires an opened XMLHttpRequest".to_string(),
            ));
        }
        self.request_headers.insert(name, value);
        Ok(())
    }

    /// Send the request through `Network::fetch`. The synchronous path moves
    /// through HeadersReceived/Loading to Done before returning.
    pub fn send(
        &mut self,
        network: &Network,
        page_url: &str,
        cookies: &CookieJar,
        body: Option<&str>,
        now: u64,
    ) -> Result<(), NetError> {
        if self.ready_state != XhrReadyState::Opened {
            return Err(NetError::Http(
                "XMLHttpRequest.send called before open".to_string(),
            ));
        }
        let mut init = RequestInit::default();
        init.method = self.method.clone();
        init.headers = self.request_headers.clone();
        if let Some(body) = body {
            init.body = Some(body.as_bytes().to_vec());
        }
        match network.fetch(page_url, &self.url, &init, cookies, now) {
            Ok(response) => {
                self.ready_state = XhrReadyState::HeadersReceived;
                if !response.body.is_empty() {
                    self.ready_state = XhrReadyState::Loading;
                }
                self.response = Some(response);
                self.error = None;
                self.ready_state = XhrReadyState::Done;
                Ok(())
            }
            Err(error) => {
                self.response = None;
                self.error = Some(error.to_string());
                self.ready_state = XhrReadyState::Done;
                Err(error)
            }
        }
    }

    pub fn abort(&mut self) {
        self.aborted = true;
        self.response = None;
        self.error = None;
        self.ready_state = XhrReadyState::Unsent;
    }
}

struct XhrState {
    next_id: u32,
    requests: BTreeMap<u32, XmlHttpRequest>,
    network: Network,
    cookies: CookieJar,
    page_url: String,
}

impl Default for XhrState {
    fn default() -> XhrState {
        XhrState {
            next_id: 1,
            requests: BTreeMap::new(),
            network: Network::offline(),
            cookies: CookieJar::new(),
            page_url: String::new(),
        }
    }
}

/// The per-page `XMLHttpRequest` instances backing `__jawn_xhr_*`.
#[derive(Clone, Default)]
pub struct XhrHub {
    inner: Arc<Mutex<XhrState>>,
}

impl XhrHub {
    pub fn new() -> XhrHub {
        XhrHub::default()
    }

    fn lock(&self) -> MutexGuard<'_, XhrState> {
        self.inner
            .lock()
            .unwrap_or_else(|poison| poison.into_inner())
    }

    /// Point the hub at the page's URL, network and cookie jar.
    pub fn configure(&self, network: &Network, cookies: &CookieJar, page_url: &str) {
        let mut state = self.lock();
        state.network = network.clone();
        state.cookies = cookies.clone();
        state.page_url = page_url.to_string();
    }

    pub fn create(&self) -> u32 {
        let mut state = self.lock();
        let id = state.next_id;
        state.next_id = state.next_id.wrapping_add(1).max(1);
        state.requests.insert(id, XmlHttpRequest::new());
        id
    }

    pub fn open(&self, id: u32, method: &str, url: &str) -> Result<(), NetError> {
        let mut state = self.lock();
        let request = state
            .requests
            .get_mut(&id)
            .ok_or_else(|| NetError::Http(format!("unknown XMLHttpRequest id {id}")))?;
        request.open(method, url);
        Ok(())
    }

    pub fn set_request_header(
        &self,
        id: u32,
        name: &str,
        value: &str,
    ) -> Result<(), NetError> {
        let mut state = self.lock();
        let request = state
            .requests
            .get_mut(&id)
            .ok_or_else(|| NetError::Http(format!("unknown XMLHttpRequest id {id}")))?;
        request.set_request_header(name, value)
    }

    pub fn send(&self, id: u32, body: Option<&str>, now: u64) -> Result<(), NetError> {
        let mut state = self.lock();
        let network = state.network.clone();
        let cookies = state.cookies.clone();
        let page_url = state.page_url.clone();
        let request = state
            .requests
            .get_mut(&id)
            .ok_or_else(|| NetError::Http(format!("unknown XMLHttpRequest id {id}")))?;
        request.send(&network, &page_url, &cookies, body, now)
    }

    pub fn abort(&self, id: u32) {
        if let Some(request) = self.lock().requests.get_mut(&id) {
            request.abort();
        }
    }

    pub fn remove(&self, id: u32) {
        self.lock().requests.remove(&id);
    }

    pub fn request(&self, id: u32) -> Option<XmlHttpRequest> {
        self.lock().requests.get(&id).cloned()
    }

    pub fn ready_state(&self, id: u32) -> XhrReadyState {
        self.request(id)
            .map_or(XhrReadyState::Unsent, |request| request.ready_state())
    }

    pub fn status(&self, id: u32) -> u16 {
        self.request(id).map_or(0, |request| request.status())
    }

    pub fn status_text(&self, id: u32) -> String {
        self.request(id)
            .map(|request| request.status_text())
            .unwrap_or_default()
    }

    pub fn response_text(&self, id: u32) -> String {
        self.request(id)
            .map(|request| request.response_text())
            .unwrap_or_default()
    }

    pub fn response_header(&self, id: u32, name: &str) -> Option<String> {
        self.request(id)
            .and_then(|request| request.response_header(name).map(str::to_string))
    }

    pub fn all_response_headers(&self, id: u32) -> String {
        self.request(id)
            .map(|request| request.all_response_headers())
            .unwrap_or_default()
    }

    pub fn response_url(&self, id: u32) -> String {
        self.request(id)
            .map(|request| request.response_url())
            .unwrap_or_default()
    }

    pub fn error(&self, id: u32) -> Option<String> {
        self.request(id).and_then(|request| request.error().map(str::to_string))
    }

    /// Register the `__jawn_xhr_*` host functions and evaluate `XHR_SHIM_JS`.
    pub fn install_host_functions(&self, runtime: &mut dyn JsRuntime) -> Result<(), JsError> {
        let hub = self.clone();
        runtime.define_host_function(
            "__jawn_xhr_create",
            Box::new(move |_args| Ok(JsValue::Number(hub.create() as f64))),
        )?;
        let hub = self.clone();
        runtime.define_host_function(
            "__jawn_xhr_open",
            Box::new(move |args| {
                let id = id_arg(args.first())?;
                let method = string_arg(args.get(1), "XHR method")?;
                let url = string_arg(args.get(2), "XHR URL")?;
                hub.open(id, &method, &url)
                    .map_err(|error| JsError::new(error.to_string()))?;
                Ok(JsValue::Undefined)
            }),
        )?;
        let hub = self.clone();
        runtime.define_host_function(
            "__jawn_xhr_set_header",
            Box::new(move |args| {
                let id = id_arg(args.first())?;
                let name = string_arg(args.get(1), "XHR header name")?;
                let value = string_arg(args.get(2), "XHR header value")?;
                hub.set_request_header(id, &name, &value)
                    .map_err(|error| JsError::new(error.to_string()))?;
                Ok(JsValue::Undefined)
            }),
        )?;
        let hub = self.clone();
        runtime.define_host_function(
            "__jawn_xhr_send",
            Box::new(move |args| {
                let id = id_arg(args.first())?;
                let body = args.get(1).and_then(JsValue::as_str).unwrap_or("");
                let body = if body.is_empty() { None } else { Some(body) };
                hub.send(id, body, now_seconds())
                    .map_err(|error| JsError::new(error.to_string()))?;
                Ok(JsValue::Number(hub.status(id) as f64))
            }),
        )?;
        let hub = self.clone();
        runtime.define_host_function(
            "__jawn_xhr_abort",
            Box::new(move |args| {
                let id = id_arg(args.first())?;
                hub.abort(id);
                Ok(JsValue::Undefined)
            }),
        )?;
        let hub = self.clone();
        runtime.define_host_function(
            "__jawn_xhr_status_text",
            Box::new(move |args| {
                let id = id_arg(args.first())?;
                Ok(JsValue::String(hub.status_text(id)))
            }),
        )?;
        let hub = self.clone();
        runtime.define_host_function(
            "__jawn_xhr_response_text",
            Box::new(move |args| {
                let id = id_arg(args.first())?;
                Ok(JsValue::String(hub.response_text(id)))
            }),
        )?;
        let hub = self.clone();
        runtime.define_host_function(
            "__jawn_xhr_response_header",
            Box::new(move |args| {
                let id = id_arg(args.first())?;
                let name = string_arg(args.get(1), "XHR header name")?;
                Ok(match hub.response_header(id, &name) {
                    Some(value) => JsValue::String(value),
                    None => JsValue::Null,
                })
            }),
        )?;
        let hub = self.clone();
        runtime.define_host_function(
            "__jawn_xhr_all_response_headers",
            Box::new(move |args| {
                let id = id_arg(args.first())?;
                Ok(JsValue::String(hub.all_response_headers(id)))
            }),
        )?;
        let hub = self.clone();
        runtime.define_host_function(
            "__jawn_xhr_response_url",
            Box::new(move |args| {
                let id = id_arg(args.first())?;
                Ok(JsValue::String(hub.response_url(id)))
            }),
        )?;
        let hub = self.clone();
        runtime.define_host_function(
            "__jawn_xhr_error",
            Box::new(move |args| {
                let id = id_arg(args.first())?;
                Ok(match hub.error(id) {
                    Some(error) => JsValue::String(error),
                    None => JsValue::Null,
                })
            }),
        )?;
        runtime.eval(XHR_SHIM_JS)?;
        Ok(())
    }
}

fn id_arg(value: Option<&JsValue>) -> Result<u32, JsError> {
    let number = value
        .and_then(JsValue::as_f64)
        .filter(|number| *number >= 0.0)
        .ok_or_else(|| JsError::new("XHR id must be a non-negative number"))?;
    if number > u32::MAX as f64 {
        return Err(JsError::new("XHR id is out of range"));
    }
    Ok(number as u32)
}

fn string_arg(value: Option<&JsValue>, what: &str) -> Result<String, JsError> {
    value
        .and_then(JsValue::as_str)
        .map(|text| text.to_string())
        .ok_or_else(|| JsError::new(format!("{what} must be a string")))
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::runtime::test_support::RecordingRuntime;
    use crate::net::{ScriptedTransport, HeaderMap as NetHeaderMap};

    fn response(status: u16, headers: &[(&str, &str)], body: &str) -> HttpResponse {
        let mut map = NetHeaderMap::new();
        for (name, value) in headers {
            map.append(name, value);
        }
        HttpResponse {
            status,
            status_text: "OK".to_string(),
            headers: map,
            body: body.as_bytes().to_vec(),
            url: String::new(),
        }
    }

    fn configured_hub(responses: Vec<HttpResponse>) -> (XhrHub, Arc<Mutex<Vec<crate::net::HttpRequest>>>, CookieJar) {
        let transport = ScriptedTransport::new(
            responses.into_iter().map(Ok).collect(),
        );
        let requests = transport.requests();
        let network = Network::with_transport(transport);
        let cookies = CookieJar::new();
        let hub = XhrHub::new();
        hub.configure(&network, &cookies, "https://example.com/app");
        (hub, requests, cookies)
    }

    #[test]
    fn xhr_sends_request_and_exposes_response_state() {
        let (hub, requests, _cookies) =
            configured_hub(vec![response(200, &[("content-type", "application/json")], "{\"ok\":true}")]);
        let id = hub.create();
        assert_eq!(hub.ready_state(id), XhrReadyState::Unsent);
        hub.open(id, "post", "/api/save").unwrap();
        assert_eq!(hub.ready_state(id), XhrReadyState::Opened);
        hub.set_request_header(id, "Content-Type", "application/json")
            .unwrap();
        hub.send(id, Some("{\"a\":1}"), 100).unwrap();
        assert_eq!(hub.ready_state(id), XhrReadyState::Done);
        assert_eq!(hub.status(id), 200);
        assert_eq!(hub.status_text(id), "OK");
        assert_eq!(hub.response_text(id), "{\"ok\":true}");
        assert_eq!(
            hub.response_header(id, "content-type").as_deref(),
            Some("application/json")
        );
        assert_eq!(hub.response_url(id), "https://example.com/api/save");
        assert!(hub.error(id).is_none());
        let sent = requests.lock().unwrap()[0].clone();
        assert_eq!(sent.method, "POST");
        assert_eq!(sent.url, "https://example.com/api/save");
        assert_eq!(sent.headers.get("content-type"), Some("application/json"));
        assert_eq!(sent.body, b"{\"a\":1}");
    }

    #[test]
    fn xhr_records_errors_and_requires_open_before_headers_or_send() {
        let (hub, _requests, _cookies) = configured_hub(vec![]);
        let id = hub.create();
        assert!(hub.set_request_header(id, "x", "y").is_err());
        assert!(hub.send(id, None, 0).is_err());
        hub.open(id, "GET", "/missing").unwrap();
        let error = hub.send(id, None, 0).unwrap_err();
        assert!(error.to_string().contains("scripted transport"));
        assert_eq!(hub.ready_state(id), XhrReadyState::Done);
        assert_eq!(hub.status(id), 0);
        assert_eq!(hub.response_text(id), "");
        assert!(hub.error(id).unwrap().contains("scripted transport"));

        hub.abort(id);
        assert_eq!(hub.ready_state(id), XhrReadyState::Unsent);
        assert!(hub.request(id).unwrap().is_aborted());
        assert!(hub.error(id).is_none());
    }

    #[test]
    fn xhr_host_functions_cross_the_runtime_seam() {
        let (hub, _requests, _cookies) =
            configured_hub(vec![response(201, &[("x-made", "yes")], "created")]);
        let mut runtime = RecordingRuntime::new();
        hub.install_host_functions(&mut runtime).unwrap();
        assert!(runtime
            .evals
            .iter()
            .any(|script| script.contains("globalThis.XMLHttpRequest")));
        let id = runtime.call_global("__jawn_xhr_create", &[]).unwrap();
        let id = id.as_f64().unwrap();
        runtime
            .call_global(
                "__jawn_xhr_open",
                &[id.into(), "POST".into(), "/items".into()],
            )
            .unwrap();
        runtime
            .call_global(
                "__jawn_xhr_set_header",
                &[id.into(), "x-test".into(), "1".into()],
            )
            .unwrap();
        let status = runtime
            .call_global("__jawn_xhr_send", &[id.into(), "body".into()])
            .unwrap();
        assert_eq!(status, JsValue::Number(201.0));
        assert_eq!(
            runtime
                .call_global("__jawn_xhr_response_text", &[id.into()])
                .unwrap(),
            JsValue::String("created".into())
        );
        assert_eq!(
            runtime
                .call_global("__jawn_xhr_response_header", &[id.into(), "x-made".into()])
                .unwrap(),
            JsValue::String("yes".into())
        );
        assert_eq!(
            runtime
                .call_global("__jawn_xhr_response_header", &[id.into(), "absent".into()])
                .unwrap(),
            JsValue::Null
        );
        assert_eq!(
            runtime.call_global("__jawn_xhr_error", &[id.into()]).unwrap(),
            JsValue::Null
        );
    }
}
