//! `XMLHttpRequest` for `jawn-web` (A5 fetch/XHR).
//!
//! `XmlHttpRequest` is the request state machine (Unsent/Opened/
//! HeadersReceived/Loading/Done) over `Network::fetch`; `XhrHub` keeps the
//! per-page instances used by `__jawn_xhr_*` host functions and `XHR_SHIM_JS`
//! installs `globalThis.XMLHttpRequest` over them. `send` is synchronous, while
//! `send_async` queues the request and `XhrHub::pump` fetches it, advances the
//! loading state in body chunks and invokes the request's registered callback
//! for each event (`readystatechange`, `progress`, `load`, `error`, `loadend`).

use std::collections::{BTreeMap, BTreeSet};
use std::sync::mpsc::{Receiver, TryRecvError};
use std::sync::{Arc, Mutex, MutexGuard};
use std::time::{SystemTime, UNIX_EPOCH};

use crate::net::{Credentials, HeaderMap, HttpResponse, NetError, Network, RequestInit, is_forbidden_response_header};
use jawn_web_core::runtime::{JsError, JsRuntime, JsValue};
use crate::storage::CookieJar;

/// JavaScript that installs a synchronous or queued-async `XMLHttpRequest`
/// (`open(method, url, async)`) over the `__jawn_xhr_*` host functions.
pub const XHR_SHIM_JS: &str = r#"
(function () {
  var B64 = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
  function decodeBase64(text) {
    var clean = String(text).replace(/[^A-Za-z0-9+/=]/g, "");
    var out = [];
    for (var i = 0; i + 3 < clean.length; i += 4) {
      var c0 = B64.indexOf(clean.charAt(i));
      var c1 = B64.indexOf(clean.charAt(i + 1));
      var c2 = clean.charAt(i + 2) === "=" ? 0 : B64.indexOf(clean.charAt(i + 2));
      var c3 = clean.charAt(i + 3) === "=" ? 0 : B64.indexOf(clean.charAt(i + 3));
      if (c0 < 0 || c1 < 0 || c2 < 0 || c3 < 0) return [];
      var combined = (c0 << 18) | (c1 << 12) | (c2 << 6) | c3;
      out.push((combined >> 16) & 255);
      if (clean.charAt(i + 2) !== "=") out.push((combined >> 8) & 255);
      if (clean.charAt(i + 3) !== "=") out.push(combined & 255);
    }
    return out;
  }
  function XMLHttpRequestUpload(owner) {
    this._owner = owner;
    this._listeners = {};
    this.onloadstart = null;
    this.onprogress = null;
    this.onload = null;
    this.onerror = null;
    this.onabort = null;
    this.ontimeout = null;
    this.onloadend = null;
  }
  XMLHttpRequestUpload.prototype.addEventListener = function (type, fn) {
    if (!this._listeners[type]) { this._listeners[type] = []; }
    this._listeners[type].push(fn);
  };
  XMLHttpRequestUpload.prototype.removeEventListener = function (type, fn) {
    var list = this._listeners[type];
    if (!list) { return; }
    var index = list.indexOf(fn);
    if (index >= 0) { list.splice(index, 1); }
  };
  XMLHttpRequestUpload.prototype._fire = function (type, event) {
    var handler = this["on" + type];
    if (typeof handler === "function") { handler.call(this, event); }
    var list = this._listeners[type] || [];
    for (var i = 0; i < list.length; i++) { list[i].call(this, event); }
  };
  function XMLHttpRequest() {
    this._id = __jawn_xhr_create();
    this.readyState = 0;
    this.status = 0;
    this.statusText = "";
    this.responseText = "";
    this.response = "";
    this.responseURL = "";
    this._responseType = "";
    this._mimeOverride = "";
    this.upload = new XMLHttpRequestUpload(this);
    this.timeout = 0;
    this.withCredentials = false;
    this.onreadystatechange = null;
    this.onloadstart = null;
    this.onprogress = null;
    this.onload = null;
    this.onerror = null;
    this.onabort = null;
    this.ontimeout = null;
    this.onloadend = null;
    this._listeners = {};
    this._async = true;
    this._handlerName = null;
  }
  XMLHttpRequest.UNSENT = 0;
  XMLHttpRequest.OPENED = 1;
  XMLHttpRequest.HEADERS_RECEIVED = 2;
  XMLHttpRequest.LOADING = 3;
  XMLHttpRequest.DONE = 4;
  Object.defineProperty(XMLHttpRequest.prototype, "responseType", {
    get: function () { return this._responseType || ""; },
    set: function (value) {
      var kind = String(value || "");
      __jawn_xhr_set_response_type(this._id, kind);
      this._responseType = kind;
      this.response = this._computeResponse();
    },
    enumerable: true,
    configurable: true
  });
  XMLHttpRequest.prototype._computeResponse = function () {
    var kind = this._responseType || "";
    if (kind === "json") {
      if (!this.responseText) { return null; }
      try { return JSON.parse(this.responseText); } catch (error) { return null; }
    }
    if (kind === "" || kind === "text") { return this.responseText; }
    if (kind === "arraybuffer" || kind === "blob") {
      var bytes = decodeBase64(String(__jawn_xhr_response_b64(this._id)));
      if (kind === "arraybuffer") {
        if (typeof Uint8Array !== "undefined") {
          var view = new Uint8Array(bytes.length);
          for (var i = 0; i < bytes.length; i++) view[i] = bytes[i];
          return view.buffer;
        }
        return bytes;
      }
      if (typeof Blob !== "undefined" && typeof Uint8Array !== "undefined") {
        return new Blob([ new Uint8Array(bytes) ]);
      }
      return bytes;
    }
    return null;
  };
  XMLHttpRequest.prototype._sync = function () {
    this.readyState = __jawn_xhr_ready_state(this._id);
    this.status = __jawn_xhr_status(this._id);
    this.statusText = String(__jawn_xhr_status_text(this._id));
    this.responseText = String(__jawn_xhr_response_text(this._id));
    this.response = this._computeResponse();
    this.responseURL = String(__jawn_xhr_response_url(this._id));
  };
  XMLHttpRequest.prototype.open = function (method, url, async) {
    this._method = String(method || "GET").toUpperCase();
    this._url = String(url);
    this._async = async !== false;
    __jawn_xhr_open(this._id, this._method, this._url);
    this.readyState = 1;
    this.status = 0;
    this.statusText = "";
    this.responseText = "";
    this.response = this._computeResponse();
    this.responseURL = "";
    this._fire("readystatechange");
  };
  XMLHttpRequest.prototype.setRequestHeader = function (name, value) {
    __jawn_xhr_set_header(this._id, String(name), String(value));
  };
  XMLHttpRequest.prototype.send = function (body) {
    var payload = (body === undefined || body === null) ? "" : String(body);
    __jawn_xhr_set_timeout(this._id, Number(this.timeout) || 0);
    __jawn_xhr_set_with_credentials(this._id, !!this.withCredentials);
    var total = payload.length;
    this._fireUpload("loadstart", 0, total);
    this._fire("loadstart");
    if (this._async) {
      var self = this;
      var name = "__jawn_xhr_cb_" + this._id;
      globalThis[name] = function (type) {
        self._sync();
        if (type === "loadend" && self._handlerName === name) {
          delete globalThis[name];
          self._handlerName = null;
        }
        self._fire(type);
      };
      this._handlerName = name;
      __jawn_xhr_set_handler(this._id, name);
      try {
        __jawn_xhr_send_async(this._id, payload);
        this._fireUpload("progress", total, total);
        this._fireUpload("load", total, total);
        this._fireUpload("loadend", total, total);
      } catch (error) {
        this._error = String(error);
        this.status = 0;
        this._fireUpload("error", 0, total);
        this._fireUpload("loadend", total, total);
        this._fire("error");
        this._fire("loadend");
      }
      return;
    }
    try {
      var status = __jawn_xhr_send(this._id, payload);
      this._fireUpload("progress", total, total);
      this._fireUpload("load", total, total);
      this._fireUpload("loadend", total, total);
      this.readyState = 4;
      this.status = status;
      this.statusText = String(__jawn_xhr_status_text(this._id));
      this.responseText = String(__jawn_xhr_response_text(this._id));
      this.response = this._computeResponse();
      this.responseURL = String(__jawn_xhr_response_url(this._id));
      this._fire("readystatechange");
      this._fire("load");
      this._fire("loadend");
    } catch (error) {
      this._fireUpload("error", 0, total);
      this._fireUpload("loadend", total, total);
      this.readyState = 4;
      this.status = 0;
      this.statusText = "";
      this._error = String(error);
      this._fire("readystatechange");
      this._fire("error");
      this._fire("loadend");
    }
  };
  XMLHttpRequest.prototype.overrideMimeType = function (mime) {
    __jawn_xhr_override_mime_type(this._id, String(mime));
    this._mimeOverride = String(mime);
  };
  XMLHttpRequest.prototype._fireUpload = function (type, loaded, total) {
    var event = {
      type: type,
      loaded: loaded,
      total: total,
      lengthComputable: total > 0,
      target: this.upload,
      currentTarget: this.upload
    };
    this.upload._fire(type, event);
  };
  XMLHttpRequest.prototype.abort = function () {
    __jawn_xhr_abort(this._id);
    if (this._handlerName) {
      delete globalThis[this._handlerName];
      this._handlerName = null;
    }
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

fn now_millis() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|elapsed| elapsed.as_millis() as u64)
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
    /// Requested response type (`""`, `text`, `json`, ...).
    response_type: String,
    /// Bytes of the response body exposed so far (async streaming).
    received: usize,
    /// Milliseconds before an async request times out (`0` disables it).
    timeout_ms: u64,
    /// Send cookies on cross-origin requests (`XMLHttpRequest.withCredentials`).
    with_credentials: bool,
    /// MIME type set by `overrideMimeType`, replacing the response type.
    override_mime_type: Option<String>,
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
            response_type: String::new(),
            received: 0,
            timeout_ms: 0,
            with_credentials: false,
            override_mime_type: None,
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
        let Some(response) = &self.response else {
            return String::new();
        };
        let end = self.received.min(response.body.len());
        String::from_utf8_lossy(&response.body[..end]).into_owned()
    }

    pub fn response_bytes(&self) -> &[u8] {
        match &self.response {
            Some(response) => {
                let end = self.received.min(response.body.len());
                &response.body[..end]
            }
            None => &[],
        }
    }

    pub fn response_url(&self) -> String {
        self.response
            .as_ref()
            .map(|response| response.url.clone())
            .unwrap_or_default()
    }

    pub fn response_type(&self) -> &str {
        &self.response_type
    }

    /// Set `responseType` before loading starts; only the standard values are
    /// accepted. Changing it after `Loading`/`Done` is an error.
    pub fn set_response_type(&mut self, kind: &str) -> Result<(), NetError> {
        if matches!(
            self.ready_state,
            XhrReadyState::Loading | XhrReadyState::Done
        ) {
            return Err(NetError::Http(
                "responseType cannot be set after loading has started".to_string(),
            ));
        }
        let kind = kind.trim();
        let canonical = match kind {
            "" | "text" | "json" | "arraybuffer" | "blob" | "document" => kind,
            other => {
                return Err(NetError::Http(format!(
                    "unsupported responseType {other:?}"
                )))
            }
        };
        self.response_type = canonical.to_string();
        Ok(())
    }

    pub fn response_header(&self, name: &str) -> Option<&str> {
        if is_forbidden_response_header(name) {
            return None;
        }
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
            if is_forbidden_response_header(name) {
                continue;
            }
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

    pub fn timeout_ms(&self) -> u64 {
        self.timeout_ms
    }

    pub fn with_credentials(&self) -> bool {
        self.with_credentials
    }

    /// Set the async timeout in milliseconds (`0` disables it).
    pub fn set_timeout(&mut self, millis: u64) {
        self.timeout_ms = millis;
    }

    /// Include cookies on cross-origin requests.
    pub fn set_with_credentials(&mut self, enabled: bool) {
        self.with_credentials = enabled;
    }

    /// The MIME type set by `overrideMimeType`, if any.
    pub fn override_mime_type(&self) -> Option<&str> {
        self.override_mime_type.as_deref()
    }

    /// Set `overrideMimeType`; only allowed before loading starts and only
    /// with a non-empty ASCII MIME type without control characters.
    pub fn set_override_mime_type(&mut self, mime: &str) -> Result<(), NetError> {
        if matches!(
            self.ready_state,
            XhrReadyState::Loading | XhrReadyState::Done
        ) {
            return Err(NetError::Http(
                "overrideMimeType cannot be set after loading has started".to_string(),
            ));
        }
        let mime = mime.trim();
        if mime.is_empty() || !mime.is_ascii() || mime.chars().any(|ch| ch.is_control()) {
            return Err(NetError::Http(
                "overrideMimeType needs a valid MIME type".to_string(),
            ));
        }
        self.override_mime_type = Some(mime.to_string());
        Ok(())
    }

    /// The effective response MIME type: the override, else `Content-Type`.
    pub fn response_mime_type(&self) -> Option<String> {
        if let Some(override_type) = &self.override_mime_type {
            return Some(override_type.clone());
        }
        self.response_header("content-type")
            .map(|value| value.to_string())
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
        self.received = 0;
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
        init.credentials = if self.with_credentials {
            Credentials::Include
        } else {
            Credentials::SameOrigin
        };
        if let Some(body) = body {
            init.body = Some(body.as_bytes().to_vec());
        }
        match network.fetch(page_url, &self.url, &init, cookies, now) {
            Ok(response) => {
                self.ready_state = XhrReadyState::HeadersReceived;
                if !response.body.is_empty() {
                    self.ready_state = XhrReadyState::Loading;
                }
                self.received = response.body.len();
                self.response = Some(response);
                self.error = None;
                self.ready_state = XhrReadyState::Done;
                Ok(())
            }
            Err(error) => {
                self.response = None;
                self.received = 0;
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
        self.received = 0;
        self.ready_state = XhrReadyState::Unsent;
    }
}

struct XhrState {
    next_id: u32,
    requests: BTreeMap<u32, XmlHttpRequest>,
    network: Network,
    cookies: CookieJar,
    page_url: String,
    /// Async send requests waiting for their first pump (body, started_at).
    queued: BTreeMap<u32, (Option<Vec<u8>>, u64, HeaderMap)>,
    /// Background fetches whose results are polled by the next pump.
    fetching: BTreeMap<u32, Receiver<Result<HttpResponse, NetError>>>,
    /// Millisecond send time per pending request for timeouts.
    started_ms: BTreeMap<u32, u64>,
    /// Requests still streaming or waiting on the transport.
    pending: BTreeSet<u32>,
    /// Global callback name per request for event delivery.
    handlers: BTreeMap<u32, String>,
}

impl Default for XhrState {
    fn default() -> XhrState {
        XhrState {
            next_id: 1,
            requests: BTreeMap::new(),
            network: Network::offline(),
            cookies: CookieJar::new(),
            page_url: String::new(),
            queued: BTreeMap::new(),
            fetching: BTreeMap::new(),
            started_ms: BTreeMap::new(),
            pending: BTreeSet::new(),
            handlers: BTreeMap::new(),
        }
    }
}

fn apply_fetch_result(
    state: &mut XhrState,
    id: u32,
    result: Result<HttpResponse, NetError>,
    events: &mut Vec<(String, &'static str)>,
) {
    state.fetching.remove(&id);
    let handler = state.handlers.get(&id).cloned();
    let mut remove = false;
    if let Some(request) = state.requests.get_mut(&id) {
        match result {
            Ok(response) => {
                let empty = response.body.is_empty();
                request.response = Some(response);
                request.error = None;
                request.received = 0;
                request.ready_state = XhrReadyState::HeadersReceived;
                emit_event(events, &handler, "readystatechange");
                if empty {
                    request.ready_state = XhrReadyState::Done;
                    emit_event(events, &handler, "readystatechange");
                    emit_event(events, &handler, "load");
                    emit_event(events, &handler, "loadend");
                    remove = true;
                }
            }
            Err(error) => {
                request.response = None;
                request.error = Some(error.to_string());
                request.received = 0;
                request.ready_state = XhrReadyState::Done;
                emit_event(events, &handler, "readystatechange");
                emit_event(events, &handler, "error");
                emit_event(events, &handler, "loadend");
                remove = true;
            }
        }
    } else {
        remove = true;
    }
    if remove {
        state.pending.remove(&id);
        state.started_ms.remove(&id);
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

    /// Whether any async request is queued, fetching or still streaming.
    pub fn has_pending(&self) -> bool {
        let state = self.lock();
        !state.queued.is_empty() || !state.pending.is_empty()
    }

    /// Whether the next pump has queued or streaming work to advance now.
    pub fn needs_immediate_pump(&self) -> bool {
        let state = self.lock();
        !state.queued.is_empty()
            || state
                .pending
                .iter()
                .any(|id| !state.fetching.contains_key(id))
    }

    /// Whether the host should poll a background fetch result soon.
    pub fn needs_async_poll(&self) -> bool {
        let state = self.lock();
        state
            .pending
            .iter()
            .any(|id| state.fetching.contains_key(id))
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
        state.queued.remove(&id);
        state.fetching.remove(&id);
        state.started_ms.remove(&id);
        state.pending.remove(&id);
        state.handlers.remove(&id);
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

    /// The response body bytes exposed so far (arraybuffer/blob responses).
    pub fn response_bytes(&self, id: u32) -> Result<Vec<u8>, NetError> {
        self.request(id)
            .map(|request| request.response_bytes().to_vec())
            .ok_or_else(|| NetError::Http(format!("unknown XMLHttpRequest id {id}")))
    }

    pub fn response_type(&self, id: u32) -> String {
        self.request(id)
            .map(|request| request.response_type().to_string())
            .unwrap_or_default()
    }

    pub fn set_response_type(&self, id: u32, kind: &str) -> Result<(), NetError> {
        let mut state = self.lock();
        let request = state
            .requests
            .get_mut(&id)
            .ok_or_else(|| NetError::Http(format!("unknown XMLHttpRequest id {id}")))?;
        request.set_response_type(kind)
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

    /// Set the async timeout in milliseconds (`0` disables it).
    pub fn set_timeout(&self, id: u32, millis: u64) -> Result<(), NetError> {
        let mut state = self.lock();
        let request = state
            .requests
            .get_mut(&id)
            .ok_or_else(|| NetError::Http(format!("unknown XMLHttpRequest id {id}")))?;
        request.set_timeout(millis);
        Ok(())
    }

    /// Include cookies on cross-origin requests.
    pub fn set_with_credentials(&self, id: u32, enabled: bool) -> Result<(), NetError> {
        let mut state = self.lock();
        let request = state
            .requests
            .get_mut(&id)
            .ok_or_else(|| NetError::Http(format!("unknown XMLHttpRequest id {id}")))?;
        request.set_with_credentials(enabled);
        Ok(())
    }

    /// Set `overrideMimeType` before loading starts.
    pub fn set_override_mime_type(&self, id: u32, mime: &str) -> Result<(), NetError> {
        let mut state = self.lock();
        let request = state
            .requests
            .get_mut(&id)
            .ok_or_else(|| NetError::Http(format!("unknown XMLHttpRequest id {id}")))?;
        request.set_override_mime_type(mime)
    }

    pub fn override_mime_type(&self, id: u32) -> Option<String> {
        self.request(id)
            .and_then(|request| request.override_mime_type().map(str::to_string))
    }

    pub fn response_mime_type(&self, id: u32) -> Option<String> {
        self.request(id)
            .and_then(|request| request.response_mime_type())
    }

    /// Queue a request for the next `pump`; the request stays `Opened` until
    /// then.
    pub fn send_async(&self, id: u32, body: Option<&str>, now: u64) -> Result<(), NetError> {
        self.send_async_at(id, body, now, now_millis())
    }

    /// Queue a request with an explicit millisecond send time (for timeouts).
    pub fn send_async_at(
        &self,
        id: u32,
        body: Option<&str>,
        now: u64,
        now_ms: u64,
    ) -> Result<(), NetError> {
        let mut state = self.lock();
        {
            let request = state
                .requests
                .get_mut(&id)
                .ok_or_else(|| NetError::Http(format!("unknown XMLHttpRequest id {id}")))?;
            if request.ready_state != XhrReadyState::Opened {
                return Err(NetError::Http(
                    "XMLHttpRequest.send called before open".to_string(),
                ));
            }
            request.aborted = false;
            request.response = None;
            request.error = None;
            request.received = 0;
        }
        let queued_headers = state.network.take_request_headers();
        state.queued.insert(
            id,
            (
                body.map(|value| value.as_bytes().to_vec()),
                now,
                queued_headers,
            ),
        );
        state.started_ms.insert(id, now_ms);
        state.pending.insert(id);
        Ok(())
    }

    /// Register the global callback invoked with each async event type.
    pub fn set_handler(&self, id: u32, name: &str) {
        self.lock().handlers.insert(id, name.to_string());
    }

    /// Drive queued and streaming async requests: fetch new ones, advance the
    /// loading state by `chunk_bytes`, and deliver the collected events to each
    /// request's registered handler through the runtime.
    pub fn pump(
        &self,
        runtime: &mut dyn JsRuntime,
        chunk_bytes: usize,
    ) -> Result<usize, JsError> {
        self.pump_at(runtime, chunk_bytes, now_millis())
    }

    /// Like `pump`, with an explicit clock for async timeouts.
    pub fn pump_at(
        &self,
        runtime: &mut dyn JsRuntime,
        chunk_bytes: usize,
        now_ms: u64,
    ) -> Result<usize, JsError> {
        let chunk = chunk_bytes.max(1);
        let mut events: Vec<(String, &'static str)> = Vec::new();
        {
            let mut state = self.lock();
            let completed: Vec<(u32, Result<HttpResponse, NetError>)> = state
                .fetching
                .iter()
                .filter_map(|(id, receiver)| match receiver.try_recv() {
                    Ok(result) => Some((*id, result)),
                    Err(TryRecvError::Empty) => None,
                    Err(TryRecvError::Disconnected) => Some((
                        *id,
                        Err(NetError::Transport(
                            "XHR fetch worker disconnected".to_string(),
                        )),
                    )),
                })
                .collect();
            let mut completed_ids = BTreeSet::new();
            for (id, result) in completed {
                completed_ids.insert(id);
                apply_fetch_result(&mut state, id, result, &mut events);
            }
            let ids: Vec<u32> = state.pending.iter().copied().collect();
            for id in ids {
                if completed_ids.contains(&id) || state.fetching.contains_key(&id) {
                    continue;
                }
                let handler = state.handlers.get(&id).cloned();
                let timed_out = {
                    let timeout = state
                        .requests
                        .get(&id)
                        .map_or(0, XmlHttpRequest::timeout_ms);
                    timeout > 0
                        && state
                            .started_ms
                            .get(&id)
                            .map_or(false, |started| now_ms.saturating_sub(*started) >= timeout)
                };
                if timed_out {
                    state.queued.remove(&id);
                    state.fetching.remove(&id);
                    state.started_ms.remove(&id);
                    state.pending.remove(&id);
                    if let Some(request) = state.requests.get_mut(&id) {
                        request.response = None;
                        request.error = Some("timeout".to_string());
                        request.received = 0;
                        request.ready_state = XhrReadyState::Done;
                        emit_event(&mut events, &handler, "readystatechange");
                        emit_event(&mut events, &handler, "timeout");
                        emit_event(&mut events, &handler, "loadend");
                    }
                    continue;
                }
                if let Some((body, queued_now, queued_headers)) = state.queued.remove(&id) {
                    let network = state.network.clone();
                    let cookies = state.cookies.clone();
                    let page_url = state.page_url.clone();
                    let (method, url, request_headers, with_credentials) = match state.requests.get(&id) {
                        Some(request) => (
                            request.method.clone(),
                            request.url.clone(),
                            request.request_headers.clone(),
                            request.with_credentials,
                        ),
                        None => {
                            state.pending.remove(&id);
                            state.started_ms.remove(&id);
                            continue;
                        }
                    };
                    let mut init = RequestInit::default();
                    init.method = method;
                    init.headers = request_headers;
                    init.body = body;
                    init.credentials = if with_credentials {
                        Credentials::Include
                    } else {
                        Credentials::SameOrigin
                    };
                    let (sender, receiver) = std::sync::mpsc::channel();
                    std::thread::spawn(move || {
                        let result = network.fetch_with_captured_headers(
                            &page_url,
                            &url,
                            &init,
                            &cookies,
                            queued_now,
                            queued_headers,
                        );
                        let _ = sender.send(result);
                    });
                    state.fetching.insert(id, receiver);
                    continue;
                }
                let mut remove = false;
                if let Some(request) = state.requests.get_mut(&id) {
                    let total = request
                        .response
                        .as_ref()
                        .map_or(0, |response| response.body.len());
                    if request.received >= total {
                        request.ready_state = XhrReadyState::Done;
                        emit_event(&mut events, &handler, "readystatechange");
                        emit_event(&mut events, &handler, "load");
                        emit_event(&mut events, &handler, "loadend");
                        remove = true;
                    } else {
                        request.received = (request.received + chunk).min(total);
                        let done = request.received >= total;
                        let next_state = if done {
                            XhrReadyState::Done
                        } else {
                            XhrReadyState::Loading
                        };
                        let changed = request.ready_state != next_state;
                        request.ready_state = next_state;
                        emit_event(&mut events, &handler, "progress");
                        if changed {
                            emit_event(&mut events, &handler, "readystatechange");
                        }
                        if done {
                            emit_event(&mut events, &handler, "load");
                            emit_event(&mut events, &handler, "loadend");
                            remove = true;
                        }
                    }
                } else {
                    remove = true;
                }
                if remove {
                    state.pending.remove(&id);
                    state.started_ms.remove(&id);
                }
            }
        }
        let count = events.len();
        // Deliver every collected event even when one page handler throws: a
        // throwing handler on an earlier request (the Manager's debrief store
        // handler) must not starve the later requests' readystatechange/load
        // events in the same turn (job 00000483). The first error still
        // surfaces after the whole batch, matching `pump_async_at`'s timers.
        let mut first_error: Option<JsError> = None;
        for (handler, event) in events {
            if let Err(error) =
                runtime.call_global(&handler, &[JsValue::String(event.to_string())])
            {
                if first_error.is_none() {
                    first_error = Some(error);
                }
            }
        }
        match first_error {
            Some(error) => Err(error),
            None => Ok(count),
        }
    }

    pub fn abort(&self, id: u32) {
        let mut state = self.lock();
        state.queued.remove(&id);
        state.fetching.remove(&id);
        state.started_ms.remove(&id);
        state.pending.remove(&id);
        state.handlers.remove(&id);
        if let Some(request) = state.requests.get_mut(&id) {
            request.abort();
        }
    }

    pub fn remove(&self, id: u32) {
        let mut state = self.lock();
        state.queued.remove(&id);
        state.fetching.remove(&id);
        state.started_ms.remove(&id);
        state.pending.remove(&id);
        state.handlers.remove(&id);
        state.requests.remove(&id);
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
            jawn_web_core::hardening::guard_host(Box::new(move |_args| Ok(JsValue::Number(hub.create() as f64)))),
        )?;
        let hub = self.clone();
        runtime.define_host_function(
            "__jawn_xhr_open",
            jawn_web_core::hardening::guard_host(Box::new(move |args| {
                let id = id_arg(args.first())?;
                let method = string_arg(args.get(1), "XHR method")?;
                let url = string_arg(args.get(2), "XHR URL")?;
                hub.open(id, &method, &url)
                    .map_err(|error| JsError::new(error.to_string()))?;
                Ok(JsValue::Undefined)
            })),
        )?;
        let hub = self.clone();
        runtime.define_host_function(
            "__jawn_xhr_set_header",
            jawn_web_core::hardening::guard_host(Box::new(move |args| {
                let id = id_arg(args.first())?;
                let name = string_arg(args.get(1), "XHR header name")?;
                let value = string_arg(args.get(2), "XHR header value")?;
                hub.set_request_header(id, &name, &value)
                    .map_err(|error| JsError::new(error.to_string()))?;
                Ok(JsValue::Undefined)
            })),
        )?;
        let hub = self.clone();
        runtime.define_host_function(
            "__jawn_xhr_set_timeout",
            jawn_web_core::hardening::guard_host(Box::new(move |args| {
                let id = id_arg(args.first())?;
                let millis = args
                    .get(1)
                    .and_then(JsValue::as_f64)
                    .filter(|value| *value >= 0.0)
                    .ok_or_else(|| JsError::new("XHR timeout must be a non-negative number"))?;
                hub.set_timeout(id, millis as u64)
                    .map_err(|error| JsError::new(error.to_string()))?;
                Ok(JsValue::Undefined)
            })),
        )?;
        let hub = self.clone();
        runtime.define_host_function(
            "__jawn_xhr_set_with_credentials",
            jawn_web_core::hardening::guard_host(Box::new(move |args| {
                let id = id_arg(args.first())?;
                let enabled = args.get(1).and_then(JsValue::as_bool).unwrap_or(false);
                hub.set_with_credentials(id, enabled)
                    .map_err(|error| JsError::new(error.to_string()))?;
                Ok(JsValue::Undefined)
            })),
        )?;
        let hub = self.clone();
        runtime.define_host_function(
            "__jawn_xhr_send",
            jawn_web_core::hardening::guard_host(Box::new(move |args| {
                let id = id_arg(args.first())?;
                let body = args.get(1).and_then(JsValue::as_str).unwrap_or("");
                let body = if body.is_empty() { None } else { Some(body) };
                hub.send(id, body, now_seconds())
                    .map_err(|error| JsError::new(error.to_string()))?;
                Ok(JsValue::Number(hub.status(id) as f64))
            })),
        )?;
        let hub = self.clone();
        runtime.define_host_function(
            "__jawn_xhr_status",
            jawn_web_core::hardening::guard_host(Box::new(move |args| {
                let id = id_arg(args.first())?;
                Ok(JsValue::Number(hub.status(id) as f64))
            })),
        )?;
        let hub = self.clone();
        runtime.define_host_function(
            "__jawn_xhr_ready_state",
            jawn_web_core::hardening::guard_host(Box::new(move |args| {
                let id = id_arg(args.first())?;
                Ok(JsValue::Number(hub.ready_state(id).code() as f64))
            })),
        )?;
        let hub = self.clone();
        runtime.define_host_function(
            "__jawn_xhr_send_async",
            jawn_web_core::hardening::guard_host(Box::new(move |args| {
                let id = id_arg(args.first())?;
                let body = args.get(1).and_then(JsValue::as_str).unwrap_or("");
                let body = if body.is_empty() { None } else { Some(body) };
                hub.send_async(id, body, now_seconds())
                    .map_err(|error| JsError::new(error.to_string()))?;
                Ok(JsValue::Undefined)
            })),
        )?;
        let hub = self.clone();
        runtime.define_host_function(
            "__jawn_xhr_set_handler",
            jawn_web_core::hardening::guard_host(Box::new(move |args| {
                let id = id_arg(args.first())?;
                let name = string_arg(args.get(1), "XHR handler name")?;
                hub.set_handler(id, &name);
                Ok(JsValue::Undefined)
            })),
        )?;
        let hub = self.clone();
        runtime.define_host_function(
            "__jawn_xhr_abort",
            jawn_web_core::hardening::guard_host(Box::new(move |args| {
                let id = id_arg(args.first())?;
                hub.abort(id);
                Ok(JsValue::Undefined)
            })),
        )?;
        let hub = self.clone();
        runtime.define_host_function(
            "__jawn_xhr_status_text",
            jawn_web_core::hardening::guard_host(Box::new(move |args| {
                let id = id_arg(args.first())?;
                Ok(JsValue::String(hub.status_text(id)))
            })),
        )?;
        let hub = self.clone();
        runtime.define_host_function(
            "__jawn_xhr_response_text",
            jawn_web_core::hardening::guard_host(Box::new(move |args| {
                let id = id_arg(args.first())?;
                Ok(JsValue::String(hub.response_text(id)))
            })),
        )?;
        let hub = self.clone();
        runtime.define_host_function(
            "__jawn_xhr_response_b64",
            jawn_web_core::hardening::guard_host(Box::new(move |args| {
                let id = id_arg(args.first())?;
                let bytes = hub
                    .response_bytes(id)
                    .map_err(|error| JsError::new(error.to_string()))?;
                Ok(JsValue::String(base64_encode(&bytes)))
            })),
        )?;
        let hub = self.clone();
        runtime.define_host_function(
            "__jawn_xhr_set_response_type",
            jawn_web_core::hardening::guard_host(Box::new(move |args| {
                let id = id_arg(args.first())?;
                let kind = string_arg(args.get(1), "XHR responseType")?;
                hub.set_response_type(id, &kind)
                    .map_err(|error| JsError::new(error.to_string()))?;
                Ok(JsValue::Undefined)
            })),
        )?;
        let hub = self.clone();
        runtime.define_host_function(
            "__jawn_xhr_response_type",
            jawn_web_core::hardening::guard_host(Box::new(move |args| {
                let id = id_arg(args.first())?;
                Ok(JsValue::String(hub.response_type(id)))
            })),
        )?;
        let hub = self.clone();
        runtime.define_host_function(
            "__jawn_xhr_response_header",
            jawn_web_core::hardening::guard_host(Box::new(move |args| {
                let id = id_arg(args.first())?;
                let name = string_arg(args.get(1), "XHR header name")?;
                Ok(match hub.response_header(id, &name) {
                    Some(value) => JsValue::String(value),
                    None => JsValue::Null,
                })
            })),
        )?;
        let hub = self.clone();
        runtime.define_host_function(
            "__jawn_xhr_all_response_headers",
            jawn_web_core::hardening::guard_host(Box::new(move |args| {
                let id = id_arg(args.first())?;
                Ok(JsValue::String(hub.all_response_headers(id)))
            })),
        )?;
        let hub = self.clone();
        runtime.define_host_function(
            "__jawn_xhr_response_url",
            jawn_web_core::hardening::guard_host(Box::new(move |args| {
                let id = id_arg(args.first())?;
                Ok(JsValue::String(hub.response_url(id)))
            })),
        )?;
        let hub = self.clone();
        runtime.define_host_function(
            "__jawn_xhr_error",
            jawn_web_core::hardening::guard_host(Box::new(move |args| {
                let id = id_arg(args.first())?;
                Ok(match hub.error(id) {
                    Some(error) => JsValue::String(error),
                    None => JsValue::Null,
                })
            })),
        )?;
        let hub = self.clone();
        runtime.define_host_function(
            "__jawn_xhr_override_mime_type",
            jawn_web_core::hardening::guard_host(Box::new(move |args| {
                let id = id_arg(args.first())?;
                let mime = string_arg(args.get(1), "XHR MIME type")?;
                hub.set_override_mime_type(id, &mime)
                    .map_err(|error| JsError::new(error.to_string()))?;
                Ok(JsValue::Undefined)
            })),
        )?;
        let hub = self.clone();
        runtime.define_host_function(
            "__jawn_xhr_response_mime_type",
            jawn_web_core::hardening::guard_host(Box::new(move |args| {
                let id = id_arg(args.first())?;
                Ok(match hub.response_mime_type(id) {
                    Some(mime) => JsValue::String(mime),
                    None => JsValue::Null,
                })
            })),
        )?;
        runtime.eval(XHR_SHIM_JS)?;
        Ok(())
    }
}

fn emit_event(
    events: &mut Vec<(String, &'static str)>,
    handler: &Option<String>,
    event: &'static str,
) {
    if let Some(handler) = handler {
        events.push((handler.clone(), event));
    }
}

fn base64_encode(bytes: &[u8]) -> String {
    const ALPHABET: &[u8; 64] =
        b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
    let mut out = String::new();
    for chunk in bytes.chunks(3) {
        let b0 = chunk[0] as u32;
        let b1 = if chunk.len() > 1 { chunk[1] as u32 } else { 0 };
        let b2 = if chunk.len() > 2 { chunk[2] as u32 } else { 0 };
        let combined = (b0 << 16) | (b1 << 8) | b2;
        out.push(ALPHABET[((combined >> 18) & 63) as usize] as char);
        out.push(ALPHABET[((combined >> 12) & 63) as usize] as char);
        out.push(if chunk.len() > 1 {
            ALPHABET[((combined >> 6) & 63) as usize] as char
        } else {
            '='
        });
        out.push(if chunk.len() > 2 {
            ALPHABET[(combined & 63) as usize] as char
        } else {
            '='
        });
    }
    out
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
    use jawn_web_core::runtime::test_support::RecordingRuntime;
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
            from_cache: false,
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

    fn pump_until_state(
        hub: &XhrHub,
        runtime: &mut RecordingRuntime,
        id: u32,
        state: XhrReadyState,
        chunk: usize,
    ) -> Result<usize, JsError> {
        let deadline = std::time::Instant::now() + std::time::Duration::from_secs(2);
        loop {
            if hub.ready_state(id) == state {
                return Ok(0);
            }
            assert!(
                std::time::Instant::now() < deadline,
                "XHR did not reach {state:?}"
            );
            let result = hub.pump(runtime, chunk);
            if result.is_err() {
                return result;
            }
            std::thread::sleep(std::time::Duration::from_millis(1));
        }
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
    fn xhr_hides_set_cookie_from_script_headers() {
        let (hub, _requests, _cookies) = configured_hub(vec![response(
            200,
            &[
                ("content-type", "application/json"),
                ("set-cookie", "sid=secret; Path=/; HttpOnly"),
            ],
            "{\"ok\":true}",
        )]);
        let id = hub.create();
        hub.open(id, "GET", "/login").unwrap();
        hub.send(id, None, 100).unwrap();

        // JS-facing header reads hide Set-Cookie, under any casing, while
        // ordinary headers remain visible.
        assert_eq!(hub.response_header(id, "set-cookie"), None);
        assert_eq!(hub.response_header(id, "Set-Cookie"), None);
        assert_eq!(
            hub.response_header(id, "content-type").as_deref(),
            Some("application/json")
        );
        let all = hub.all_response_headers(id);
        assert!(!all.to_ascii_lowercase().contains("set-cookie"), "{all}");
        assert!(all.contains("content-type: application/json"), "{all}");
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
    fn xhr_async_captures_request_headers_at_send_time() {
        let transport = ScriptedTransport::new(vec![Ok(response(200, &[], "ok"))]);
        let requests = transport.requests();
        let network = Network::with_transport(transport);
        let cookies = CookieJar::new();
        let hub = XhrHub::new();
        hub.configure(&network, &cookies, "https://example.com/app");
        network.queue_request_header("x-async", "yes").unwrap();
        let id = hub.create();
        hub.open(id, "GET", "/headers").unwrap();
        hub.send_async(id, None, 100).unwrap();
        network.queue_request_header("x-late", "no").unwrap();
        let mut runtime = RecordingRuntime::new();

        pump_until_state(&hub, &mut runtime, id, XhrReadyState::Done, 4).unwrap();
        let sent = requests.lock().unwrap()[0].clone();
        assert_eq!(sent.headers.get("x-async"), Some("yes"));
        assert_eq!(sent.headers.get("x-late"), None);
    }

    #[test]
    fn xhr_async_fetch_runs_off_the_pump_thread_and_polls_for_results() {
        use crate::net::{HttpRequest, Transport};

        struct SlowTransport;
        impl Transport for SlowTransport {
            fn send(&mut self, _request: &HttpRequest) -> Result<HttpResponse, NetError> {
                std::thread::sleep(std::time::Duration::from_millis(250));
                Ok(response(200, &[], "ok"))
            }
        }

        let network = Network::with_transport(SlowTransport);
        let cookies = CookieJar::new();
        let hub = XhrHub::new();
        hub.configure(&network, &cookies, "https://example.com/app");
        let id = hub.create();
        hub.open(id, "GET", "/slow").unwrap();
        hub.send_async(id, None, 100).unwrap();
        let mut runtime = RecordingRuntime::new();

        let started = std::time::Instant::now();
        hub.pump(&mut runtime, 4).unwrap();
        assert!(
            started.elapsed() < std::time::Duration::from_millis(100),
            "the first pump waited for the network"
        );
        assert_eq!(hub.ready_state(id), XhrReadyState::Opened);
        assert!(hub.needs_async_poll());
        assert!(!hub.needs_immediate_pump());

        pump_until_state(&hub, &mut runtime, id, XhrReadyState::Done, 4).unwrap();
        assert_eq!(hub.response_text(id), "ok");
        assert!(!hub.needs_async_poll());
        assert!(!hub.needs_immediate_pump());
    }

    #[test]
    fn xhr_async_streaming_pumps_chunks_and_events() {
        let (hub, requests, _cookies) = configured_hub(vec![response(
            200,
            &[("content-type", "text/plain")],
            "abcdefghij",
        )]);
        let id = hub.create();
        hub.open(id, "GET", "/stream").unwrap();
        let mut runtime = RecordingRuntime::new();
        let events = Arc::new(Mutex::new(Vec::<String>::new()));
        let captured = events.clone();
        runtime
            .define_host_function(
                "xhr_probe",
                jawn_web_core::hardening::guard_host(Box::new(move |args| {
                    if let Some(event) = args.first().and_then(JsValue::as_str) {
                        captured.lock().unwrap().push(event.to_string());
                    }
                    Ok(JsValue::Undefined)
                })),
            )
            .unwrap();
        hub.set_handler(id, "xhr_probe");
        hub.send_async(id, None, 100).unwrap();
        assert_eq!(hub.ready_state(id), XhrReadyState::Opened);

        pump_until_state(&hub, &mut runtime, id, XhrReadyState::HeadersReceived, 4).unwrap();
        assert_eq!(hub.ready_state(id), XhrReadyState::HeadersReceived);
        assert_eq!(hub.response_text(id), "");

        hub.pump(&mut runtime, 4).unwrap();
        assert_eq!(hub.ready_state(id), XhrReadyState::Loading);
        assert_eq!(hub.response_text(id), "abcd");

        hub.pump(&mut runtime, 4).unwrap();
        assert_eq!(hub.response_text(id), "abcdefgh");
        assert_eq!(hub.ready_state(id), XhrReadyState::Loading);

        hub.pump(&mut runtime, 4).unwrap();
        assert_eq!(hub.response_text(id), "abcdefghij");
        assert_eq!(hub.ready_state(id), XhrReadyState::Done);

        let events = events.lock().unwrap().clone();
        assert!(events.iter().any(|event| event == "progress"), "{events:?}");
        assert_eq!(events.last().map(String::as_str), Some("loadend"));
        assert_eq!(
            events.iter().filter(|event| *event == "loadend").count(),
            1
        );
        assert_eq!(hub.pump(&mut runtime, 4).unwrap(), 0);
        assert_eq!(requests.lock().unwrap().len(), 1);
    }

    #[test]
    fn xhr_async_abort_and_transport_error_finish_the_request() {
        let (hub, _requests, _cookies) =
            configured_hub(vec![response(200, &[], "abcdefgh")]);
        let mut runtime = RecordingRuntime::new();
        let id = hub.create();
        hub.open(id, "GET", "/stream").unwrap();
        hub.send_async(id, None, 100).unwrap();
        pump_until_state(&hub, &mut runtime, id, XhrReadyState::HeadersReceived, 4).unwrap();
        assert_eq!(hub.ready_state(id), XhrReadyState::HeadersReceived);
        hub.abort(id);
        assert_eq!(hub.ready_state(id), XhrReadyState::Unsent);
        assert_eq!(hub.pump(&mut runtime, 4).unwrap(), 0);

        let (hub, _requests, _cookies) = configured_hub(vec![]);
        let events = Arc::new(Mutex::new(Vec::<String>::new()));
        let captured = events.clone();
        let mut runtime = RecordingRuntime::new();
        runtime
            .define_host_function(
                "xhr_probe",
                jawn_web_core::hardening::guard_host(Box::new(move |args| {
                    if let Some(event) = args.first().and_then(JsValue::as_str) {
                        captured.lock().unwrap().push(event.to_string());
                    }
                    Ok(JsValue::Undefined)
                })),
            )
            .unwrap();
        let id = hub.create();
        hub.open(id, "GET", "/missing").unwrap();
        hub.set_handler(id, "xhr_probe");
        hub.send_async(id, None, 100).unwrap();
        pump_until_state(&hub, &mut runtime, id, XhrReadyState::Done, 4).unwrap();
        assert_eq!(hub.ready_state(id), XhrReadyState::Done);
        assert_eq!(hub.status(id), 0);
        assert!(hub.error(id).is_some());
        let events = events.lock().unwrap().clone();
        assert_eq!(
            events.last().map(String::as_str),
            Some("loadend"),
            "{events:?}"
        );
        assert!(events.iter().any(|event| event == "error"), "{events:?}");
    }

    #[test]
    fn xhr_pump_delivers_sibling_events_after_a_throwing_handler() {
        let (hub, _requests, _cookies) = configured_hub(vec![
            response(200, &[], "first"),
            response(200, &[], "second"),
        ]);
        let mut runtime = RecordingRuntime::new();
        runtime
            .define_host_function(
                "xhr_boom",
                jawn_web_core::hardening::guard_host(Box::new(|_args| Err(JsError::new("boom")))),
            )
            .unwrap();
        let events = Arc::new(Mutex::new(Vec::<String>::new()));
        let captured = events.clone();
        runtime
            .define_host_function(
                "xhr_ok",
                jawn_web_core::hardening::guard_host(Box::new(move |args| {
                    if let Some(event) = args.first().and_then(JsValue::as_str) {
                        captured.lock().unwrap().push(event.to_string());
                    }
                    Ok(JsValue::Undefined)
                })),
            )
            .unwrap();
        let first = hub.create();
        hub.open(first, "GET", "/one").unwrap();
        hub.set_handler(first, "xhr_boom");
        hub.send_async(first, None, 100).unwrap();
        let second = hub.create();
        hub.open(second, "GET", "/two").unwrap();
        hub.set_handler(second, "xhr_ok");
        hub.send_async(second, None, 100).unwrap();
        let mut errors = Vec::new();
        let deadline = std::time::Instant::now() + std::time::Duration::from_secs(2);
        while hub.ready_state(first) != XhrReadyState::Done
            || hub.ready_state(second) != XhrReadyState::Done
        {
            assert!(
                std::time::Instant::now() < deadline,
                "XHR sibling requests did not finish"
            );
            if let Err(error) = hub.pump(&mut runtime, 64) {
                errors.push(error.message);
            }
            std::thread::sleep(std::time::Duration::from_millis(1));
        }
        assert!(
            errors.iter().any(|message| message.contains("boom")),
            "{errors:?}"
        );
        let events = events.lock().unwrap().clone();
        assert!(events.iter().any(|event| event == "load"), "{events:?}");
        assert_eq!(
            events.last().map(String::as_str),
            Some("loadend"),
            "{events:?}"
        );
        assert_eq!(hub.ready_state(second), XhrReadyState::Done);
    }

    fn probe_runtime() -> (RecordingRuntime, Arc<Mutex<Vec<String>>>) {
        let mut runtime = RecordingRuntime::new();
        let events = Arc::new(Mutex::new(Vec::<String>::new()));
        let captured = events.clone();
        runtime
            .define_host_function(
                "xhr_probe",
                jawn_web_core::hardening::guard_host(Box::new(move |args| {
                    if let Some(event) = args.first().and_then(JsValue::as_str) {
                        captured.lock().unwrap().push(event.to_string());
                    }
                    Ok(JsValue::Undefined)
                })),
            )
            .unwrap();
        (runtime, events)
    }

    #[test]
    fn xhr_async_timeout_fires_timeout_and_loadend_before_connect() {
        let (hub, requests, _cookies) =
            configured_hub(vec![response(200, &[], "ok")]);
        let (mut runtime, events) = probe_runtime();
        let id = hub.create();
        hub.open(id, "GET", "/slow").unwrap();
        hub.set_timeout(id, 50).unwrap();
        hub.set_handler(id, "xhr_probe");
        hub.send_async_at(id, None, 100, 1000).unwrap();
        hub.pump_at(&mut runtime, 4, 1050).unwrap();
        assert_eq!(hub.ready_state(id), XhrReadyState::Done);
        assert_eq!(hub.status(id), 0);
        assert_eq!(hub.error(id).as_deref(), Some("timeout"));
        assert!(requests.lock().unwrap().is_empty(), "no transport request after timeout");
        let events = events.lock().unwrap().clone();
        assert!(events.iter().any(|event| event == "timeout"), "{events:?}");
        assert_eq!(events.last().map(String::as_str), Some("loadend"));
        assert!(!events.iter().any(|event| event == "load"), "{events:?}");
        assert_eq!(hub.pump_at(&mut runtime, 4, 1200).unwrap(), 0);
    }

    #[test]
    fn xhr_async_timeout_stops_streaming_and_fires_timeout() {
        let (hub, _requests, _cookies) =
            configured_hub(vec![response(200, &[], "abcdefgh")]);
        let (mut runtime, events) = probe_runtime();
        let id = hub.create();
        hub.open(id, "GET", "/stream").unwrap();
        hub.set_timeout(id, 100).unwrap();
        hub.set_handler(id, "xhr_probe");
        hub.send_async_at(id, None, 100, 1000).unwrap();
        let deadline = std::time::Instant::now() + std::time::Duration::from_secs(2);
        while hub.ready_state(id) != XhrReadyState::HeadersReceived {
            assert!(
                std::time::Instant::now() < deadline,
                "XHR did not reach HeadersReceived"
            );
            hub.pump_at(&mut runtime, 2, 1050).unwrap();
            std::thread::sleep(std::time::Duration::from_millis(1));
        }
        assert_eq!(hub.ready_state(id), XhrReadyState::HeadersReceived);
        hub.pump_at(&mut runtime, 2, 1100).unwrap();
        assert_eq!(hub.ready_state(id), XhrReadyState::Done);
        assert_eq!(hub.status(id), 0);
        assert_eq!(hub.error(id).as_deref(), Some("timeout"));
        assert_eq!(hub.response_text(id), "");
        let events = events.lock().unwrap().clone();
        assert!(events.iter().any(|event| event == "timeout"), "{events:?}");
        assert_eq!(events.last().map(String::as_str), Some("loadend"));
        assert!(!events.iter().any(|event| event == "load"), "{events:?}");
        assert_eq!(hub.pump_at(&mut runtime, 2, 1200).unwrap(), 0);
    }

    #[test]
    fn xhr_response_type_validates_and_exposes_host_functions() {
        let (hub, _requests, _cookies) = configured_hub(vec![
            response(200, &[("content-type", "application/json")], "{\"ok\":true}"),
            response(200, &[("content-type", "application/json")], "{\"ok\":true}"),
        ]);
        let id = hub.create();
        hub.open(id, "GET", "/api").unwrap();
        assert_eq!(hub.response_type(id), "");
        assert!(hub.set_response_type(id, "bogus").is_err());
        hub.set_response_type(id, "json").unwrap();
        assert_eq!(hub.response_type(id), "json");
        let mut runtime = RecordingRuntime::new();
        hub.install_host_functions(&mut runtime).unwrap();
        assert!(runtime.evals[0].contains("_computeResponse"));
        assert!(runtime.evals[0].contains("responseType"));
        let host_id = runtime
            .call_global("__jawn_xhr_create", &[])
            .unwrap()
            .as_f64()
            .unwrap();
        runtime
            .call_global(
                "__jawn_xhr_open",
                &[host_id.into(), "GET".into(), "/api".into()],
            )
            .unwrap();
        runtime
            .call_global(
                "__jawn_xhr_set_response_type",
                &[host_id.into(), "json".into()],
            )
            .unwrap();
        assert_eq!(
            runtime
                .call_global("__jawn_xhr_response_type", &[host_id.into()])
                .unwrap(),
            JsValue::String("json".into())
        );
        runtime
            .call_global("__jawn_xhr_send", &[host_id.into(), "".into()])
            .unwrap();
        assert!(runtime
            .call_global(
                "__jawn_xhr_set_response_type",
                &[host_id.into(), "text".into()],
            )
            .is_err());
        hub.send(id, None, 100).unwrap();
        assert!(hub.set_response_type(id, "text").is_err());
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
        runtime
            .call_global(
                "__jawn_xhr_set_timeout",
                &[id.into(), 1500.0.into()],
            )
            .unwrap();
        runtime
            .call_global(
                "__jawn_xhr_set_with_credentials",
                &[id.into(), true.into()],
            )
            .unwrap();
        let request = hub.request(id as u32).unwrap();
        assert_eq!(request.timeout_ms(), 1500);
        assert!(request.with_credentials());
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

    #[test]
    fn override_mime_type_validates_state_and_reports_response_type() {
        let mut request = XmlHttpRequest::new();
        request.open("GET", "https://example.com/a");
        assert_eq!(request.override_mime_type(), None);
        request
            .set_override_mime_type("application/json; charset=utf-8")
            .unwrap();
        assert_eq!(
            request.override_mime_type(),
            Some("application/json; charset=utf-8")
        );
        assert_eq!(
            request.response_mime_type().as_deref(),
            Some("application/json; charset=utf-8")
        );
        assert!(request.set_override_mime_type("").is_err());
        assert!(request.set_override_mime_type("text/plain\r\nX: y").is_err());
        assert!(request.set_override_mime_type("t\u{00e9}xt/plain").is_err());

        let network = Network::with_transport(ScriptedTransport::new(vec![Ok(response(
            200,
            &[("content-type", "text/plain")],
            "hi",
        ))]));
        let cookies = CookieJar::new();
        let mut sent = XmlHttpRequest::new();
        sent.open("GET", "https://example.com/a");
        sent.send(&network, "https://example.com/", &cookies, None, 100)
            .unwrap();
        assert_eq!(sent.response_mime_type().as_deref(), Some("text/plain"));
        let error = sent.set_override_mime_type("text/html").unwrap_err();
        assert!(error.to_string().contains("after loading"), "{error}");
    }

    #[test]
    fn xhr_upload_and_override_mime_host_functions_cross_the_seam() {
        let hub = XhrHub::new();
        let mut runtime = RecordingRuntime::new();
        hub.install_host_functions(&mut runtime).unwrap();
        assert!(runtime
            .evals
            .iter()
            .any(|script| script.contains("XMLHttpRequestUpload")));
        assert!(runtime
            .evals
            .iter()
            .any(|script| script.contains("overrideMimeType")));
        let id = runtime
            .call_global("__jawn_xhr_create", &[])
            .unwrap()
            .as_f64()
            .unwrap();
        runtime
            .call_global(
                "__jawn_xhr_open",
                &[id.into(), "GET".into(), "https://example.com/a".into()],
            )
            .unwrap();
        runtime
            .call_global(
                "__jawn_xhr_override_mime_type",
                &[id.into(), "application/json".into()],
            )
            .unwrap();
        assert_eq!(
            runtime
                .call_global("__jawn_xhr_response_mime_type", &[id.into()])
                .unwrap(),
            JsValue::String("application/json".into())
        );
        assert_eq!(
            hub.override_mime_type(id as u32).as_deref(),
            Some("application/json")
        );
        assert!(runtime
            .call_global("__jawn_xhr_override_mime_type", &[id.into(), "".into()])
            .is_err());
    }

    #[test]
    fn xhr_binary_response_types_expose_base64_bytes() {
        let (hub, _requests, _cookies) = configured_hub(vec![response(
            200,
            &[("content-type", "application/octet-stream")],
            "hi!",
        )]);
        let mut runtime = RecordingRuntime::new();
        hub.install_host_functions(&mut runtime).unwrap();
        let shim = runtime.evals[0].clone();
        assert!(shim.contains("arraybuffer"));
        assert!(shim.contains("__jawn_xhr_response_b64"));
        let id = runtime.call_global("__jawn_xhr_create", &[]).unwrap();
        let id = id.as_f64().unwrap();
        runtime
            .call_global(
                "__jawn_xhr_open",
                &[id.into(), "GET".into(), "/bin".into()],
            )
            .unwrap();
        runtime
            .call_global(
                "__jawn_xhr_set_response_type",
                &[id.into(), "arraybuffer".into()],
            )
            .unwrap();
        runtime
            .call_global("__jawn_xhr_send", &[id.into(), "".into()])
            .unwrap();
        assert_eq!(
            runtime
                .call_global("__jawn_xhr_response_b64", &[id.into()])
                .unwrap(),
            JsValue::String("aGkh".into())
        );
        assert_eq!(
            hub.response_bytes(id as u32).unwrap(),
            b"hi!".to_vec()
        );
        let error = runtime
            .call_global("__jawn_xhr_response_b64", &[999.0.into()])
            .unwrap_err();
        assert!(
            error.message.contains("unknown XMLHttpRequest"),
            "{}",
            error.message
        );
    }
}
