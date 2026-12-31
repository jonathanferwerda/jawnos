//! Networking and fetch for `jawn-web` (A5).
//!
//! The engine owns the request policy â URL resolution, headers, cookie
//! attachment/storage, redirects, credentials and a CORS response check â and
//! hands the wire exchange to a `Transport`. The default build carries a
//! plain-HTTP `TcpTransport`; the optional `native-tls` feature adds
//! `NativeTlsTransport` for `https://`, and platform sockets plug in behind the
//! same trait. `HttpCache` supplies fresh entries and `304` revalidation.
//! `HttpRequest::to_http1` and `HttpResponse::parse_http1` implement the
//! HTTP/1.1 wire format (Content-Length and chunked bodies). `gzip` and
//! `deflate` response bodies are decoded by `net/content_encoding.rs` before
//! the page, cache or download manager see them. Host functions `__jawn_fetch*`
//! plus `FETCH_SHIM_JS` expose a basic `fetch` to page script through the
//! `JsRuntime` seam.

pub(crate) mod content_encoding;

use std::collections::{BTreeMap, VecDeque};
use std::fmt;
use std::io::{Read, Write};
use std::net::TcpStream;
use std::sync::{Arc, Mutex, MutexGuard};
use std::time::{Duration, SystemTime, UNIX_EPOCH};

use crate::cache::{CacheLookup, HttpCache};
use crate::csp::{parse_report_to, ContentSecurityPolicy, CspReportLog, CspViolation, ReportToGroup};
use jawn_web_core::runtime::{JsError, JsRuntime, JsValue};
use crate::storage::{parse_origin, CookieJar, Origin};
use crate::trust::TrustPolicy;

/// Maximum number of redirects a `fetch` follows.
pub const MAX_REDIRECTS: usize = 20;

/// Maximum response size the plain-HTTP transport buffers (headers + body).
pub const MAX_RESPONSE_BYTES: usize = 64 * 1024 * 1024;

/// The `Accept-Encoding` value the engine advertises on every fetch; the
/// encodings in this list are decoded before page script sees a body.
pub const ACCEPT_ENCODING: &str = "gzip, deflate";

/// Largest `Retry-After` cooldown the engine will honour, in seconds (a day).
pub const MAX_RETRY_AFTER_SECONDS: u64 = 86_400;

/// Parse a `Content-Range: bytes <start>-<end>/<total|*>` value into
/// `(start, end_inclusive, total_maybe)`.
pub fn parse_content_range(value: &str) -> Option<(u64, u64, Option<u64>)> {
    let rest = value.trim().strip_prefix("bytes ")?.trim();
    let (range, total) = rest.split_once('/')?;
    let (start, end) = range.split_once('-')?;
    let start: u64 = start.trim().parse().ok()?;
    let end: u64 = end.trim().parse().ok()?;
    if end < start {
        return None;
    }
    let total = match total.trim() {
        "*" => None,
        other => Some(other.parse::<u64>().ok()?),
    };
    Some((start, end, total))
}

/// Build a `Range` header value for byte offsets `start..=end` (or `start-`
/// when `end` is `None`).
pub fn range_header(start: u64, end: Option<u64>) -> String {
    match end {
        Some(end) => format!("bytes={start}-{end}"),
        None => format!("bytes={start}-"),
    }
}

/// Parse a `Retry-After` value (delay-seconds or an HTTP date) into Unix
/// seconds at or after `now`. Out-of-range or malformed values return `None`.
pub fn parse_retry_after(value: &str, now: u64) -> Option<u64> {
    let value = value.trim();
    if value.is_empty() {
        return None;
    }
    if let Ok(seconds) = value.parse::<u64>() {
        return Some(now.saturating_add(seconds.min(MAX_RETRY_AFTER_SECONDS)));
    }
    let at = crate::cache::parse_http_date(value)?;
    if at <= now {
        return None;
    }
    Some(now.saturating_add((at - now).min(MAX_RETRY_AFTER_SECONDS)))
}

/// JavaScript that installs a basic `fetch` returning an immediately resolved
/// response object over the `__jawn_fetch*` host functions.
pub const FETCH_SHIM_JS: &str = r#"
(function () {
  function normalizeHeaders(init) {
    var out = [];
    if (!init) { return out; }
    if (typeof init === "object" && !Array.isArray(init) && typeof init.forEach === "function") {
      init.forEach(function (value, name) { out.push([String(name), String(value)]); });
      return out;
    }
    if (Array.isArray(init)) {
      for (var i = 0; i < init.length; i++) {
        out.push([String(init[i][0]), String(init[i][1])]);
      }
      return out;
    }
    if (typeof init === "object") {
      var keys = Object.keys(init);
      for (var k = 0; k < keys.length; k++) {
        out.push([String(keys[k]), String(init[keys[k]])]);
      }
    }
    return out;
  }
  function Headers(init) {
    this._entries = [];
    var pairs = normalizeHeaders(init);
    for (var i = 0; i < pairs.length; i++) { this.append(pairs[i][0], pairs[i][1]); }
  }
  Headers.prototype._find = function (name) {
    var lower = String(name).toLowerCase();
    var found = [];
    for (var i = 0; i < this._entries.length; i++) {
      if (this._entries[i][0] === lower) { found.push(this._entries[i]); }
    }
    return found;
  };
  Headers.prototype.get = function (name) {
    var found = this._find(name);
    if (!found.length) { return null; }
    var values = [];
    for (var i = 0; i < found.length; i++) { values.push(found[i][1]); }
    return values.join(", ");
  };
  Headers.prototype.has = function (name) { return this._find(name).length > 0; };
  Headers.prototype.set = function (name, value) {
    var lower = String(name).toLowerCase();
    var kept = [];
    for (var i = 0; i < this._entries.length; i++) {
      if (this._entries[i][0] !== lower) { kept.push(this._entries[i]); }
    }
    kept.push([lower, String(value)]);
    this._entries = kept;
  };
  Headers.prototype.append = function (name, value) {
    this._entries.push([String(name).toLowerCase(), String(value)]);
  };
  Headers.prototype.delete = function (name) {
    var lower = String(name).toLowerCase();
    this._entries = this._entries.filter(function (pair) { return pair[0] !== lower; });
  };
  Headers.prototype.forEach = function (callback, thisArg) {
    for (var i = 0; i < this._entries.length; i++) {
      callback.call(thisArg, this._entries[i][1], this._entries[i][0], this);
    }
  };
  Headers.prototype.entries = function () { return this._entries.slice(); };
  Headers.prototype.keys = function () {
    return this._entries.map(function (pair) { return pair[0]; });
  };
  Headers.prototype.values = function () {
    return this._entries.map(function (pair) { return pair[1]; });
  };
  function responseHeaders() {
    var headers = new Headers();
    var lines = String(__jawn_fetch_header_lines() || "").split("\n");
    for (var i = 0; i < lines.length; i++) {
      var line = lines[i];
      if (!line) { continue; }
      var at = line.indexOf(": ");
      if (at > 0) { headers.append(line.substring(0, at), line.substring(at + 2)); }
    }
    return headers;
  }
  function bytesFromBase64(text) {
    var B64 = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
    var clean = String(text || "").replace(/[^A-Za-z0-9+/=]/g, "");
    var out = [];
    for (var i = 0; i + 3 < clean.length; i += 4) {
      var c0 = B64.indexOf(clean.charAt(i));
      var c1 = B64.indexOf(clean.charAt(i + 1));
      var c2 = clean.charAt(i + 2) === "=" ? 0 : B64.indexOf(clean.charAt(i + 2));
      var c3 = clean.charAt(i + 3) === "=" ? 0 : B64.indexOf(clean.charAt(i + 3));
      if (c0 < 0 || c1 < 0 || c2 < 0 || c3 < 0) { return []; }
      var combined = (c0 << 18) | (c1 << 12) | (c2 << 6) | c3;
      out.push((combined >> 16) & 255);
      if (clean.charAt(i + 2) !== "=") { out.push((combined >> 8) & 255); }
      if (clean.charAt(i + 3) !== "=") { out.push(combined & 255); }
    }
    return out;
  }
  function responseObject(status, text, url, bodyBase64) {
    var headers = responseHeaders();
    var used = false;
    var encoded = bodyBase64 === undefined || bodyBase64 === null ? "" : String(bodyBase64);
    function bytes() {
      used = true;
      return bytesFromBase64(encoded);
    }
    return {
      ok: status >= 200 && status < 300,
      status: status,
      statusText: String(__jawn_fetch_status_text() || ""),
      url: url,
      type: "basic",
      redirected: false,
      headers: headers,
      get bodyUsed() { return used; },
      text: function () { used = true; return Promise.resolve(text); },
      json: function () { used = true; return Promise.resolve(JSON.parse(text)); },
      arrayBuffer: function () {
        var raw = bytes();
        if (typeof Uint8Array !== "undefined") {
          var view = new Uint8Array(raw.length);
          for (var i = 0; i < raw.length; i++) { view[i] = raw[i]; }
          return Promise.resolve(view.buffer);
        }
        return Promise.resolve(raw);
      },
      blob: function () {
        var raw = bytes();
        var type = String(headers.get("content-type") || "");
        if (typeof Blob !== "undefined") {
          return Promise.resolve(new Blob([ raw ], { type: type }));
        }
        return Promise.resolve({
          size: raw.length,
          type: type,
          arrayBuffer: function () {
            var view = new Uint8Array(raw.length);
            for (var i = 0; i < raw.length; i++) { view[i] = raw[i]; }
            return Promise.resolve(view.buffer);
          }
        });
      },
      clone: function () { return responseObject(status, text, url, encoded); }
    };
  }
  globalThis.Headers = Headers;
  function utf8Bytes(text) {
    var out = [];
    for (var i = 0; i < text.length; i++) {
      var code = text.charCodeAt(i);
      if (code < 128) {
        out.push(code);
      } else if (code < 2048) {
        out.push(192 | (code >> 6), 128 | (code & 63));
      } else {
        out.push(224 | (code >> 12), 128 | ((code >> 6) & 63), 128 | (code & 63));
      }
    }
    return out;
  }
  function Request(input, options) {
    options = options || {};
    var base = (input !== null && typeof input === "object" && input.url !== undefined) ? input : null;
    this.url = base ? String(base.url) : String(input);
    this.method = String(options.method !== undefined ? options.method
      : (base && base.method) || "GET").toUpperCase();
    this.headers = new Headers(options.headers !== undefined
      ? options.headers : (base && base.headers));
    this.body = options.body !== undefined ? options.body
      : (base && base.body !== undefined ? base.body : null);
    this.credentials = String(options.credentials !== undefined ? options.credentials
      : (base && base.credentials) || "same-origin");
    this.mode = String(options.mode !== undefined ? options.mode
      : (base && base.mode) || "cors");
    this.redirect = String(options.redirect !== undefined ? options.redirect
      : (base && base.redirect) || "follow");
    this.cache = String(options.cache !== undefined ? options.cache
      : (base && base.cache) || "default");
    this.referrer = options.referrer !== undefined ? options.referrer
      : (base ? base.referrer : undefined);
    this.referrerPolicy = options.referrerPolicy !== undefined ? options.referrerPolicy
      : (base ? base.referrerPolicy : undefined);
    this.signal = options.signal !== undefined ? options.signal
      : (base ? base.signal : null);
  }
  Request.prototype.clone = function () { return new Request(this); };
  function Response(body, init) {
    init = init || {};
    this.status = init.status === undefined ? 200 : Number(init.status);
    this.statusText = init.statusText === undefined ? "" : String(init.statusText);
    this.ok = this.status >= 200 && this.status < 300;
    this.headers = new Headers(init.headers);
    this.url = init.url === undefined ? "" : String(init.url);
    this.type = "default";
    this.redirected = false;
    this._body = body === undefined || body === null ? "" : String(body);
    this._used = false;
  }
  Object.defineProperty(Response.prototype, "bodyUsed", {
    get: function () { return this._used; }
  });
  Response.prototype.text = function () {
    this._used = true;
    return Promise.resolve(this._body);
  };
  Response.prototype.json = function () {
    this._used = true;
    return Promise.resolve(JSON.parse(this._body));
  };
  Response.prototype.arrayBuffer = function () {
    this._used = true;
    var raw = utf8Bytes(this._body);
    if (typeof Uint8Array !== "undefined") {
      var view = new Uint8Array(raw.length);
      for (var i = 0; i < raw.length; i++) { view[i] = raw[i]; }
      return Promise.resolve(view.buffer);
    }
    return Promise.resolve(raw);
  };
  Response.prototype.blob = function () {
    this._used = true;
    var raw = utf8Bytes(this._body);
    var type = String(this.headers.get("content-type") || "");
    if (typeof Blob !== "undefined") {
      return Promise.resolve(new Blob([ raw ], { type: type }));
    }
    return Promise.resolve({
      size: raw.length,
      type: type,
      arrayBuffer: function () {
        var view = new Uint8Array(raw.length);
        for (var i = 0; i < raw.length; i++) { view[i] = raw[i]; }
        return Promise.resolve(view.buffer);
      }
    });
  };
  Response.prototype.clone = function () {
    return new Response(this._body, {
      status: this.status,
      statusText: this.statusText,
      headers: this.headers,
      url: this.url
    });
  };
  globalThis.Request = Request;
  globalThis.Response = Response;
  function AbortSignal(controller) {
    this.aborted = false;
    this.reason = undefined;
    this.onabort = null;
    this._listeners = [];
    this._controller = controller;
  }
  AbortSignal.prototype.addEventListener = function (type, fn) {
    if (type === "abort" && typeof fn === "function") { this._listeners.push(fn); }
  };
  AbortSignal.prototype.removeEventListener = function (type, fn) {
    if (type !== "abort") { return; }
    var index = this._listeners.indexOf(fn);
    if (index >= 0) { this._listeners.splice(index, 1); }
  };
  AbortSignal.prototype.throwIfAborted = function () {
    if (this.aborted) { throw this.reason || abortError(); }
  };
  AbortSignal.prototype._abort = function (reason) {
    if (this.aborted) { return; }
    this.aborted = true;
    this.reason = reason === undefined ? abortError() : reason;
    var event = { type: "abort", target: this, currentTarget: this };
    if (typeof this.onabort === "function") { this.onabort.call(this, event); }
    for (var i = 0; i < this._listeners.length; i++) { this._listeners[i].call(this, event); }
  };
  function abortError() {
    var error = new Error("The operation was aborted.");
    error.name = "AbortError";
    return error;
  }
  function AbortController() {
    this.signal = new AbortSignal(this);
  }
  AbortController.prototype.abort = function (reason) {
    this.signal._abort(reason);
  };
  globalThis.AbortController = AbortController;
  globalThis.AbortSignal = AbortSignal;
  function fetchOptions(options) {
    var credentials = options.credentials === undefined ? "same-origin" : String(options.credentials);
    if (credentials !== "omit" && credentials !== "same-origin" && credentials !== "include") {
      throw new Error("invalid fetch credentials: " + credentials);
    }
    var mode = options.mode === undefined ? "cors" : String(options.mode);
    if (mode !== "cors" && mode !== "no-cors" && mode !== "same-origin") {
      throw new Error("invalid fetch mode: " + mode);
    }
    var redirect = options.redirect === undefined ? "follow" : String(options.redirect);
    if (redirect !== "follow" && redirect !== "error" && redirect !== "manual") {
      throw new Error("invalid fetch redirect: " + redirect);
    }
    var cache = options.cache === undefined ? "default" : String(options.cache);
    if (cache !== "default" && cache !== "no-store" && cache !== "reload"
        && cache !== "no-cache" && cache !== "force-cache" && cache !== "only-if-cached") {
      throw new Error("invalid fetch cache: " + cache);
    }
    if (options.signal !== undefined && options.signal !== null) {
      if (typeof options.signal !== "object" || typeof options.signal.aborted !== "boolean") {
        throw new Error("fetch signal must be an AbortSignal");
      }
      if (options.signal.aborted) {
        throw options.signal.reason || abortError();
      }
    }
    var referrer = (options.referrer === undefined || options.referrer === null)
      ? null
      : String(options.referrer);
    var referrerPolicy = (options.referrerPolicy === undefined || options.referrerPolicy === null)
      ? null
      : String(options.referrerPolicy);
    return [ credentials, mode, redirect, referrer, referrerPolicy, cache ];
  }
  globalThis.fetch = function (input, options) {
    options = options || {};
    var base = (input !== null && typeof input === "object" && input.url !== undefined) ? input : null;
    var target = base ? String(base.url) : String(input);
    var methodSource = options.method !== undefined ? options.method
      : (base && base.method) || "GET";
    var method = String(methodSource).toUpperCase();
    var bodySource = options.body !== undefined ? options.body
      : (base && base.body !== undefined ? base.body : null);
    var body = (bodySource === undefined || bodySource === null) ? "" : String(bodySource);
    var headersSource = options.headers !== undefined ? options.headers
      : (base && base.headers);
    var settings = {};
    if (base) {
      settings.credentials = base.credentials;
      settings.mode = base.mode;
      settings.redirect = base.redirect;
      settings.cache = base.cache;
      settings.referrer = base.referrer;
      settings.referrerPolicy = base.referrerPolicy;
      settings.signal = base.signal;
    }
    if (options.credentials !== undefined) { settings.credentials = options.credentials; }
    if (options.mode !== undefined) { settings.mode = options.mode; }
    if (options.redirect !== undefined) { settings.redirect = options.redirect; }
    if (options.cache !== undefined) { settings.cache = options.cache; }
    if (options.referrer !== undefined) { settings.referrer = options.referrer; }
    if (options.referrerPolicy !== undefined) { settings.referrerPolicy = options.referrerPolicy; }
    if (options.signal !== undefined) { settings.signal = options.signal; }
    try {
      var selected = fetchOptions(settings);
      __jawn_fetch_clear_headers();
      var headers = normalizeHeaders(headersSource);
      for (var i = 0; i < headers.length; i++) {
        if (!__jawn_fetch_set_header(headers[i][0], headers[i][1])) {
          throw new Error("refused request header " + headers[i][0]);
        }
      }
      var status = __jawn_fetch(method, target, body, selected[0], selected[1], selected[2], selected[3], selected[4], selected[5]);
      return Promise.resolve(responseObject(status, String(__jawn_fetch_body()), String(__jawn_fetch_url()), String(__jawn_fetch_body_b64())));
    } catch (error) {
      __jawn_fetch_clear_headers();
      return Promise.reject(error);
    }
  };
  if (typeof globalThis.navigator === "undefined" || globalThis.navigator === null) {
    globalThis.navigator = {};
  }
  var sendBeaconFn = function (url, data) {
    var payload = (data === undefined || data === null) ? "" : String(data);
    try {
      return !!__jawn_send_beacon(String(url), payload);
    } catch (error) {
      return false;
    }
  };
  var nav = globalThis.navigator;
  if (!nav.sendBeacon) { nav.sendBeacon = sendBeaconFn; }
  // Keep sendBeacon when a later shim (the DOM shim) replaces navigator.
  try {
    Object.defineProperty(globalThis, "navigator", {
      get: function () { return nav; },
      set: function (value) {
        nav = (value === undefined || value === null) ? {} : value;
        if (!nav.sendBeacon) { nav.sendBeacon = sendBeaconFn; }
      },
      enumerable: true,
      configurable: true
    });
  } catch (error) {
    if (!nav.sendBeacon) { nav.sendBeacon = sendBeaconFn; }
  }
})();
"#;

fn now_seconds() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|elapsed| elapsed.as_secs())
        .unwrap_or(0)
}

/// Case-insensitive HTTP headers, preserving original order and duplicate
/// values (`Set-Cookie`).
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct HeaderMap {
    entries: Vec<(String, String)>,
}

impl HeaderMap {
    pub fn new() -> HeaderMap {
        HeaderMap::default()
    }

    pub fn insert(&mut self, name: &str, value: &str) {
        self.entries
            .retain(|(key, _)| !key.eq_ignore_ascii_case(name));
        self.entries
            .push((name.to_string(), value.to_string()));
    }

    pub fn append(&mut self, name: &str, value: &str) {
        self.entries
            .push((name.to_string(), value.to_string()));
    }

    pub fn get(&self, name: &str) -> Option<&str> {
        self.entries
            .iter()
            .find(|(key, _)| key.eq_ignore_ascii_case(name))
            .map(|(_, value)| value.as_str())
    }

    pub fn get_all(&self, name: &str) -> Vec<&str> {
        self.entries
            .iter()
            .filter(|(key, _)| key.eq_ignore_ascii_case(name))
            .map(|(_, value)| value.as_str())
            .collect()
    }

    pub fn contains(&self, name: &str) -> bool {
        self.get(name).is_some()
    }

    pub fn remove(&mut self, name: &str) {
        self.entries
            .retain(|(key, _)| !key.eq_ignore_ascii_case(name));
    }

    pub fn iter(&self) -> impl Iterator<Item = (&str, &str)> {
        self.entries
            .iter()
            .map(|(name, value)| (name.as_str(), value.as_str()))
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Credentials {
    Omit,
    SameOrigin,
    Include,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum RequestMode {
    Cors,
    NoCors,
    SameOrigin,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum RedirectMode {
    Follow,
    Error,
    Manual,
}

/// The fetch `cache` option, mapped onto the engine's HTTP cache directives.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub enum RequestCache {
    #[default]
    Default,
    NoStore,
    Reload,
    NoCache,
    ForceCache,
    OnlyIfCached,
}

impl RequestCache {
    pub fn parse(value: &str) -> Option<RequestCache> {
        match value.trim().to_ascii_lowercase().as_str() {
            "default" => Some(RequestCache::Default),
            "no-store" => Some(RequestCache::NoStore),
            "reload" => Some(RequestCache::Reload),
            "no-cache" => Some(RequestCache::NoCache),
            "force-cache" => Some(RequestCache::ForceCache),
            "only-if-cached" => Some(RequestCache::OnlyIfCached),
            _ => None,
        }
    }

    pub fn as_str(self) -> &'static str {
        match self {
            RequestCache::Default => "default",
            RequestCache::NoStore => "no-store",
            RequestCache::Reload => "reload",
            RequestCache::NoCache => "no-cache",
            RequestCache::ForceCache => "force-cache",
            RequestCache::OnlyIfCached => "only-if-cached",
        }
    }
}

/// Options for one `fetch` call.
#[derive(Clone, Debug)]
pub struct RequestInit {
    pub method: String,
    pub headers: HeaderMap,
    pub body: Option<Vec<u8>>,
    pub credentials: Credentials,
    pub mode: RequestMode,
    pub redirect: RedirectMode,
    /// True for a top-level document navigation; a cross-site `SameSite=Lax`
    /// cookie rides only on those (and only for safe methods).
    pub top_level_navigation: bool,
    /// Explicit referrer source; `None` means the page URL, `Some("")`
    /// suppresses the `Referer` header.
    pub referrer: Option<String>,
    /// Which `Referer` value the request sends.
    pub referrer_policy: ReferrerPolicy,
    /// The fetch `cache` mode (default, no-store, reload, no-cache, force-cache or only-if-cached).
    pub cache: RequestCache,
}

impl Default for RequestInit {
    fn default() -> RequestInit {
        RequestInit {
            method: "GET".to_string(),
            headers: HeaderMap::new(),
            body: None,
            credentials: Credentials::SameOrigin,
            mode: RequestMode::Cors,
            redirect: RedirectMode::Follow,
            top_level_navigation: false,
            referrer: None,
            referrer_policy: ReferrerPolicy::StrictOriginWhenCrossOrigin,
            cache: RequestCache::Default,
        }
    }
}

/// How much of the page URL the engine sends as `Referer`.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub enum ReferrerPolicy {
    NoReferrer,
    NoReferrerWhenDowngrade,
    Origin,
    StrictOrigin,
    OriginWhenCrossOrigin,
    #[default]
    StrictOriginWhenCrossOrigin,
    UnsafeUrl,
}

impl ReferrerPolicy {
    /// Parse a `Referrer-Policy` token; unknown tokens return `None`.
    pub fn parse(value: &str) -> Option<ReferrerPolicy> {
        let value = value.trim().to_ascii_lowercase();
        Some(match value.as_str() {
            "no-referrer" => ReferrerPolicy::NoReferrer,
            "no-referrer-when-downgrade" => ReferrerPolicy::NoReferrerWhenDowngrade,
            "origin" => ReferrerPolicy::Origin,
            "strict-origin" => ReferrerPolicy::StrictOrigin,
            "origin-when-cross-origin" => ReferrerPolicy::OriginWhenCrossOrigin,
            "strict-origin-when-cross-origin" => ReferrerPolicy::StrictOriginWhenCrossOrigin,
            "unsafe-url" => ReferrerPolicy::UnsafeUrl,
            _ => return None,
        })
    }

    pub fn as_str(self) -> &'static str {
        match self {
            ReferrerPolicy::NoReferrer => "no-referrer",
            ReferrerPolicy::NoReferrerWhenDowngrade => "no-referrer-when-downgrade",
            ReferrerPolicy::Origin => "origin",
            ReferrerPolicy::StrictOrigin => "strict-origin",
            ReferrerPolicy::OriginWhenCrossOrigin => "origin-when-cross-origin",
            ReferrerPolicy::StrictOriginWhenCrossOrigin => "strict-origin-when-cross-origin",
            ReferrerPolicy::UnsafeUrl => "unsafe-url",
        }
    }

    /// The `Referer` value for a request from `page_url` to `target_url`
    /// (fragments dropped), or `None` when the policy suppresses it.
    pub fn referer_for(self, page_url: &str, target_url: &str) -> Option<String> {
        if self == ReferrerPolicy::NoReferrer {
            return None;
        }
        let page = parse_origin(page_url)?;
        let target = parse_origin(target_url)?;
        let downgrade = page.scheme == "https" && target.scheme == "http";
        let cross_origin = page != target;
        let send_origin = |policy_target: bool| {
            if policy_target {
                Some(strip_fragment(page_url))
            } else {
                Some(page.as_string())
            }
        };
        match self {
            ReferrerPolicy::NoReferrer => None,
            ReferrerPolicy::NoReferrerWhenDowngrade => {
                if downgrade {
                    None
                } else {
                    Some(strip_fragment(page_url))
                }
            }
            ReferrerPolicy::Origin => send_origin(false),
            ReferrerPolicy::StrictOrigin => {
                if downgrade {
                    None
                } else {
                    send_origin(false)
                }
            }
            ReferrerPolicy::OriginWhenCrossOrigin => send_origin(!cross_origin),
            ReferrerPolicy::StrictOriginWhenCrossOrigin => {
                if downgrade {
                    None
                } else {
                    send_origin(!cross_origin)
                }
            }
            ReferrerPolicy::UnsafeUrl => Some(strip_fragment(page_url)),
        }
    }
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct HttpRequest {
    pub method: String,
    pub url: String,
    pub headers: HeaderMap,
    pub body: Vec<u8>,
}

impl HttpRequest {
    /// Serialize an HTTP/1.1 request (`Connection: close`), adding `Host` and
    /// `Content-Length` when absent.
    pub fn to_http1(&self) -> Result<Vec<u8>, NetError> {
        self.to_http1_with_target(request_target(&self.url))
    }

    /// Serialize an HTTP/1.1 request in absolute-form for a plain-HTTP proxy.
    pub fn to_proxy_http1(&self) -> Result<Vec<u8>, NetError> {
        let origin =
            parse_origin(&self.url).ok_or_else(|| NetError::InvalidUrl(self.url.clone()))?;
        if origin.scheme != "http" {
            return Err(NetError::Http(format!(
                "HTTP proxy CONNECT for {}:// is not supported",
                origin.scheme
            )));
        }
        self.to_http1_with_target(strip_fragment(&self.url))
    }

    fn to_http1_with_target(&self, target: String) -> Result<Vec<u8>, NetError> {
        let origin =
            parse_origin(&self.url).ok_or_else(|| NetError::InvalidUrl(self.url.clone()))?;
        let method = self.method.to_ascii_uppercase();
        if !is_http_token(&method) {
            return Err(NetError::Http(format!(
                "invalid HTTP method: {:?}",
                self.method
            )));
        }
        if target.bytes().any(|byte| byte < 0x20 || byte == 0x7f) {
            return Err(NetError::Http(
                "request target contains control characters".to_string(),
            ));
        }
        let mut headers = self.headers.clone();
        if !headers.contains("host") {
            let host = match origin.port {
                Some(port) => format!("{}:{port}", origin.host),
                None => origin.host.clone(),
            };
            headers.insert("Host", &host);
        }
        if !headers.contains("connection") {
            headers.insert("Connection", "close");
        }
        let body_allowed = !matches!(
            method.as_str(),
            "GET" | "HEAD" | "DELETE" | "OPTIONS" | "TRACE"
        );
        if (!self.body.is_empty() || body_allowed) && !headers.contains("content-length") {
            headers.insert("Content-Length", &self.body.len().to_string());
        }
        for (name, value) in headers.iter() {
            if !is_http_token(name) {
                return Err(NetError::Http(format!(
                    "invalid HTTP header name: {name:?}"
                )));
            }
            if value.bytes().any(|byte| byte == b'\r' || byte == b'\n') {
                return Err(NetError::Http(format!(
                    "header {name:?} value contains CR/LF"
                )));
            }
        }
        let mut out = Vec::new();
        out.extend_from_slice(format!("{method} {target} HTTP/1.1\r\n").as_bytes());
        for (name, value) in headers.iter() {
            out.extend_from_slice(name.as_bytes());
            out.extend_from_slice(b": ");
            out.extend_from_slice(value.as_bytes());
            out.extend_from_slice(b"\r\n");
        }
        out.extend_from_slice(b"\r\n");
        out.extend_from_slice(&self.body);
        Ok(out)
    }
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct HttpResponse {
    pub status: u16,
    pub status_text: String,
    pub headers: HeaderMap,
    pub body: Vec<u8>,
    /// The final URL after any redirects.
    pub url: String,
    /// True when the response was served from the HTTP cache.
    pub from_cache: bool,
}

impl HttpResponse {
    /// Parse an HTTP/1.1 response (or the status/headers of a raw response);
    /// supports `Content-Length` and `Transfer-Encoding: chunked`.
    pub fn parse_http1(bytes: &[u8], url: &str) -> Result<HttpResponse, NetError> {
        let header_end = find_bytes(bytes, b"\r\n\r\n")
            .ok_or_else(|| NetError::Http("response headers lack a terminator".to_string()))?;
        let head = std::str::from_utf8(&bytes[..header_end])
            .map_err(|_| NetError::Http("response headers are not UTF-8".to_string()))?;
        let mut lines = head.split("\r\n");
        let status_line = lines
            .next()
            .ok_or_else(|| NetError::Http("missing status line".to_string()))?;
        let mut parts = status_line.splitn(3, ' ');
        let version = parts.next().unwrap_or("");
        if !version.starts_with("HTTP/") {
            return Err(NetError::Http(format!("bad status line: {status_line:?}")));
        }
        let status: u16 = parts
            .next()
            .and_then(|value| value.parse().ok())
            .ok_or_else(|| NetError::Http(format!("bad status code: {status_line:?}")))?;
        let status_text = parts.next().unwrap_or("").to_string();
        let mut headers = HeaderMap::new();
        for line in lines {
            if line.is_empty() {
                continue;
            }
            let (name, value) = line
                .split_once(':')
                .ok_or_else(|| NetError::Http(format!("malformed header: {line:?}")))?;
            headers.append(name.trim(), value.trim());
        }
        let raw_body = &bytes[header_end + 4..];
        let body = if headers
            .get("transfer-encoding")
            .map(|value| value.to_ascii_lowercase().contains("chunked"))
            .unwrap_or(false)
        {
            decode_chunked(raw_body)?
        } else if let Some(length) = headers.get("content-length") {
            let length: usize = length
                .trim()
                .parse()
                .map_err(|_| NetError::Http(format!("bad Content-Length: {length:?}")))?;
            if raw_body.len() < length {
                return Err(NetError::Http("response body is truncated".to_string()));
            }
            raw_body[..length].to_vec()
        } else {
            raw_body.to_vec()
        };
        Ok(HttpResponse {
            status,
            status_text,
            headers,
            body,
            url: url.to_string(),
            from_cache: false,
        })
    }

    pub fn is_ok(&self) -> bool {
        (200..300).contains(&self.status)
    }

    pub fn is_redirect(&self) -> bool {
        matches!(self.status, 301 | 302 | 303 | 307 | 308)
    }

    pub fn redirect_location(&self) -> Option<&str> {
        self.headers.get("location")
    }

    pub fn header(&self, name: &str) -> Option<&str> {
        self.headers.get(name)
    }

    pub fn text(&self) -> String {
        String::from_utf8_lossy(&self.body).into_owned()
    }
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum NetError {
    InvalidUrl(String),
    UnsupportedScheme(String),
    SameOriginViolation { from: String, to: String },
    CorsBlocked { origin: String, url: String },
    CspBlocked { directive: String, url: String },
    MixedContent { page: String, target: String },
    PreflightBlocked { origin: String, url: String, reason: String },
    Redirect(String),
    TooManyRedirects(String),
    ContentEncoding(String),
    Throttled { origin: String, until: u64 },
    Transport(String),
    Http(String),
}

impl fmt::Display for NetError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            NetError::InvalidUrl(url) => write!(f, "invalid URL: {url}"),
            NetError::UnsupportedScheme(scheme) => {
                write!(f, "unsupported URL scheme: {scheme}")
            }
            NetError::SameOriginViolation { from, to } => {
                write!(f, "same-origin request from {from} to {to} was blocked")
            }
            NetError::CorsBlocked { origin, url } => {
                write!(f, "CORS blocked {url} for origin {origin}")
            }
            NetError::MixedContent { page, target } => {
                write!(f, "mixed content blocked: {page} loaded {target} insecurely")
            }
            NetError::CspBlocked { directive, url } => {
                write!(f, "Content Security Policy blocked {directive} for {url}")
            }
            NetError::PreflightBlocked {
                origin,
                url,
                reason,
            } => write!(f, "CORS preflight blocked {url} for origin {origin}: {reason}"),
            NetError::Redirect(url) => write!(f, "redirect refused for {url}"),
            NetError::TooManyRedirects(url) => {
                write!(f, "more than {MAX_REDIRECTS} redirects fetching {url}")
            }
            NetError::ContentEncoding(message) => {
                write!(f, "content encoding error: {message}")
            }
            NetError::Throttled { origin, until } => {
                write!(f, "{origin} asked for a retry after {until} (Retry-After cooldown)")
            }
            NetError::Transport(message) => write!(f, "transport error: {message}"),
            NetError::Http(message) => write!(f, "HTTP error: {message}"),
        }
    }
}

impl std::error::Error for NetError {}

/// The wire exchange seam: a host supplies TCP, TLS or platform sockets here.
pub trait Transport: Send {
    fn send(&mut self, request: &HttpRequest) -> Result<HttpResponse, NetError>;

    /// Send a request and hand response body bytes to `on_chunk`; transports
    /// that can stream override this, others deliver the buffered body once.
    fn send_stream(
        &mut self,
        request: &HttpRequest,
        on_chunk: &mut dyn FnMut(&[u8]),
    ) -> Result<HttpResponse, NetError> {
        let response = self.send(request)?;
        if !response.body.is_empty() {
            on_chunk(&response.body);
        }
        Ok(response)
    }
}

/// The default transport when no host socket layer is installed.
#[derive(Clone, Copy, Debug, Default)]
pub struct OfflineTransport;

impl Transport for OfflineTransport {
    fn send(&mut self, _request: &HttpRequest) -> Result<HttpResponse, NetError> {
        Err(NetError::Transport(
            "no network transport installed".to_string(),
        ))
    }
}

/// A plain-HTTP/1.1 transport over `std::net::TcpStream`. HTTPS needs a
/// TLS-capable host transport behind the same trait.
#[derive(Clone, Copy, Debug)]
pub struct TcpTransport {
    pub timeout: Duration,
}

impl Default for TcpTransport {
    fn default() -> TcpTransport {
        TcpTransport {
            timeout: Duration::from_secs(15),
        }
    }
}

impl TcpTransport {
    fn send_wire(
        &self,
        wire: &[u8],
        address: &str,
        url: &str,
    ) -> Result<HttpResponse, NetError> {
        let mut stream = TcpStream::connect(address)
            .map_err(|error| NetError::Transport(format!("connect {address}: {error}")))?;
        stream.set_read_timeout(Some(self.timeout)).ok();
        stream.set_write_timeout(Some(self.timeout)).ok();
        stream
            .write_all(wire)
            .map_err(|error| NetError::Transport(format!("write {address}: {error}")))?;
        stream
            .flush()
            .map_err(|error| NetError::Transport(format!("flush {address}: {error}")))?;
        let mut bytes = Vec::new();
        let mut limited = stream.take(MAX_RESPONSE_BYTES as u64 + 1);
        limited
            .read_to_end(&mut bytes)
            .map_err(|error| NetError::Transport(format!("read {address}: {error}")))?;
        if bytes.len() > MAX_RESPONSE_BYTES {
            return Err(NetError::Http(format!(
                "response from {address} exceeds the {MAX_RESPONSE_BYTES} byte limit"
            )));
        }
        HttpResponse::parse_http1(&bytes, url)
    }
}

impl Transport for TcpTransport {
    fn send(&mut self, request: &HttpRequest) -> Result<HttpResponse, NetError> {
        let origin =
            parse_origin(&request.url).ok_or_else(|| NetError::InvalidUrl(request.url.clone()))?;
        if origin.scheme != "http" {
            return Err(NetError::Transport(format!(
                "{}:// needs a TLS-capable host transport",
                origin.scheme
            )));
        }
        let wire = request.to_http1()?;
        let address = format!("{}:{}", origin.host, origin.port.unwrap_or(80));
        self.send_wire(&wire, &address, &request.url)
    }
}

/// A plain-HTTP proxy transport: connects to the configured proxy and sends
/// absolute-form request targets (`GET http://host/path HTTP/1.1`).
#[derive(Clone, Debug)]
pub struct ProxyTransport {
    pub proxy: String,
    pub timeout: Duration,
}

impl ProxyTransport {
    pub fn new(proxy: &str) -> Result<ProxyTransport, NetError> {
        let origin = parse_origin(proxy)
            .ok_or_else(|| NetError::InvalidUrl(proxy.to_string()))?;
        if origin.scheme != "http" {
            return Err(NetError::UnsupportedScheme(origin.scheme));
        }
        Ok(ProxyTransport {
            proxy: proxy.to_string(),
            timeout: Duration::from_secs(15),
        })
    }
}

impl Transport for ProxyTransport {
    fn send(&mut self, request: &HttpRequest) -> Result<HttpResponse, NetError> {
        let proxy_origin =
            parse_origin(&self.proxy).ok_or_else(|| NetError::InvalidUrl(self.proxy.clone()))?;
        let wire = request.to_proxy_http1()?;
        let address = format!(
            "{}:{}",
            proxy_origin.host,
            proxy_origin.port.unwrap_or(80)
        );
        let plain = TcpTransport {
            timeout: self.timeout,
        };
        plain.send_wire(&wire, &address, &request.url)
    }
}

/// An HTTPS-capable transport built on `native-tls` (system OpenSSL on the
/// house machines). Plain `http://` requests take the same TCP path.
#[cfg(feature = "native-tls")]
#[derive(Clone)]
pub struct NativeTlsTransport {
    pub timeout: Duration,
    connector: Option<native_tls::TlsConnector>,
    pins: Option<jawn_web_core::pins::CertificatePins>,
    root_store: Option<crate::trust::RootStore>,
}

#[cfg(feature = "native-tls")]
impl Default for NativeTlsTransport {
    fn default() -> NativeTlsTransport {
        NativeTlsTransport::new().unwrap_or_else(|_| NativeTlsTransport {
            timeout: Duration::from_secs(15),
            connector: None,
            pins: None,
            root_store: None,
        })
    }
}

#[cfg(feature = "native-tls")]
impl NativeTlsTransport {
    fn build_connector(
        root_store: Option<&crate::trust::RootStore>,
    ) -> Result<native_tls::TlsConnector, NetError> {
        let mut builder = native_tls::TlsConnector::builder();
        if let Some(store) = root_store {
            if store.replaces_system_roots() {
                builder.disable_built_in_roots(true);
            }
            for der in store.certificates() {
                let certificate = native_tls::Certificate::from_der(der)
                    .map_err(|error| NetError::Transport(format!("root certificate: {error}")))?;
                builder.add_root_certificate(certificate);
            }
        }
        builder
            .build()
            .map_err(|error| NetError::Transport(format!("TLS connector: {error}")))
    }

    pub fn new() -> Result<NativeTlsTransport, NetError> {
        Ok(NativeTlsTransport {
            timeout: Duration::from_secs(15),
            connector: Some(NativeTlsTransport::build_connector(None)?),
            pins: None,
            root_store: None,
        })
    }

    /// Trust a host-supplied root store (additive to or replacing the system
    /// roots, per `RootStore::replaces_system_roots`).
    pub fn with_root_store(
        mut self,
        root_store: crate::trust::RootStore,
    ) -> Result<NativeTlsTransport, NetError> {
        self.connector = Some(NativeTlsTransport::build_connector(Some(&root_store))?);
        self.root_store = Some(root_store);
        Ok(self)
    }

    /// The root store installed on this transport, if any.
    pub fn root_store(&self) -> Option<&crate::trust::RootStore> {
        self.root_store.as_ref()
    }

    /// Trust one or more PEM `CERTIFICATE` blocks from text.
    pub fn with_root_pem(self, pem: &str) -> Result<NativeTlsTransport, NetError> {
        let mut store = crate::trust::RootStore::new();
        store
            .add_pem(pem)
            .map_err(|error| NetError::Transport(error.to_string()))?;
        self.with_root_store(store)
    }

    pub fn with_timeout(timeout: Duration) -> Result<NativeTlsTransport, NetError> {
        let mut transport = NativeTlsTransport::new()?;
        transport.timeout = timeout;
        Ok(transport)
    }

    /// Require a pinned SHA-256 peer certificate digest for pinned hosts after
    /// the normal TLS chain check (unpinned hosts keep CA validation).
    pub fn with_pins(mut self, pins: jawn_web_core::pins::CertificatePins) -> NativeTlsTransport {
        self.pins = Some(pins);
        self
    }
}

#[cfg(feature = "native-tls")]
impl Transport for NativeTlsTransport {
    fn send(&mut self, request: &HttpRequest) -> Result<HttpResponse, NetError> {
        let origin =
            parse_origin(&request.url).ok_or_else(|| NetError::InvalidUrl(request.url.clone()))?;
        if origin.scheme == "http" {
            let mut plain = TcpTransport {
                timeout: self.timeout,
            };
            return plain.send(request);
        }
        if origin.scheme != "https" {
            return Err(NetError::UnsupportedScheme(origin.scheme));
        }
        let wire = request.to_http1()?;
        let address = format!("{}:{}", origin.host, origin.port.unwrap_or(443));
        let stream = TcpStream::connect(&address)
            .map_err(|error| NetError::Transport(format!("connect {address}: {error}")))?;
        stream.set_read_timeout(Some(self.timeout)).ok();
        stream.set_write_timeout(Some(self.timeout)).ok();
        let connector = self
            .connector
            .as_ref()
            .ok_or_else(|| NetError::Transport("TLS connector unavailable".to_string()))?;
        let domain = origin.host.trim_start_matches('[').trim_end_matches(']');
        let mut stream = connector
            .connect(domain, stream)
            .map_err(|error| NetError::Transport(format!("TLS handshake {address}: {error}")))?;
        if let Some(pins) = &self.pins {
            if pins.has_pins(domain) {
                let certificate = stream
                    .peer_certificate()
                    .map_err(|error| {
                        NetError::Transport(format!("peer certificate {domain}: {error}"))
                    })?
                    .ok_or_else(|| {
                        NetError::Transport(format!(
                            "{domain}: no peer certificate for the pin check"
                        ))
                    })?;
                let der = certificate.to_der().map_err(|error| {
                    NetError::Transport(format!("peer certificate DER {domain}: {error}"))
                })?;
                pins.verify(domain, &der, None)
                    .map_err(|error| NetError::Transport(error.to_string()))?;
            }
        }
        stream
            .write_all(&wire)
            .map_err(|error| NetError::Transport(format!("write {address}: {error}")))?;
        stream
            .flush()
            .map_err(|error| NetError::Transport(format!("flush {address}: {error}")))?;
        let mut bytes = Vec::new();
        stream
            .read_to_end(&mut bytes)
            .map_err(|error| NetError::Transport(format!("read {address}: {error}")))?;
        HttpResponse::parse_http1(&bytes, &request.url)
    }
}

/// The fetch engine: shared transport, cache and last-response slot for host calls.
#[derive(Clone)]
pub struct Network {
    transport: Arc<Mutex<Box<dyn Transport>>>,
    last: Arc<Mutex<Option<HttpResponse>>>,
    cache: HttpCache,
    trust: TrustPolicy,
    csp: Arc<Mutex<ContentSecurityPolicy>>,
    max_response_bytes: Arc<Mutex<usize>>,
    pending_request_headers: Arc<Mutex<HeaderMap>>,
    /// Origin â Unix seconds until which the origin's 429/503 cooldown applies.
    throttled: Arc<Mutex<BTreeMap<String, u64>>>,
    /// Enforcing CSP violations observed by this network (connect-src).
    csp_reports: CspReportLog,
    /// `Report-To` header groups observed from responses.
    report_groups: Arc<Mutex<BTreeMap<String, ReportToGroup>>>,
}

impl Default for Network {
    fn default() -> Network {
        Network::offline()
    }
}

impl Network {
    pub fn offline() -> Network {
        Network::with_transport(OfflineTransport)
    }

    pub fn with_transport(transport: impl Transport + 'static) -> Network {
        Network::with_transport_and_cache(transport, HttpCache::new())
    }

    /// A network that routes plain HTTP through `proxy_url`.
    pub fn with_proxy(proxy_url: &str) -> Result<Network, NetError> {
        Ok(Network::with_transport(ProxyTransport::new(proxy_url)?))
    }

    pub fn with_transport_and_cache(
        transport: impl Transport + 'static,
        cache: HttpCache,
    ) -> Network {
        Network {
            transport: Arc::new(Mutex::new(Box::new(transport))),
            last: Arc::new(Mutex::new(None)),
            cache,
            trust: TrustPolicy::new(),
            csp: Arc::new(Mutex::new(ContentSecurityPolicy::new())),
            max_response_bytes: Arc::new(Mutex::new(MAX_RESPONSE_BYTES)),
            pending_request_headers: Arc::new(Mutex::new(HeaderMap::new())),
            throttled: Arc::new(Mutex::new(BTreeMap::new())),
            csp_reports: CspReportLog::new(),
            report_groups: Arc::new(Mutex::new(BTreeMap::new())),
        }
    }

    /// The Unix time an origin's `Retry-After` cooldown ends, after pruning
    /// expired entries; `None` when the origin may be contacted.
    pub fn throttled_until(&self, origin: &str, now: u64) -> Option<u64> {
        let mut throttled = self
            .throttled
            .lock()
            .unwrap_or_else(|poison| poison.into_inner());
        throttled.retain(|_, until| *until > now);
        throttled.get(origin).copied()
    }

    /// Record a `Retry-After` cooldown for `origin` from a 429/503 response.
    fn observe_retry_after(&self, origin: &str, response: &HttpResponse, now: u64) {
        if !matches!(response.status, 429 | 503) {
            return;
        }
        let Some(value) = response.headers.get("retry-after") else {
            return;
        };
        if let Some(until) = parse_retry_after(value, now) {
            self.throttled
                .lock()
                .unwrap_or_else(|poison| poison.into_inner())
                .insert(origin.to_string(), until);
        }
    }

    /// Drop every recorded cooldown (a host reset or a test).
    pub fn clear_throttle(&self) {
        self.throttled
            .lock()
            .unwrap_or_else(|poison| poison.into_inner())
            .clear();
    }

    /// Queue a page-supplied request header for the next fetch; forbidden
    /// names and CR/LF/NUL values are refused at the boundary.
    pub fn queue_request_header(&self, name: &str, value: &str) -> Result<(), NetError> {
        let name = name.trim();
        if !is_http_token(name) || is_forbidden_request_header(name) {
            return Err(NetError::Http(format!(
                "forbidden request header: {name:?}"
            )));
        }
        if value
            .bytes()
            .any(|byte| byte == 0 || byte == b'\r' || byte == b'\n')
        {
            return Err(NetError::Http(
                "request header value contains control characters".to_string(),
            ));
        }
        self.pending_request_headers
            .lock()
            .unwrap_or_else(|poison| poison.into_inner())
            .insert(name, value.trim());
        Ok(())
    }

    /// Drop any queued request headers (called at the start of every fetch).
    pub fn clear_request_headers(&self) {
        self.pending_request_headers
            .lock()
            .unwrap_or_else(|poison| poison.into_inner())
            .entries
            .clear();
    }

    pub(crate) fn take_request_headers(&self) -> HeaderMap {
        std::mem::take(
            &mut *self
                .pending_request_headers
                .lock()
                .unwrap_or_else(|poison| poison.into_inner()),
        )
    }

    /// Maximum response body bytes this network accepts (0 = no per-host cap
    /// beyond the transport's hard limit). Shared by every clone, so the
    /// page's policy applies to host-installed fetch/XHR closures too.
    pub fn set_max_response_bytes(&self, bytes: usize) {
        *self
            .max_response_bytes
            .lock()
            .unwrap_or_else(|poison| poison.into_inner()) = bytes;
    }

    pub fn max_response_bytes(&self) -> usize {
        *self
            .max_response_bytes
            .lock()
            .unwrap_or_else(|poison| poison.into_inner())
    }

    fn check_response_cap(&self, response: &HttpResponse) -> Result<(), NetError> {
        let cap = self.max_response_bytes();
        if cap > 0 && response.body.len() > cap {
            return Err(NetError::Http(format!(
                "response from {} is {} bytes, over the {cap} byte limit",
                response.url,
                response.body.len()
            )));
        }
        Ok(())
    }

    pub fn cache(&self) -> HttpCache {
        self.cache.clone()
    }

    pub fn clear_cache(&self) {
        self.cache.clear();
    }

    /// The transport trust policy (HSTS, mixed content, secure context).
    pub fn trust(&self) -> TrustPolicy {
        self.trust.clone()
    }

    /// Install the page's Content Security Policy for `connect-src` checks.
    pub fn set_content_security_policy(&self, csp: ContentSecurityPolicy) {
        *self
            .csp
            .lock()
            .unwrap_or_else(|poison| poison.into_inner()) = csp;
    }

    pub fn content_security_policy(&self) -> ContentSecurityPolicy {
        self.csp
            .lock()
            .unwrap_or_else(|poison| poison.into_inner())
            .clone()
    }

    /// Enforcing CSP violations observed by this network.
    pub fn csp_violations(&self) -> Vec<CspViolation> {
        self.csp_reports.violations()
    }

    /// Drain the network's enforcing CSP violations.
    pub fn take_csp_violations(&self) -> Vec<CspViolation> {
        self.csp_reports.take()
    }

    fn observe_report_to(&self, headers: &HeaderMap, now: u64) {
        let parsed: Vec<ReportToGroup> = headers
            .get_all("report-to")
            .into_iter()
            .flat_map(|value| parse_report_to(value, now))
            .collect();
        if parsed.is_empty() {
            return;
        }
        let mut groups = self
            .report_groups
            .lock()
            .unwrap_or_else(|poison| poison.into_inner());
        groups.retain(|_, group| group.expires_at.map_or(true, |expires| expires > now));
        for group in parsed {
            groups.insert(group.name.clone(), group);
        }
    }

    pub fn report_to_groups(&self, now: u64) -> Vec<ReportToGroup> {
        let mut groups = self
            .report_groups
            .lock()
            .unwrap_or_else(|poison| poison.into_inner());
        groups.retain(|_, group| group.expires_at.map_or(true, |expires| expires > now));
        groups.values().cloned().collect()
    }

    pub fn report_to_endpoints(&self, group: &str, now: u64) -> Vec<String> {
        let mut groups = self
            .report_groups
            .lock()
            .unwrap_or_else(|poison| poison.into_inner());
        groups.retain(|_, group| group.expires_at.map_or(true, |expires| expires > now));
        groups
            .get(group)
            .map_or_else(Vec::new, |group| group.endpoints.clone())
    }

    #[cfg(feature = "native-tls")]
    pub fn with_native_tls() -> Result<Network, NetError> {
        Ok(Network::with_transport(NativeTlsTransport::new()?))
    }

    /// HTTPS network whose TLS transport checks host certificate pins.
    #[cfg(feature = "native-tls")]
    pub fn with_native_tls_pins(
        pins: jawn_web_core::pins::CertificatePins,
    ) -> Result<Network, NetError> {
        Ok(Network::with_transport(
            NativeTlsTransport::new()?.with_pins(pins),
        ))
    }

    /// HTTPS network whose TLS transport trusts a custom root store.
    #[cfg(feature = "native-tls")]
    pub fn with_native_tls_root_store(
        root_store: crate::trust::RootStore,
    ) -> Result<Network, NetError> {
        Ok(Network::with_transport(
            NativeTlsTransport::new()?.with_root_store(root_store)?,
        ))
    }

    /// HTTPS network whose TLS transport trusts PEM `CERTIFICATE` blocks.
    #[cfg(feature = "native-tls")]
    pub fn with_native_tls_root_pem(pem: &str) -> Result<Network, NetError> {
        Ok(Network::with_transport(
            NativeTlsTransport::new()?.with_root_pem(pem)?,
        ))
    }

    pub fn set_transport(&self, transport: Box<dyn Transport>) {
        *self
            .transport
            .lock()
            .unwrap_or_else(|poison| poison.into_inner()) = transport;
    }

    fn lock_transport(&self) -> MutexGuard<'_, Box<dyn Transport>> {
        self.transport
            .lock()
            .unwrap_or_else(|poison| poison.into_inner())
    }

    fn remember(&self, response: &HttpResponse) {
        *self.last.lock().unwrap_or_else(|poison| poison.into_inner()) = Some(response.clone());
    }

    /// Decode a `Content-Encoding: gzip`/`deflate` body in place, bounded by the
    /// page's response-byte cap (or the transport's hard limit), then drop the
    /// encoding and compressed-length headers so page script sees the decoded
    /// bytes and the decoded size.
    fn decode_content_encoding(&self, response: &mut HttpResponse) -> Result<(), NetError> {
        let Some(encoding) = response.headers.get("content-encoding").map(str::to_string) else {
            return Ok(());
        };
        if encoding.trim().is_empty() || encoding.eq_ignore_ascii_case("identity") {
            return Ok(());
        }
        let cap = self.max_response_bytes();
        let limit = if cap > 0 { cap } else { MAX_RESPONSE_BYTES };
        let decoded = content_encoding::decode_body(&encoding, &response.body, limit)
            .map_err(NetError::ContentEncoding)?;
        response.body = decoded;
        response.headers.remove("content-encoding");
        response.headers.remove("content-length");
        self.check_response_cap(response)?;
        Ok(())
    }

    pub fn last_response(&self) -> Option<HttpResponse> {
        self.last
            .lock()
            .unwrap_or_else(|poison| poison.into_inner())
            .clone()
    }

    /// Fetch `target` (absolute or relative to `page_url`) with cookies from
    /// `jar`, following redirects per `init`, and storing `Set-Cookie` headers
    /// for origins/credentials that allow them.
    pub fn fetch(
        &self,
        page_url: &str,
        target: &str,
        init: &RequestInit,
        cookies: &CookieJar,
        now: u64,
    ) -> Result<HttpResponse, NetError> {
        let page_origin = parse_origin(page_url)
            .ok_or_else(|| NetError::InvalidUrl(page_url.to_string()))?;
        let resolved = resolve_url(page_url, target)
            .ok_or_else(|| NetError::InvalidUrl(target.to_string()))?;
        self.fetch_resolved(page_url, &page_origin, &resolved, init, cookies, now, None, None)
    }

    /// Fetch with headers captured when an async request was submitted, so a
    /// later page-supplied header remains queued for the next fetch.
    pub(crate) fn fetch_with_captured_headers(
        &self,
        page_url: &str,
        target: &str,
        init: &RequestInit,
        cookies: &CookieJar,
        now: u64,
        headers: HeaderMap,
    ) -> Result<HttpResponse, NetError> {
        let page_origin = parse_origin(page_url)
            .ok_or_else(|| NetError::InvalidUrl(page_url.to_string()))?;
        let resolved = resolve_url(page_url, target)
            .ok_or_else(|| NetError::InvalidUrl(target.to_string()))?;
        self.fetch_resolved(
            page_url,
            &page_origin,
            &resolved,
            init,
            cookies,
            now,
            None,
            Some(headers),
        )
    }

    /// Fetch like `fetch`, delivering response body chunks as the transport
    /// produces them. Returns the assembled response as well.
    pub fn fetch_stream<F: FnMut(&[u8])>(
        &self,
        page_url: &str,
        target: &str,
        init: &RequestInit,
        cookies: &CookieJar,
        now: u64,
        mut on_chunk: F,
    ) -> Result<HttpResponse, NetError> {
        let page_origin = parse_origin(page_url)
            .ok_or_else(|| NetError::InvalidUrl(page_url.to_string()))?;
        let resolved = resolve_url(page_url, target)
            .ok_or_else(|| NetError::InvalidUrl(target.to_string()))?;
        let mut sink = |chunk: &[u8]| on_chunk(chunk);
        self.fetch_resolved(
            page_url,
            &page_origin,
            &resolved,
            init,
            cookies,
            now,
            Some(&mut sink),
            None,
        )
    }

    fn fetch_resolved(
        &self,
        page_url: &str,
        page_origin: &Origin,
        start_url: &str,
        init: &RequestInit,
        cookies: &CookieJar,
        now: u64,
        mut stream: Option<&mut dyn FnMut(&[u8])>,
        captured_headers: Option<HeaderMap>,
    ) -> Result<HttpResponse, NetError> {
        let mut url = start_url.to_string();
        let trimmed_method = init.method.trim();
        let mut method = if trimmed_method.is_empty() {
            "GET".to_string()
        } else {
            trimmed_method.to_ascii_uppercase()
        };
        let mut body = init.body.clone();
        let mut base_headers = init.headers.clone();
        let queued = captured_headers.unwrap_or_else(|| self.take_request_headers());
        for (name, value) in queued.iter() {
            base_headers.insert(name, value);
        }
        if !base_headers.contains("accept") {
            base_headers.insert("accept", "*/*");
        }
        if !base_headers.contains("user-agent") {
            base_headers.insert("user-agent", "jawn-web/0.1");
        }
        if !base_headers.contains("accept-encoding") {
            base_headers.insert("accept-encoding", ACCEPT_ENCODING);
        }
        if body.is_some() && !base_headers.contains("content-type") {
            base_headers.insert("content-type", "text/plain;charset=UTF-8");
        }
        let mut redirects = 0usize;
        let csp = self.content_security_policy();
        loop {
            if csp.upgrade_insecure_requests()
                && url.len() >= 7
                && url[..7].eq_ignore_ascii_case("http://")
            {
                url = format!("https://{}", &url[7..]);
            }
            url = self.trust.upgrade_url(&url, now);
            let target_origin = parse_origin(&url)
                .ok_or_else(|| NetError::InvalidUrl(url.clone()))?;
            if target_origin.scheme != "http" && target_origin.scheme != "https" {
                return Err(NetError::UnsupportedScheme(target_origin.scheme.clone()));
            }
            if let Some(until) = self.throttled_until(&target_origin.as_string(), now) {
                return Err(NetError::Throttled {
                    origin: target_origin.as_string(),
                    until,
                });
            }
            if !csp.allows("connect-src", &page_origin.as_string(), &url) {
                self.csp_reports.record(CspViolation {
                    directive: "connect-src".to_string(),
                    blocked_uri: url.clone(),
                    document_uri: page_url.to_string(),
                });
                return Err(NetError::CspBlocked {
                    directive: "connect-src".to_string(),
                    url: url.clone(),
                });
            }
            let mixed_content = self
                .trust
                .is_mixed_content(&page_origin.as_string(), &target_origin.as_string())
                || (csp.block_all_mixed_content()
                    && crate::trust::is_secure_context(&page_origin.as_string())
                    && !crate::trust::is_secure_context(&url));
            if mixed_content {
                return Err(NetError::MixedContent {
                    page: page_origin.as_string(),
                    target: url.clone(),
                });
            }
            let same_origin = target_origin == *page_origin;
            if init.mode == RequestMode::SameOrigin && !same_origin {
                return Err(NetError::SameOriginViolation {
                    from: page_origin.as_string(),
                    to: target_origin.as_string(),
                });
            }
            let may_cookies = match init.credentials {
                Credentials::Omit => false,
                Credentials::SameOrigin => same_origin,
                Credentials::Include => true,
            };
            let mut headers = base_headers.clone();
            if may_cookies {
                let top_level = page_origin.as_string();
                let cookie_header = cookies.header_for_request(
                    &url,
                    Some(&top_level),
                    &method,
                    init.top_level_navigation,
                    now,
                );
                if !cookie_header.is_empty() {
                    headers.insert("cookie", &cookie_header);
                }
            } else {
                headers.remove("cookie");
            }
            if !same_origin && !matches!(method.as_str(), "GET" | "HEAD") {
                headers.insert("origin", &page_origin.as_string());
            }
            let referrer_source = match init.referrer.as_deref() {
                Some("") => None,
                Some(explicit) => Some(
                    resolve_url(page_url, explicit).unwrap_or_else(|| explicit.to_string()),
                ),
                None => Some(page_url.to_string()),
            };
            if let Some(referer) = referrer_source
                .as_deref()
                .and_then(|source| init.referrer_policy.referer_for(source, &url))
            {
                headers.insert("referer", &referer);
            }
            if !same_origin && init.mode == RequestMode::Cors {
                let simple_method = matches!(method.as_str(), "GET" | "HEAD" | "POST");
                let requested_headers = preflight_headers(&init.headers);
                if !simple_method || !requested_headers.is_empty() {
                    self.preflight(
                        &url,
                        page_origin,
                        &method,
                        &requested_headers,
                        init.credentials,
                        now,
                    )?;
                }
            }
            let mut conditional_revalidate = false;
            let mut stale_while_revalidate: Option<HttpResponse> = None;
            let only_if_cached = init.cache == RequestCache::OnlyIfCached;
            match init.cache {
                RequestCache::Default => {}
                RequestCache::NoStore => {
                    headers.insert("cache-control", "no-store");
                }
                RequestCache::Reload => {
                    headers.insert("cache-control", "max-age=0");
                }
                RequestCache::NoCache => {
                    headers.insert("cache-control", "no-cache");
                }
                RequestCache::ForceCache => {
                    headers.insert("cache-control", "max-stale");
                }
                RequestCache::OnlyIfCached => {
                    headers.insert("cache-control", "max-stale");
                }
            }
            if only_if_cached && method != "GET" {
                return Err(NetError::Http(
                    "only-if-cached requires a GET request".to_string(),
                ));
            }
            if method == "GET" {
                match self.cache.lookup("GET", &url, &headers, now) {
                    CacheLookup::Fresh(mut cached) => {
                        cached.url = url.clone();
                        check_cors(init, same_origin, page_origin, &target_origin, &cached)?;
                        self.check_response_cap(&cached)?;
                        self.remember(&cached);
                        return Ok(cached);
                    }
                    CacheLookup::Stale {
                        response,
                        etag,
                        last_modified,
                    } => {
                        // Serve the stale copy now and revalidate below; the
                        // stale response is the fallback when the refresh fails.
                        let mut served = response;
                        served.url = url.clone();
                        check_cors(init, same_origin, page_origin, &target_origin, &served)?;
                        self.check_response_cap(&served)?;
                        if only_if_cached {
                            self.remember(&served);
                            return Ok(served);
                        }
                        stale_while_revalidate = Some(served);
                        conditional_revalidate = true;
                        if let Some(etag) = etag {
                            headers.insert("if-none-match", &etag);
                        }
                        if let Some(last_modified) = last_modified {
                            headers.insert("if-modified-since", &last_modified);
                        }
                    }
                    CacheLookup::Revalidate {
                        etag,
                        last_modified,
                    } => {
                        if only_if_cached {
                            return Err(NetError::Http(
                                "only-if-cached request has no fresh cached response"
                                    .to_string(),
                            ));
                        }
                        conditional_revalidate = true;
                        if let Some(etag) = etag {
                            headers.insert("if-none-match", &etag);
                        }
                        if let Some(last_modified) = last_modified {
                            headers.insert("if-modified-since", &last_modified);
                        }
                    }
                    CacheLookup::Miss => {
                        if only_if_cached {
                            return Err(NetError::Http(
                                "only-if-cached request has no cached response".to_string(),
                            ));
                        }
                    }
                }
            }
            let request = HttpRequest {
                method: method.clone(),
                url: url.clone(),
                headers,
                body: body.clone().unwrap_or_default(),
            };
            let mut response = match {
                let mut transport = self.lock_transport();
                match stream.as_deref_mut() {
                    Some(on_chunk) => transport.send_stream(&request, on_chunk),
                    None => transport.send(&request),
                }
            } {
                Ok(response) => response,
                Err(error) => {
                    // A stale-while-revalidate copy is served when the refresh
                    // cannot reach the origin; a revalidation failure otherwise
                    // falls back to stale-if-error, then the error.
                    if let Some(served) = stale_while_revalidate {
                        self.remember(&served);
                        return Ok(served);
                    }
                    if let Some(served) = self.cache.stale_for_error(
                        "GET",
                        &url,
                        &request.headers,
                        now,
                    ) {
                        self.remember(&served);
                        return Ok(served);
                    }
                    return Err(error);
                }
            };
            self.trust.observe_response(&url, &response.headers, now);
            self.observe_report_to(&response.headers, now);
            self.observe_retry_after(&target_origin.as_string(), &response, now);
            if may_cookies {
                for value in response.headers.get_all("set-cookie") {
                    let _ = cookies.store_set_cookie_partitioned(
                        &url,
                        value,
                        Some(&page_origin.as_string()),
                        now,
                    );
                }
            }
            response.url = url.clone();
            self.check_response_cap(&response)?;
            if response.is_redirect() {
                match init.redirect {
                    RedirectMode::Error => return Err(NetError::Redirect(url)),
                    RedirectMode::Manual => {
                        self.remember(&response);
                        return Ok(response);
                    }
                    RedirectMode::Follow => {
                        let location = response.redirect_location().ok_or_else(|| {
                            NetError::Http(format!(
                                "redirect {} has no Location header",
                                response.status
                            ))
                        })?;
                        let next = resolve_url(&url, location)
                            .ok_or_else(|| NetError::InvalidUrl(location.to_string()))?;
                        redirects += 1;
                        if redirects > MAX_REDIRECTS {
                            return Err(NetError::TooManyRedirects(url));
                        }
                        if response.status == 303
                            || ((response.status == 301 || response.status == 302)
                                && method == "POST")
                        {
                            if method != "HEAD" {
                                method = "GET".to_string();
                            }
                            body = None;
                            base_headers.remove("content-type");
                            base_headers.remove("content-length");
                        }
                        url = next;
                        continue;
                    }
                }
            }
            if conditional_revalidate && response.status == 304 {
                if let Some(mut merged) = self.cache.revalidate(&request, &response, now) {
                    merged.url = url.clone();
                    response = merged;
                    self.check_response_cap(&response)?;
                }
            } else if response.status >= 500 {
                if let Some(served) = self.cache.stale_for_error(
                    "GET",
                    &url,
                    &request.headers,
                    now,
                ) {
                    self.remember(&served);
                    return Ok(served);
                }
            }
            if !response.is_redirect() && method != "HEAD" {
                self.decode_content_encoding(&mut response)?;
            }
            check_cors(init, same_origin, page_origin, &target_origin, &response)?;
            if method == "GET" && !response.is_redirect() && !response.from_cache {
                self.cache.store(&request, &response, now);
            }
            self.remember(&response);
            return Ok(response);
        }
    }

    /// Send a CORS preflight (`OPTIONS`) and check the response allows
    /// `method` and `requested_headers` for `page_origin`.
    fn preflight(
        &self,
        url: &str,
        page_origin: &Origin,
        method: &str,
        requested_headers: &[String],
        credentials: Credentials,
        now: u64,
    ) -> Result<(), NetError> {
        let mut headers = HeaderMap::new();
        headers.insert("origin", &page_origin.as_string());
        headers.insert("access-control-request-method", method);
        let requested = requested_headers.join(", ");
        if !requested.is_empty() {
            headers.insert("access-control-request-headers", &requested);
        }
        let request = HttpRequest {
            method: "OPTIONS".to_string(),
            url: url.to_string(),
            headers,
            body: Vec::new(),
        };
        let response = {
            let mut transport = self.lock_transport();
            transport.send(&request)?
        };
        self.trust.observe_response(url, &response.headers, now);
        self.observe_report_to(&response.headers, now);
        let block = |reason: &str| NetError::PreflightBlocked {
            origin: page_origin.as_string(),
            url: url.to_string(),
            reason: reason.to_string(),
        };
        if !response.is_ok() {
            return Err(block(&format!("preflight returned HTTP {}", response.status)));
        }
        let with_credentials = credentials == Credentials::Include;
        let allow_origin = response
            .headers
            .get("access-control-allow-origin")
            .unwrap_or("");
        let origin_ok = (allow_origin == "*" && !with_credentials)
            || allow_origin == page_origin.as_string();
        if !origin_ok {
            return Err(block("Access-Control-Allow-Origin does not allow the page"));
        }
        if with_credentials {
            let allow_credentials = response
                .headers
                .get("access-control-allow-credentials")
                .unwrap_or("");
            if !allow_credentials.eq_ignore_ascii_case("true") {
                return Err(block("Access-Control-Allow-Credentials is not true"));
            }
        }
        let allow_methods = response
            .headers
            .get("access-control-allow-methods")
            .unwrap_or("");
        let method_ok = allow_methods.split(',').any(|item| {
            let item = item.trim();
            (item == "*" && !with_credentials) || item.eq_ignore_ascii_case(method)
        });
        if !method_ok {
            return Err(block("Access-Control-Allow-Methods does not allow the method"));
        }
        if !requested_headers.is_empty() {
            let allow_headers = response
                .headers
                .get("access-control-allow-headers")
                .unwrap_or("");
            let allowed: Vec<String> = allow_headers
                .split(',')
                .map(|item| item.trim().to_ascii_lowercase())
                .collect();
            let wildcard = allowed.iter().any(|item| item == "*") && !with_credentials;
            if !wildcard {
                for name in requested_headers {
                    if !allowed.iter().any(|item| item == name) {
                        return Err(block(
                            "Access-Control-Allow-Headers does not allow a requested header",
                        ));
                    }
                }
            }
        }
        Ok(())
    }

    /// Register the `__jawn_fetch*` host functions for `page_url` and evaluate
    /// `FETCH_SHIM_JS`.
    pub fn install_host_functions(
        &self,
        page_url: &str,
        cookies: &CookieJar,
        runtime: &mut dyn JsRuntime,
    ) -> Result<(), JsError> {
        let network = self.clone();
        let page_url = page_url.to_string();
        let jar = cookies.clone();
        let beacon_page = page_url.clone();
        let beacon_jar = cookies.clone();
        runtime.define_host_function(
            "__jawn_fetch",
            jawn_web_core::hardening::guard_host(Box::new(move |args| {
                let method = args.first().and_then(JsValue::as_str).unwrap_or("GET");
                let target = args
                    .get(1)
                    .and_then(JsValue::as_str)
                    .ok_or_else(|| JsError::new("fetch URL must be a string"))?;
                let body = args.get(2).and_then(JsValue::as_str).unwrap_or("");
                let mut init = RequestInit::default();
                init.method = method.to_string();
                if !body.is_empty() {
                    init.body = Some(body.as_bytes().to_vec());
                }
                init.credentials = match args.get(3).and_then(JsValue::as_str) {
                    Some("omit") => Credentials::Omit,
                    Some("include") => Credentials::Include,
                    _ => Credentials::SameOrigin,
                };
                init.mode = match args.get(4).and_then(JsValue::as_str) {
                    Some("no-cors") => RequestMode::NoCors,
                    Some("same-origin") => RequestMode::SameOrigin,
                    _ => RequestMode::Cors,
                };
                init.redirect = match args.get(5).and_then(JsValue::as_str) {
                    Some("error") => RedirectMode::Error,
                    Some("manual") => RedirectMode::Manual,
                    _ => RedirectMode::Follow,
                };
                if let Some(referrer) = args.get(6).and_then(JsValue::as_str) {
                    init.referrer = Some(referrer.to_string());
                }
                if let Some(policy) = args
                    .get(7)
                    .and_then(JsValue::as_str)
                    .and_then(ReferrerPolicy::parse)
                {
                    init.referrer_policy = policy;
                }
                if let Some(cache) = args
                    .get(8)
                    .and_then(JsValue::as_str)
                    .and_then(RequestCache::parse)
                {
                    init.cache = cache;
                }
                let response = network
                    .fetch(&page_url, target, &init, &jar, now_seconds())
                    .map_err(|error| JsError::new(error.to_string()))?;
                Ok(JsValue::Number(response.status as f64))
            })),
        )?;
        let network = self.clone();
        runtime.define_host_function(
            "__jawn_fetch_body",
            jawn_web_core::hardening::guard_host(Box::new(move |_args| {
                Ok(JsValue::String(
                    network
                        .last_response()
                        .map(|response| String::from_utf8_lossy(&response.body).into_owned())
                        .unwrap_or_default(),
                ))
            })),
        )?;
        let network = self.clone();
        runtime.define_host_function(
            "__jawn_fetch_url",
            jawn_web_core::hardening::guard_host(Box::new(move |_args| {
                Ok(JsValue::String(
                    network
                        .last_response()
                        .map(|response| response.url)
                        .unwrap_or_default(),
                ))
            })),
        )?;
        let network = self.clone();
        runtime.define_host_function(
            "__jawn_fetch_status",
            jawn_web_core::hardening::guard_host(Box::new(move |_args| {
                Ok(JsValue::Number(
                    network
                        .last_response()
                        .map(|response| response.status as f64)
                        .unwrap_or(0.0),
                ))
            })),
        )?;
        let network = self.clone();
        runtime.define_host_function(
            "__jawn_fetch_header",
            jawn_web_core::hardening::guard_host(Box::new(move |args| {
                let name = args
                    .first()
                    .and_then(JsValue::as_str)
                    .ok_or_else(|| JsError::new("header name must be a string"))?;
                // Set-Cookie is a forbidden response header: the engine stores
                // it in the jar, but page script cannot read it back (HttpOnly).
                if is_forbidden_response_header(name) {
                    return Ok(JsValue::Null);
                }
                Ok(match network
                    .last_response()
                    .and_then(|response| response.headers.get(name).map(str::to_string))
                {
                    Some(value) => JsValue::String(value),
                    None => JsValue::Null,
                })
            })),
        )?;
        let network = self.clone();
        runtime.define_host_function(
            "__jawn_fetch_status_text",
            jawn_web_core::hardening::guard_host(Box::new(move |_args| {
                Ok(JsValue::String(
                    network
                        .last_response()
                        .map(|response| response.status_text)
                        .unwrap_or_default(),
                ))
            })),
        )?;
        let network = self.clone();
        runtime.define_host_function(
            "__jawn_fetch_header_lines",
            jawn_web_core::hardening::guard_host(Box::new(move |_args| {
                let mut out = String::new();
                if let Some(response) = network.last_response() {
                    for (name, value) in response.headers.iter() {
                        if is_forbidden_response_header(name)
                            || value.contains('\r')
                            || value.contains('\n')
                        {
                            continue;
                        }
                        out.push_str(name);
                        out.push_str(": ");
                        out.push_str(value);
                        out.push('\n');
                    }
                }
                Ok(JsValue::String(out))
            })),
        )?;
        let network = self.clone();
        runtime.define_host_function(
            "__jawn_send_beacon",
            jawn_web_core::hardening::guard_host(Box::new(move |args| {
                let target = args
                    .first()
                    .and_then(JsValue::as_str)
                    .ok_or_else(|| JsError::new("sendBeacon URL must be a string"))?;
                let payload = args.get(1).and_then(JsValue::as_str).unwrap_or("");
                let mut init = RequestInit::default();
                init.method = "POST".to_string();
                init.credentials = Credentials::Include;
                if !payload.is_empty() {
                    init.body = Some(payload.as_bytes().to_vec());
                }
                match network.fetch(&beacon_page, target, &init, &beacon_jar, now_seconds()) {
                    Ok(_) => Ok(JsValue::Bool(true)),
                    Err(_) => Ok(JsValue::Bool(false)),
                }
            })),
        )?;
        let network = self.clone();
        runtime.define_host_function(
            "__jawn_fetch_body_b64",
            jawn_web_core::hardening::guard_host(Box::new(move |_args| {
                Ok(JsValue::String(
                    network
                        .last_response()
                        .map(|response| jawn_web_text::encoding::base64_encode(&response.body))
                        .unwrap_or_default(),
                ))
            })),
        )?;
        let network = self.clone();
        runtime.define_host_function(
            "__jawn_fetch_clear_headers",
            jawn_web_core::hardening::guard_host(Box::new(move |_args| {
                network.clear_request_headers();
                Ok(JsValue::Undefined)
            })),
        )?;
        let network = self.clone();
        runtime.define_host_function(
            "__jawn_fetch_set_header",
            jawn_web_core::hardening::guard_host(Box::new(move |args| {
                let name = args
                    .first()
                    .and_then(JsValue::as_str)
                    .ok_or_else(|| JsError::new("header name must be a string"))?;
                let value = args
                    .get(1)
                    .and_then(JsValue::as_str)
                    .ok_or_else(|| JsError::new("header value must be a string"))?;
                network
                    .queue_request_header(name, value)
                    .map(|_| JsValue::Bool(true))
                    .map_err(|error| JsError::new(error.to_string()))
            })),
        )?;
        runtime.eval(FETCH_SHIM_JS)?;
        Ok(())
    }
}

fn check_cors(
    init: &RequestInit,
    same_origin: bool,
    page_origin: &Origin,
    target_origin: &Origin,
    response: &HttpResponse,
) -> Result<(), NetError> {
    if init.mode != RequestMode::Cors || same_origin {
        return Ok(());
    }
    let origin = page_origin.as_string();
    let allowed_origin = response
        .headers
        .get("access-control-allow-origin")
        .unwrap_or("");
    let origin_allowed = if allowed_origin == "*" {
        init.credentials != Credentials::Include
    } else {
        allowed_origin == origin.as_str()
    };
    let credentials_allowed = if init.credentials == Credentials::Include {
        response
            .headers
            .get("access-control-allow-credentials")
            .map(|value| value.eq_ignore_ascii_case("true"))
            .unwrap_or(false)
    } else {
        true
    };
    if !origin_allowed || !credentials_allowed {
        return Err(NetError::CorsBlocked {
            origin,
            url: target_origin.as_string(),
        });
    }
    Ok(())
}

fn is_simple_header(name: &str, value: &str) -> bool {
    match name {
        "accept" | "accept-language" | "content-language" | "range" => true,
        "content-type" => {
            let mime = value
                .split(';')
                .next()
                .unwrap_or("")
                .trim()
                .to_ascii_lowercase();
            matches!(
                mime.as_str(),
                "application/x-www-form-urlencoded" | "multipart/form-data" | "text/plain"
            )
        }
        _ => false,
    }
}

fn preflight_headers(headers: &HeaderMap) -> Vec<String> {
    let mut names: Vec<String> = headers
        .iter()
        .filter(|(name, value)| !is_simple_header(&name.to_ascii_lowercase(), value))
        .map(|(name, _)| name.to_ascii_lowercase())
        .collect();
    names.sort();
    names.dedup();
    names
}

/// Resolve `reference` against the absolute `base` URL (RFC 3986 path merge
/// with dot-segment removal) for http/https URLs.
pub fn resolve_url(base: &str, reference: &str) -> Option<String> {
    let reference = reference.trim();
    if reference.is_empty() {
        return Some(strip_fragment(base));
    }
    if reference.starts_with('#') {
        return Some(format!("{}{}", strip_fragment(base), reference));
    }
    if let Some(rest) = reference.strip_prefix("//") {
        let scheme = base.split_once("://")?.0;
        return Some(format!("{scheme}://{rest}"));
    }
    if reference.contains("://") {
        return Some(reference.to_string());
    }
    let origin = parse_origin(base)?.as_string();
    let base_rest = after_authority(base);
    let base_path = base_rest
        .split(['?', '#'])
        .next()
        .filter(|path| !path.is_empty())
        .unwrap_or("/");
    if reference.starts_with('?') {
        return Some(format!("{origin}{base_path}{reference}"));
    }
    if reference.starts_with('/') {
        return Some(format!("{origin}{}", normalize_reference(reference)));
    }
    let directory = match base_path.rfind('/') {
        Some(index) => &base_path[..=index],
        None => "/",
    };
    let combined = format!("{directory}{reference}");
    Some(format!("{origin}{}", normalize_reference(&combined)))
}

fn normalize_reference(reference: &str) -> String {
    let split = reference.find(['?', '#']).unwrap_or(reference.len());
    let (path, suffix) = reference.split_at(split);
    format!("{}{}", normalize_path(path), suffix)
}

fn normalize_path(path: &str) -> String {
    let trailing = path.ends_with('/') || path.ends_with("/.") || path.ends_with("/..");
    let mut segments: Vec<&str> = Vec::new();
    for segment in path.split('/') {
        match segment {
            "" | "." => {}
            ".." => {
                segments.pop();
            }
            other => segments.push(other),
        }
    }
    let mut result = format!("/{}", segments.join("/"));
    if trailing && !result.ends_with('/') {
        result.push('/');
    }
    result
}

fn strip_fragment(url: &str) -> String {
    url.split('#').next().unwrap_or(url).to_string()
}

fn after_authority(url: &str) -> &str {
    let Some((_, rest)) = url.split_once("://") else {
        return "";
    };
    match rest.find(['/', '?', '#']) {
        Some(index) => &rest[index..],
        None => "",
    }
}

fn request_target(url: &str) -> String {
    let rest = after_authority(url);
    let target = rest.split('#').next().unwrap_or("");
    if target.is_empty() {
        "/".to_string()
    } else if target.starts_with('?') {
        format!("/{target}")
    } else {
        target.to_string()
    }
}

fn is_http_token(value: &str) -> bool {
    !value.is_empty()
        && value.bytes().all(|b| {
            b.is_ascii_alphanumeric()
                || matches!(
                    b,
                    b'!' | b'#' | b'$' | b'%' | b'&' | b'\'' | b'*' | b'+' | b'-'
                        | b'.' | b'^' | b'_' | b'`' | b'|' | b'~'
                )
        })
}

/// Response header names page JavaScript is forbidden from reading (the Fetch
/// and XHR forbidden response-header names). The engine still processes
/// `Set-Cookie` into the cookie jar; script just cannot read the header back,
/// which keeps HttpOnly cookies out of page JS.
pub fn is_forbidden_response_header(name: &str) -> bool {
    let lower = name.trim().to_ascii_lowercase();
    lower == "set-cookie" || lower == "set-cookie2"
}

/// Request header names page script may not set; the engine owns framing,
/// cookies, origin and proxy/auth negotiation headers.
pub fn is_forbidden_request_header(name: &str) -> bool {
    let lower = name.trim().to_ascii_lowercase();
    if lower.starts_with("proxy-") || lower.starts_with("sec-") {
        return true;
    }
    matches!(
        lower.as_str(),
        "host"
            | "connection"
            | "content-length"
            | "accept-encoding"
            | "transfer-encoding"
            | "upgrade"
            | "trailer"
            | "te"
            | "expect"
            | "cookie"
            | "set-cookie"
            | "origin"
            | "referer"
    )
}

fn find_bytes(haystack: &[u8], needle: &[u8]) -> Option<usize> {
    if needle.is_empty() || haystack.len() < needle.len() {
        return None;
    }
    haystack
        .windows(needle.len())
        .position(|window| window == needle)
}

fn decode_chunked(mut data: &[u8]) -> Result<Vec<u8>, NetError> {
    let mut out = Vec::new();
    loop {
        let line_end = find_bytes(data, b"\r\n")
            .ok_or_else(|| NetError::Http("chunk size line is missing".to_string()))?;
        let line = std::str::from_utf8(&data[..line_end])
            .map_err(|_| NetError::Http("chunk size line is not UTF-8".to_string()))?;
        let size_text = line.split(';').next().unwrap_or("").trim();
        let size = usize::from_str_radix(size_text, 16)
            .map_err(|_| NetError::Http(format!("bad chunk size: {size_text:?}")))?;
        data = &data[line_end + 2..];
        if size == 0 {
            break;
        }
        if data.len() < size {
            return Err(NetError::Http("chunk body is truncated".to_string()));
        }
        out.extend_from_slice(&data[..size]);
        data = &data[size..];
        if data.starts_with(b"\r\n") {
            data = &data[2..];
        } else if data.is_empty() {
            break;
        } else {
            return Err(NetError::Http("chunk lacks its CRLF terminator".to_string()));
        }
    }
    Ok(out)
}

/// A scripted transport for tests and host harnesses.
#[derive(Clone, Debug)]
pub struct ScriptedTransport {
    responses: Arc<Mutex<VecDeque<Result<HttpResponse, NetError>>>>,
    requests: Arc<Mutex<Vec<HttpRequest>>>,
}

impl ScriptedTransport {
    pub fn new(responses: Vec<Result<HttpResponse, NetError>>) -> ScriptedTransport {
        ScriptedTransport {
            responses: Arc::new(Mutex::new(VecDeque::from(responses))),
            requests: Arc::new(Mutex::new(Vec::new())),
        }
    }

    pub fn requests(&self) -> Arc<Mutex<Vec<HttpRequest>>> {
        self.requests.clone()
    }
}

impl Transport for ScriptedTransport {
    fn send(&mut self, request: &HttpRequest) -> Result<HttpResponse, NetError> {
        self.requests
            .lock()
            .unwrap_or_else(|poison| poison.into_inner())
            .push(request.clone());
        self.responses
            .lock()
            .unwrap_or_else(|poison| poison.into_inner())
            .pop_front()
            .unwrap_or_else(|| {
                Err(NetError::Transport(
                    "scripted transport ran out of responses".to_string(),
                ))
            })
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use jawn_web_core::runtime::test_support::RecordingRuntime;
    use std::net::TcpListener;
    use std::thread;

    fn response(status: u16, headers: &[(&str, &str)], body: &str) -> HttpResponse {
        let mut map = HeaderMap::new();
        for (name, value) in headers {
            map.append(name, value);
        }
        HttpResponse {
            status,
            status_text: String::new(),
            headers: map,
            body: body.as_bytes().to_vec(),
            url: String::new(),
            from_cache: false,
        }
    }

    #[test]
    fn headers_are_case_insensitive_and_keep_duplicates() {
        let mut headers = HeaderMap::new();
        headers.append("Set-Cookie", "a=1");
        headers.append("set-cookie", "b=2");
        headers.insert("Content-Type", "text/plain");
        assert_eq!(headers.get("content-type"), Some("text/plain"));
        assert_eq!(headers.get_all("SET-COOKIE"), vec!["a=1", "b=2"]);
        headers.insert("set-cookie", "c=3");
        assert_eq!(headers.get_all("set-cookie"), vec!["c=3"]);
        headers.remove("Content-Type");
        assert!(!headers.contains("content-type"));
    }

    #[test]
    fn resolves_relative_absolute_and_dot_segment_urls() {
        assert_eq!(
            resolve_url("https://example.com/a/b", "c").as_deref(),
            Some("https://example.com/a/c")
        );
        assert_eq!(
            resolve_url("https://example.com/a/b", "../c").as_deref(),
            Some("https://example.com/c")
        );
        assert_eq!(
            resolve_url("https://example.com/a/b", "/root?x=1").as_deref(),
            Some("https://example.com/root?x=1")
        );
        assert_eq!(
            resolve_url("https://example.com/a/b", "//cdn.example.net/x").as_deref(),
            Some("https://cdn.example.net/x")
        );
        assert_eq!(
            resolve_url("https://example.com/a/b?x=1", "?y=2").as_deref(),
            Some("https://example.com/a/b?y=2")
        );
        assert_eq!(
            resolve_url("https://example.com/a/b", "https://other.test/z").as_deref(),
            Some("https://other.test/z")
        );
    }

    #[test]
    fn parses_http1_response_with_content_length_and_chunks() {
        let raw = b"HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\nSet-Cookie: a=1\r\nSet-Cookie: b=2\r\nContent-Length: 5\r\n\r\nhello";
        let response = HttpResponse::parse_http1(raw, "https://example.com/x").unwrap();
        assert_eq!(response.status, 200);
        assert_eq!(response.status_text, "OK");
        assert!(response.is_ok());
        assert_eq!(response.text(), "hello");
        assert_eq!(response.headers.get_all("set-cookie"), vec!["a=1", "b=2"]);

        let chunked = b"HTTP/1.1 201 Created\r\nTransfer-Encoding: chunked\r\n\r\n4\r\nWiki\r\n5\r\npedia\r\n0\r\n\r\n";
        let response = HttpResponse::parse_http1(chunked, "https://example.com/x").unwrap();
        assert_eq!(response.status, 201);
        assert_eq!(response.text(), "Wikipedia");
    }

    #[test]
    fn serializes_http1_requests_with_host_and_length() {
        let mut headers = HeaderMap::new();
        headers.insert("Content-Type", "text/plain");
        let request = HttpRequest {
            method: "POST".to_string(),
            url: "http://example.com:8080/a/b?x=1#frag".to_string(),
            headers,
            body: b"hi".to_vec(),
        };
        let wire = String::from_utf8(request.to_http1().unwrap()).unwrap();
        assert!(wire.starts_with("POST /a/b?x=1 HTTP/1.1\r\n"), "{wire}");
        assert!(wire.contains("Host: example.com:8080\r\n"), "{wire}");
        assert!(wire.contains("Content-Length: 2\r\n"), "{wire}");
        assert!(wire.ends_with("\r\n\r\nhi"), "{wire}");
    }

    #[test]
    fn rejects_crlf_injection_in_method_target_and_headers() {
        let attack = HttpRequest {
            method: "GET / HTTP/1.1\r\nX-Injected: yes\r\nZ".to_string(),
            url: "http://example.com/a".to_string(),
            headers: HeaderMap::new(),
            body: Vec::new(),
        };
        assert!(attack.to_http1().is_err(), "injected method is rejected");

        let attack = HttpRequest {
            method: "GET".to_string(),
            url: "http://example.com/a\r\nX-Injected: yes".to_string(),
            headers: HeaderMap::new(),
            body: Vec::new(),
        };
        assert!(attack.to_http1().is_err(), "injected target is rejected");

        let mut headers = HeaderMap::new();
        headers.insert("X-Evil", "v\r\nX-Injected: yes");
        let attack = HttpRequest {
            method: "GET".to_string(),
            url: "http://example.com/a".to_string(),
            headers,
            body: Vec::new(),
        };
        assert!(attack.to_http1().is_err(), "injected header value is rejected");

        let valid = HttpRequest {
            method: "POST".to_string(),
            url: "http://example.com/a?x=1".to_string(),
            headers: HeaderMap::new(),
            body: b"ok".to_vec(),
        };
        let wire = valid.to_http1().unwrap();
        assert!(wire.starts_with(b"POST /a?x=1 HTTP/1.1\r\n"), "{wire:?}");
    }

    #[test]
    fn fetch_attaches_headers_and_cookies_and_stores_set_cookie() {
        let transport = ScriptedTransport::new(vec![Ok(response(
            200,
            &[("content-type", "text/plain"), ("set-cookie", "sid=1; Path=/")],
            "hello",
        ))]);
        let requests = transport.requests();
        let network = Network::with_transport(transport);
        let cookies = CookieJar::new();
        let mut init = RequestInit::default();
        init.headers.insert("x-custom", "yes");
        let response = network
            .fetch("https://example.com/app/page", "/api/data", &init, &cookies, 100)
            .unwrap();
        assert_eq!(response.status, 200);
        assert_eq!(response.url, "https://example.com/api/data");
        assert_eq!(response.text(), "hello");
        let sent = requests.lock().unwrap()[0].clone();
        assert_eq!(sent.url, "https://example.com/api/data");
        assert_eq!(sent.method, "GET");
        assert_eq!(sent.headers.get("accept"), Some("*/*"));
        assert_eq!(sent.headers.get("user-agent"), Some("jawn-web/0.1"));
        assert_eq!(sent.headers.get("x-custom"), Some("yes"));
        assert_eq!(
            cookies.header_for("https://example.com/api/data", 100),
            "sid=1"
        );
        assert_eq!(network.last_response().unwrap().text(), "hello");
    }

    #[test]
    fn fetch_follows_redirects_and_rewrites_post_to_get() {
        let transport = ScriptedTransport::new(vec![
            Ok(response(302, &[("location", "/next")], "")),
            Ok(response(200, &[], "done")),
        ]);
        let requests = transport.requests();
        let network = Network::with_transport(transport);
        let cookies = CookieJar::new();
        let mut init = RequestInit::default();
        init.method = "POST".to_string();
        init.body = Some(b"payload".to_vec());
        let response = network
            .fetch("https://example.com/start", "/form", &init, &cookies, 100)
            .unwrap();
        assert_eq!(response.status, 200);
        assert_eq!(response.url, "https://example.com/next");
        assert_eq!(response.text(), "done");
        let sent = requests.lock().unwrap().clone();
        assert_eq!(sent.len(), 2);
        assert_eq!(sent[0].method, "POST");
        assert_eq!(sent[0].body, b"payload");
        assert_eq!(sent[1].method, "GET");
        assert!(sent[1].body.is_empty());
        assert!(!sent[1].headers.contains("content-type"));
    }

    #[test]
    fn fetch_redirect_modes_error_and_manual_and_loop_limit() {
        let network = Network::with_transport(ScriptedTransport::new(vec![Ok(response(
            302,
            &[("location", "/next")],
            "",
        ))]));
        let cookies = CookieJar::new();
        let mut init = RequestInit::default();
        init.redirect = RedirectMode::Error;
        assert!(matches!(
            network.fetch("https://example.com/", "/a", &init, &cookies, 0),
            Err(NetError::Redirect(_))
        ));

        let network = Network::with_transport(ScriptedTransport::new(vec![Ok(response(
            302,
            &[("location", "/next")],
            "",
        ))]));
        let mut init = RequestInit::default();
        init.redirect = RedirectMode::Manual;
        let manual = network
            .fetch("https://example.com/", "/a", &init, &cookies, 0)
            .unwrap();
        assert_eq!(manual.status, 302);

        let loops = vec![Ok(response(302, &[("location", "/loop")], "")); MAX_REDIRECTS + 5];
        let network = Network::with_transport(ScriptedTransport::new(loops));
        let init = RequestInit::default();
        assert!(matches!(
            network.fetch("https://example.com/", "/loop", &init, &cookies, 0),
            Err(NetError::TooManyRedirects(_))
        ));
    }

    #[test]
    fn credentials_and_cors_rules_gate_cookies_and_cross_origin() {
        let cookies = CookieJar::new();
        cookies
            .store_set_cookie("https://app.test/", "sid=9; Path=/", 100)
            .unwrap();
        cookies
            .store_set_cookie(
                "https://api.test/",
                "api=1; SameSite=None; Secure; Path=/",
                100,
            )
            .unwrap();
        cookies
            .store_set_cookie("https://api.test/", "lax=1; Path=/", 100)
            .unwrap();
        let page = "https://app.test/app";

        // Same-origin default sends the cookie and needs no CORS header.
        let transport = ScriptedTransport::new(vec![Ok(response(200, &[], "ok"))]);
        let requests = transport.requests();
        let network = Network::with_transport(transport);
        network
            .fetch(page, "/api", &RequestInit::default(), &cookies, 100)
            .unwrap();
        assert_eq!(
            requests.lock().unwrap()[0].headers.get("cookie"),
            Some("sid=9")
        );

        // Cross-origin default omits the cookie and requires ACAO.
        let transport = ScriptedTransport::new(vec![Ok(response(200, &[], "ok"))]);
        let requests = transport.requests();
        let network = Network::with_transport(transport);
        assert!(matches!(
            network.fetch(
                page,
                "https://api.test/data",
                &RequestInit::default(),
                &cookies,
                100
            ),
            Err(NetError::CorsBlocked { .. })
        ));
        assert_eq!(requests.lock().unwrap()[0].headers.get("cookie"), None);

        let transport = ScriptedTransport::new(vec![Ok(response(
            200,
            &[("access-control-allow-origin", "*")],
            "ok",
        ))]);
        let requests = transport.requests();
        let network = Network::with_transport(transport);
        network
            .fetch(
                page,
                "https://api.test/data",
                &RequestInit::default(),
                &cookies,
                100,
            )
            .unwrap();
        assert_eq!(requests.lock().unwrap()[0].headers.get("cookie"), None);

        // Credentials Include sends cookies but needs an exact ACAO and
        // Access-Control-Allow-Credentials: true.
        let transport = ScriptedTransport::new(vec![Ok(response(
            200,
            &[("access-control-allow-origin", "*")],
            "ok",
        ))]);
        let network = Network::with_transport(transport);
        let mut init = RequestInit::default();
        init.credentials = Credentials::Include;
        assert!(matches!(
            network.fetch(page, "https://api.test/data", &init, &cookies, 100),
            Err(NetError::CorsBlocked { .. })
        ));

        let transport = ScriptedTransport::new(vec![Ok(response(
            200,
            &[
                ("access-control-allow-origin", "https://app.test"),
                ("access-control-allow-credentials", "true"),
            ],
            "ok",
        ))]);
        let requests = transport.requests();
        let network = Network::with_transport(transport);
        network
            .fetch(page, "https://api.test/data", &init, &cookies, 100)
            .unwrap();
        assert_eq!(
            requests.lock().unwrap()[0].headers.get("cookie"),
            Some("api=1"),
            "a cross-site fetch sends SameSite=None and drops a default Lax cookie"
        );

        // SameOrigin mode refuses the cross-origin hop outright.
        let network = Network::with_transport(ScriptedTransport::new(vec![Ok(response(
            200, &[], "ok",
        ))]));
        let mut init = RequestInit::default();
        init.mode = RequestMode::SameOrigin;
        assert!(matches!(
            network.fetch(page, "https://api.test/data", &init, &cookies, 100),
            Err(NetError::SameOriginViolation { .. })
        ));

        // Credentials Omit neither sends nor stores cookies even same-origin.
        let transport = ScriptedTransport::new(vec![Ok(response(
            200,
            &[("set-cookie", "new=1; Path=/")],
            "ok",
        ))]);
        let requests = transport.requests();
        let network = Network::with_transport(transport);
        let mut init = RequestInit::default();
        init.credentials = Credentials::Omit;
        network.fetch(page, "/api", &init, &cookies, 100).unwrap();
        assert_eq!(requests.lock().unwrap()[0].headers.get("cookie"), None);
        assert!(!cookies
            .header_for("https://app.test/", 100)
            .contains("new=1"));
    }

    #[test]
    fn fetch_host_functions_expose_status_body_header_and_url() {
        let network = Network::with_transport(ScriptedTransport::new(vec![Ok(response(
            200,
            &[("content-type", "text/plain")],
            "hi there",
        ))]));
        let cookies = CookieJar::new();
        let mut runtime = RecordingRuntime::new();
        network
            .install_host_functions("https://example.com/app", &cookies, &mut runtime)
            .unwrap();
        assert!(runtime
            .evals
            .iter()
            .any(|script| script.contains("globalThis.fetch")));
        let status = runtime
            .call_global(
                "__jawn_fetch",
                &["GET".into(), "/hello".into(), "".into()],
            )
            .unwrap();
        assert_eq!(status, JsValue::Number(200.0));
        assert_eq!(
            runtime.call_global("__jawn_fetch_body", &[]).unwrap(),
            JsValue::String("hi there".into())
        );
        assert_eq!(
            runtime
                .call_global("__jawn_fetch_header", &["content-type".into()])
                .unwrap(),
            JsValue::String("text/plain".into())
        );
        assert_eq!(
            runtime.call_global("__jawn_fetch_url", &[]).unwrap(),
            JsValue::String("https://example.com/hello".into())
        );
    }

    #[test]
    fn fetch_request_headers_and_response_headers_object_cross_the_seam() {
        let transport = ScriptedTransport::new(vec![Ok(response(
            200,
            &[("content-type", "text/plain"), ("x-note", "one")],
            "ok",
        ))]);
        let requests = transport.requests();
        let network = Network::with_transport(transport);
        let cookies = CookieJar::new();
        let mut runtime = RecordingRuntime::new();
        network
            .install_host_functions("https://example.com/app", &cookies, &mut runtime)
            .unwrap();
        let shim = runtime
            .evals
            .iter()
            .find(|script| script.contains("globalThis.fetch"))
            .unwrap();
        assert!(shim.contains("globalThis.Headers"), "fetch shim installs Headers");
        assert!(shim.contains("__jawn_fetch_header_lines"));

        runtime
            .call_global("__jawn_fetch_clear_headers", &[])
            .unwrap();
        assert_eq!(
            runtime
                .call_global(
                    "__jawn_fetch_set_header",
                    &["X-Test".into(), "yes".into()]
                )
                .unwrap(),
            JsValue::Bool(true)
        );
        // Framing, cookie and origin headers stay engine-owned.
        assert!(runtime
            .call_global("__jawn_fetch_set_header", &["Host".into(), "evil".into()])
            .is_err());
        assert!(runtime
            .call_global("__jawn_fetch_set_header", &["cookie".into(), "a=1".into()])
            .is_err());
        assert!(runtime
            .call_global(
                "__jawn_fetch_set_header",
                &["x-bad".into(), "a\r\nb".into()]
            )
            .is_err());

        runtime
            .call_global("__jawn_fetch", &["GET".into(), "/hello".into(), "".into()])
            .unwrap();
        let sent = &requests.lock().unwrap()[0];
        assert_eq!(sent.headers.get("x-test"), Some("yes"));
        assert_eq!(sent.headers.get("host"), None, "Host is serialized by HTTP/1.1");
        let wire = sent.to_http1().unwrap();
        assert!(String::from_utf8_lossy(&wire).contains("Host: example.com"));
        assert_eq!(
            runtime.call_global("__jawn_fetch_header_lines", &[]).unwrap(),
            JsValue::String("content-type: text/plain\nx-note: one\n".into())
        );
        assert_eq!(
            runtime.call_global("__jawn_fetch_status_text", &[]).unwrap(),
            JsValue::String(String::new())
        );
    }

    #[test]
    fn fetch_header_hides_set_cookie_but_jar_stores_it() {
        let transport = ScriptedTransport::new(vec![Ok(response(
            200,
            &[
                ("content-type", "text/plain"),
                ("set-cookie", "sid=secret; Path=/; HttpOnly"),
            ],
            "ok",
        ))]);
        let network = Network::with_transport(transport);
        let cookies = CookieJar::new();
        let mut runtime = RecordingRuntime::new();
        network
            .install_host_functions("https://example.com/app", &cookies, &mut runtime)
            .unwrap();
        runtime
            .call_global("__jawn_fetch", &["GET".into(), "/login".into(), "".into()])
            .unwrap();

        // The cookie was processed into the jar and goes on later requests.
        assert!(cookies
            .header_for("https://example.com/home", 100)
            .contains("sid=secret"));

        // Page script cannot read Set-Cookie back through the fetch header API,
        // under any casing, while ordinary headers remain visible.
        assert_eq!(
            runtime.call_global("__jawn_fetch_header", &["set-cookie".into()]).unwrap(),
            JsValue::Null
        );
        assert_eq!(
            runtime.call_global("__jawn_fetch_header", &["Set-Cookie".into()]).unwrap(),
            JsValue::Null
        );
        assert_eq!(
            runtime.call_global("__jawn_fetch_header", &["content-type".into()]).unwrap(),
            JsValue::String("text/plain".into())
        );
        let lines = match runtime
            .call_global("__jawn_fetch_header_lines", &[])
            .unwrap()
        {
            JsValue::String(text) => text,
            other => panic!("unexpected header lines: {other:?}"),
        };
        assert!(lines.contains("content-type: text/plain"));
        assert!(!lines.contains("set-cookie"), "Set-Cookie stays hidden");
    }

    #[cfg(feature = "native-tls")]
    #[test]
    fn native_tls_transport_builds_and_reports_unreachable_https() {
        let transport = NativeTlsTransport::with_timeout(Duration::from_millis(200)).unwrap();
        assert!(Network::with_native_tls().is_ok());
        let empty = NativeTlsTransport::new()
            .unwrap()
            .with_root_store(crate::trust::RootStore::new())
            .unwrap();
        assert_eq!(empty.root_store().unwrap().len(), 0);
        assert!(Network::with_native_tls_root_store(crate::trust::RootStore::new()).is_ok());
        let mut bad = crate::trust::RootStore::new();
        bad.add_der(b"not a certificate").unwrap();
        assert!(NativeTlsTransport::new().unwrap().with_root_store(bad).is_err());
        let transport = NativeTlsTransport::new().unwrap();
        assert!(transport.clone().with_root_pem("no certificate").is_err());
        assert!(Network::with_native_tls_root_pem("no certificate").is_err());
        let network = Network::with_transport(transport);
        let cookies = CookieJar::new();
        let error = network
            .fetch("https://127.0.0.1:1/", "/", &RequestInit::default(), &cookies, 0)
            .unwrap_err();
        let text = error.to_string().to_lowercase();
        assert!(text.contains("connect") || text.contains("transport"), "{text}");
    }

    #[test]
    fn preflight_runs_for_non_simple_cross_origin_requests() {
        let transport = ScriptedTransport::new(vec![
            Ok(response(
                204,
                &[
                    ("access-control-allow-origin", "https://app.test"),
                    ("access-control-allow-methods", "PUT, POST"),
                    ("access-control-allow-headers", "x-token, content-type"),
                    ("access-control-allow-credentials", "true"),
                ],
                "",
            )),
            Ok(response(
                200,
                &[
                    ("access-control-allow-origin", "https://app.test"),
                    ("access-control-allow-credentials", "true"),
                ],
                "saved",
            )),
        ]);
        let requests = transport.requests();
        let network = Network::with_transport(transport);
        let cookies = CookieJar::new();
        let mut init = RequestInit::default();
        init.method = "PUT".to_string();
        init.headers.insert("x-token", "abc");
        init.credentials = Credentials::Include;
        let response = network
            .fetch(
                "https://app.test/app",
                "https://api.test/data",
                &init,
                &cookies,
                100,
            )
            .unwrap();
        assert_eq!(response.text(), "saved");
        let requests = requests.lock().unwrap();
        assert_eq!(requests.len(), 2);
        assert_eq!(requests[0].method, "OPTIONS");
        assert_eq!(requests[0].url, "https://api.test/data");
        assert_eq!(requests[0].headers.get("origin"), Some("https://app.test"));
        assert_eq!(
            requests[0].headers.get("access-control-request-method"),
            Some("PUT")
        );
        assert_eq!(
            requests[0].headers.get("access-control-request-headers"),
            Some("x-token")
        );
        assert_eq!(requests[1].method, "PUT");
        assert_eq!(requests[1].headers.get("x-token"), Some("abc"));
    }

    #[test]
    fn preflight_refusal_blocks_the_request() {
        let transport = ScriptedTransport::new(vec![Ok(response(
            204,
            &[
                ("access-control-allow-origin", "https://app.test"),
                ("access-control-allow-methods", "GET"),
            ],
            "",
        ))]);
        let requests = transport.requests();
        let network = Network::with_transport(transport);
        let cookies = CookieJar::new();
        let mut init = RequestInit::default();
        init.method = "DELETE".to_string();
        let error = network
            .fetch(
                "https://app.test/app",
                "https://api.test/data",
                &init,
                &cookies,
                100,
            )
            .unwrap_err();
        match error {
            NetError::PreflightBlocked { reason, .. } => {
                assert!(reason.contains("Access-Control-Allow-Methods"), "{reason}");
            }
            other => panic!("unexpected error: {other:?}"),
        }
        assert_eq!(requests.lock().unwrap().len(), 1, "the request never ran");

        // A simple cross-origin GET needs no preflight.
        let transport = ScriptedTransport::new(vec![Ok(response(
            200,
            &[("access-control-allow-origin", "*")],
            "ok",
        ))]);
        let requests = transport.requests();
        let network = Network::with_transport(transport);
        network
            .fetch(
                "https://app.test/app",
                "https://api.test/data",
                &RequestInit::default(),
                &cookies,
                100,
            )
            .unwrap();
        let requests = requests.lock().unwrap();
        assert_eq!(requests.len(), 1);
        assert_eq!(requests[0].method, "GET");
    }

    #[test]
    fn tcp_transport_fetches_a_plain_http_response() {
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let address = listener.local_addr().unwrap();
        let server = thread::spawn(move || {
            let (mut stream, _) = listener.accept().unwrap();
            let mut request = Vec::new();
            let mut buffer = [0u8; 512];
            loop {
                let read = stream.read(&mut buffer).unwrap();
                if read == 0 {
                    break;
                }
                request.extend_from_slice(&buffer[..read]);
                if request.windows(4).any(|window| window == b"\r\n\r\n") {
                    break;
                }
            }
            let body = "hello tcp";
            let response = format!(
                "HTTP/1.1 200 OK\r\nContent-Length: {}\r\nSet-Cookie: tcp=1; Path=/\r\nConnection: close\r\n\r\n{}",
                body.len(),
                body
            );
            stream.write_all(response.as_bytes()).unwrap();
        });
        let network = Network::with_transport(TcpTransport::default());
        let cookies = CookieJar::new();
        let page_url = format!("http://{address}/ping");
        let response = network
            .fetch(&page_url, "/", &RequestInit::default(), &cookies, 5)
            .unwrap();
        assert_eq!(response.status, 200);
        assert_eq!(response.text(), "hello tcp");
        assert_eq!(
            cookies.header_for(&format!("http://{address}/x"), 5),
            "tcp=1"
        );
        server.join().unwrap();
    }

    #[test]
    fn csp_upgrade_insecure_requests_and_block_all_mixed_content_apply_to_fetch() {
        let transport = ScriptedTransport::new(vec![Ok(response(
            200,
            &[("access-control-allow-origin", "*")],
            "ok",
        ))]);
        let requests = transport.requests();
        let network = Network::with_transport(transport);
        network.set_content_security_policy(ContentSecurityPolicy::parse(
            "default-src *; upgrade-insecure-requests",
        ));
        let cookies = CookieJar::new();
        let upgraded = network
            .fetch(
                "https://app.test/page",
                "http://cdn.test/a.js",
                &RequestInit::default(),
                &cookies,
                100,
            )
            .unwrap();
        assert_eq!(upgraded.url, "https://cdn.test/a.js");
        assert_eq!(requests.lock().unwrap()[0].url, "https://cdn.test/a.js");

        let blocked =
            Network::with_transport(ScriptedTransport::new(vec![Ok(response(200, &[], "ok"))]));
        blocked.set_content_security_policy(ContentSecurityPolicy::parse(
            "default-src *; block-all-mixed-content",
        ));
        let error = blocked
            .fetch(
                "https://app.test/page",
                "http://cdn.test/b.js",
                &RequestInit::default(),
                &cookies,
                100,
            )
            .unwrap_err();
        assert!(matches!(error, NetError::MixedContent { .. }));
    }

    #[test]
    fn fetch_cache_modes_drive_the_http_cache_and_headers() {
        assert_eq!(RequestCache::parse("no-store"), Some(RequestCache::NoStore));
        assert_eq!(RequestCache::parse("bogus"), None);
        assert_eq!(RequestCache::OnlyIfCached.as_str(), "only-if-cached");
        let transport = ScriptedTransport::new(vec![
            Ok(response(200, &[("cache-control", "max-age=60")], "one")),
            Ok(response(200, &[("cache-control", "max-age=60")], "two")),
            Ok(response(200, &[("cache-control", "max-age=60")], "three")),
        ]);
        let requests = transport.requests();
        let network = Network::with_transport(transport);
        let cookies = CookieJar::new();
        let first = network
            .fetch("https://app.test/", "/data", &RequestInit::default(), &cookies, 100)
            .unwrap();
        assert_eq!(first.text(), "one");
        let cached = network
            .fetch("https://app.test/", "/data", &RequestInit::default(), &cookies, 110)
            .unwrap();
        assert_eq!(cached.text(), "one");
        assert_eq!(requests.lock().unwrap().len(), 1);

        let mut no_store = RequestInit::default();
        no_store.cache = RequestCache::NoStore;
        let fresh = network
            .fetch("https://app.test/", "/data", &no_store, &cookies, 110)
            .unwrap();
        assert_eq!(fresh.text(), "two");
        assert_eq!(requests.lock().unwrap().len(), 2);
        assert_eq!(
            requests.lock().unwrap()[1].headers.get("cache-control"),
            Some("no-store")
        );
        let still_cached = network
            .fetch("https://app.test/", "/data", &RequestInit::default(), &cookies, 111)
            .unwrap();
        assert_eq!(still_cached.text(), "one");

        let mut reload = RequestInit::default();
        reload.cache = RequestCache::Reload;
        let reloaded = network
            .fetch("https://app.test/", "/data", &reload, &cookies, 111)
            .unwrap();
        assert_eq!(reloaded.text(), "three");
        assert_eq!(
            requests.lock().unwrap()[2].headers.get("cache-control"),
            Some("max-age=0")
        );
        let cached = network
            .fetch("https://app.test/", "/data", &RequestInit::default(), &cookies, 112)
            .unwrap();
        assert_eq!(cached.text(), "three");
        assert_eq!(requests.lock().unwrap().len(), 3);

        let mut only = RequestInit::default();
        only.cache = RequestCache::OnlyIfCached;
        let cached = network
            .fetch("https://app.test/", "/data", &only, &cookies, 112)
            .unwrap();
        assert_eq!(cached.text(), "three");
        let missing = network
            .fetch("https://app.test/", "/missing", &only, &cookies, 112)
            .unwrap_err();
        assert!(matches!(missing, NetError::Http(_)));
    }

    #[test]
    fn fetch_shim_installs_request_response_and_cache_option() {
        let network = Network::with_transport(ScriptedTransport::new(vec![]));
        let cookies = CookieJar::new();
        let mut runtime = RecordingRuntime::new();
        network
            .install_host_functions("https://app.test/", &cookies, &mut runtime)
            .unwrap();
        let shim = runtime
            .evals
            .iter()
            .find(|script| script.contains("globalThis.fetch"))
            .expect("the fetch shim is installed");
        assert!(shim.contains("globalThis.Request"), "Request is installed");
        assert!(shim.contains("globalThis.Response"), "Response is installed");
        assert!(shim.contains("invalid fetch cache"), "cache is validated");
        assert!(shim.contains("selected[5]"), "cache reaches the host");
        assert!(shim.contains("utf8Bytes"), "Response encodes UTF-8 bodies");
    }

    #[test]
    fn fetch_stream_delivers_transport_chunks_incrementally() {
        struct StreamingTransport {
            chunks: Vec<Vec<u8>>,
        }
        impl Transport for StreamingTransport {
            fn send(&mut self, _request: &HttpRequest) -> Result<HttpResponse, NetError> {
                Err(NetError::Transport("use send_stream".to_string()))
            }
            fn send_stream(
                &mut self,
                request: &HttpRequest,
                on_chunk: &mut dyn FnMut(&[u8]),
            ) -> Result<HttpResponse, NetError> {
                let mut body = Vec::new();
                for chunk in &self.chunks {
                    on_chunk(chunk);
                    body.extend_from_slice(chunk);
                }
                Ok(HttpResponse {
                    status: 200,
                    status_text: "OK".to_string(),
                    headers: HeaderMap::new(),
                    body,
                    url: request.url.clone(),
                    from_cache: false,
                })
            }
        }
        let network = Network::with_transport(StreamingTransport {
            chunks: vec![b"one".to_vec(), b"two".to_vec(), b"three".to_vec()],
        });
        let cookies = CookieJar::new();
        let mut seen: Vec<Vec<u8>> = Vec::new();
        let response = network
            .fetch_stream(
                "https://app.test/page",
                "/stream",
                &RequestInit::default(),
                &cookies,
                100,
                |chunk| seen.push(chunk.to_vec()),
            )
            .unwrap();
        assert_eq!(
            seen,
            vec![b"one".to_vec(), b"two".to_vec(), b"three".to_vec()]
        );
        assert_eq!(response.text(), "onetwothree");
    }

    #[test]
    fn proxy_transport_sends_absolute_form_requests() {
        let listener = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
        let address = listener.local_addr().unwrap();
        let seen = std::sync::Arc::new(std::sync::Mutex::new(String::new()));
        let seen_thread = std::sync::Arc::clone(&seen);
        let handle = std::thread::spawn(move || {
            let (mut stream, _) = listener.accept().unwrap();
            let mut buffer = [0u8; 4096];
            let count = stream.read(&mut buffer).unwrap();
            *seen_thread.lock().unwrap() =
                String::from_utf8_lossy(&buffer[..count]).into_owned();
            let body = "proxied";
            let response = format!(
                "HTTP/1.1 200 OK\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{}",
                body.len(),
                body
            );
            stream.write_all(response.as_bytes()).unwrap();
        });
        let network = Network::with_proxy(&format!("http://{address}")).unwrap();
        let cookies = CookieJar::new();
        let response = network
            .fetch(
                "http://example.com/page",
                "/path",
                &RequestInit::default(),
                &cookies,
                100,
            )
            .unwrap();
        assert_eq!(response.text(), "proxied");
        handle.join().unwrap();
        let request = seen.lock().unwrap();
        assert!(
            request.starts_with("GET http://example.com/path HTTP/1.1\r\n"),
            "{request}"
        );
        let https_request = HttpRequest {
            method: "GET".to_string(),
            url: "https://example.com/".to_string(),
            headers: HeaderMap::new(),
            body: Vec::new(),
        };
        assert!(https_request.to_proxy_http1().is_err());
        assert!(ProxyTransport::new("https://proxy.test").is_err());
    }
}
