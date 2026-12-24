//! Cache Storage (the Service Worker Cache API core) for `jawn-web` (A5).
//!
//! Named caches belong to an origin and hold request-URL → `HttpResponse`
//! pairs. `put` refuses non-http(s) URLs, `206 Partial Content` responses and
//! `Vary: *` (as the browser Cache API does), strips `Set-Cookie` before
//! storing and replaces an existing entry at the same URL. Matching ignores
//! the URL fragment; `match_ignore_search` also ignores the query string.
//! Host functions (`__jawn_caches_*`) expose the store to page script;
//! `JAWNOS_CACHES_SHIM_JS` installs both the small synchronous `jawnosCaches`
//! helper and the Promise-returning asynchronous `caches` API (`open`/`has`/
//! `delete`/`keys`/`match` with async `Cache` `put`/`match`/`matchAll`/`keys`/
//! `delete`/`clear`).

use std::collections::BTreeMap;
use std::fmt;
use std::sync::{Arc, Mutex, MutexGuard};

use crate::net::{HeaderMap, HttpResponse};
use crate::runtime::{JsError, JsRuntime, JsValue};

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum CacheStorageError {
    InvalidUrl(String),
    UncacheableStatus(u16),
    VaryStar(String),
}

impl fmt::Display for CacheStorageError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            CacheStorageError::InvalidUrl(url) => {
                write!(f, "cache storage needs an absolute http(s) URL: {url}")
            }
            CacheStorageError::UncacheableStatus(status) => {
                write!(f, "cache storage cannot store status {status}")
            }
            CacheStorageError::VaryStar(key) => {
                write!(f, "cache storage cannot store Vary: * for {key}")
            }
        }
    }
}

impl std::error::Error for CacheStorageError {}

#[derive(Debug, Default, Clone)]
struct NamedCache {
    entries: BTreeMap<String, HttpResponse>,
}

/// Origin-scoped Cache Storage; clones share the same state.
#[derive(Clone, Debug, Default)]
pub struct CacheStorage {
    inner: Arc<Mutex<BTreeMap<String, BTreeMap<String, NamedCache>>>>,
}

impl CacheStorage {
    pub fn new() -> CacheStorage {
        CacheStorage::default()
    }

    fn lock(&self) -> MutexGuard<'_, BTreeMap<String, BTreeMap<String, NamedCache>>> {
        self.inner
            .lock()
            .unwrap_or_else(|poison| poison.into_inner())
    }

    /// Open (create or reuse) the named cache for `origin`.
    pub fn open(&self, origin: &str, name: &str) -> Cache {
        {
            let mut root = self.lock();
            root.entry(origin.to_string())
                .or_default()
                .entry(name.to_string())
                .or_default();
        }
        Cache {
            storage: self.clone(),
            origin: origin.to_string(),
            name: name.to_string(),
        }
    }

    pub fn has(&self, origin: &str, name: &str) -> bool {
        self.lock()
            .get(origin)
            .map_or(false, |caches| caches.contains_key(name))
    }

    pub fn delete(&self, origin: &str, name: &str) -> bool {
        let mut root = self.lock();
        let Some(caches) = root.get_mut(origin) else {
            return false;
        };
        let removed = caches.remove(name).is_some();
        if caches.is_empty() {
            root.remove(origin);
        }
        removed
    }

    /// Cache names for `origin`, sorted.
    pub fn keys(&self, origin: &str) -> Vec<String> {
        self.lock()
            .get(origin)
            .map_or_else(Vec::new, |caches| caches.keys().cloned().collect())
    }

    pub fn clear_origin(&self, origin: &str) -> bool {
        self.lock().remove(origin).is_some()
    }

    /// Register the `__jawn_caches_*` host functions for `origin` and evaluate
    /// `JAWNOS_CACHES_SHIM_JS`.
    pub fn install_host_functions(
        &self,
        origin: &str,
        runtime: &mut dyn JsRuntime,
    ) -> Result<(), JsError> {
        let storage = self.clone();
        let scope = origin.to_string();
        runtime.define_host_function(
            "__jawn_caches_open",
            Box::new(move |args| {
                let name = string_arg(args.first(), "cache name")?;
                storage.open(&scope, &name);
                Ok(JsValue::Undefined)
            }),
        )?;
        let storage = self.clone();
        let scope = origin.to_string();
        runtime.define_host_function(
            "__jawn_caches_has",
            Box::new(move |args| {
                let name = string_arg(args.first(), "cache name")?;
                Ok(JsValue::Bool(storage.has(&scope, &name)))
            }),
        )?;
        let storage = self.clone();
        let scope = origin.to_string();
        runtime.define_host_function(
            "__jawn_caches_delete",
            Box::new(move |args| {
                let name = string_arg(args.first(), "cache name")?;
                Ok(JsValue::Bool(storage.delete(&scope, &name)))
            }),
        )?;
        let storage = self.clone();
        let scope = origin.to_string();
        runtime.define_host_function(
            "__jawn_caches_keys",
            Box::new(move |_args| {
                Ok(JsValue::String(json_array(&storage.keys(&scope))))
            }),
        )?;
        let storage = self.clone();
        let scope = origin.to_string();
        runtime.define_host_function(
            "__jawn_caches_put",
            Box::new(move |args| {
                let name = string_arg(args.first(), "cache name")?;
                let url = string_arg(args.get(1), "cache request URL")?;
                let status = args
                    .get(2)
                    .and_then(JsValue::as_f64)
                    .filter(|value| *value >= 0.0 && *value <= 999.0)
                    .ok_or_else(|| JsError::new("cache status must be a number"))? as u16;
                let content_type = string_arg(args.get(3), "cache content type")?;
                let body = string_arg(args.get(4), "cache body")?;
                let mut headers = HeaderMap::new();
                if !content_type.trim().is_empty() {
                    headers.insert("content-type", content_type.trim());
                }
                let response = HttpResponse {
                    status,
                    status_text: String::new(),
                    headers,
                    body: body.into_bytes(),
                    url: url.clone(),
                    from_cache: false,
                };
                storage
                    .open(&scope, &name)
                    .put(&url, &response)
                    .map_err(|error| JsError::new(error.to_string()))?;
                Ok(JsValue::Undefined)
            }),
        )?;
        let storage = self.clone();
        let scope = origin.to_string();
        runtime.define_host_function(
            "__jawn_caches_match_status",
            Box::new(move |args| {
                let name = string_arg(args.first(), "cache name")?;
                let url = string_arg(args.get(1), "cache request URL")?;
                let status = storage
                    .open(&scope, &name)
                    .match_response(&url)
                    .map_or(0.0, |response| response.status as f64);
                Ok(JsValue::Number(status))
            }),
        )?;
        let storage = self.clone();
        let scope = origin.to_string();
        runtime.define_host_function(
            "__jawn_caches_match_body",
            Box::new(move |args| {
                let name = string_arg(args.first(), "cache name")?;
                let url = string_arg(args.get(1), "cache request URL")?;
                Ok(
                    match storage.open(&scope, &name).match_response(&url) {
                        Some(response) => {
                            JsValue::String(String::from_utf8_lossy(&response.body).into_owned())
                        }
                        None => JsValue::Null,
                    },
                )
            }),
        )?;
        let storage = self.clone();
        let scope = origin.to_string();
        runtime.define_host_function(
            "__jawn_caches_match_type",
            Box::new(move |args| {
                let name = string_arg(args.first(), "cache name")?;
                let url = string_arg(args.get(1), "cache request URL")?;
                Ok(
                    match storage
                        .open(&scope, &name)
                        .match_response(&url)
                        .and_then(|response| {
                            response.headers.get("content-type").map(str::to_string)
                        }) {
                        Some(content_type) => JsValue::String(content_type),
                        None => JsValue::Null,
                    },
                )
            }),
        )?;
        let storage = self.clone();
        let scope = origin.to_string();
        runtime.define_host_function(
            "__jawn_caches_delete_entry",
            Box::new(move |args| {
                let name = string_arg(args.first(), "cache name")?;
                let url = string_arg(args.get(1), "cache request URL")?;
                Ok(JsValue::Bool(storage.open(&scope, &name).delete(&url)))
            }),
        )?;
        let storage = self.clone();
        let scope = origin.to_string();
        runtime.define_host_function(
            "__jawn_caches_keys_in",
            Box::new(move |args| {
                let name = string_arg(args.first(), "cache name")?;
                Ok(JsValue::String(json_array(
                    &storage.open(&scope, &name).keys(),
                )))
            }),
        )?;
        let storage = self.clone();
        let scope = origin.to_string();
        runtime.define_host_function(
            "__jawn_caches_clear_entries",
            Box::new(move |args| {
                let name = string_arg(args.first(), "cache name")?;
                Ok(JsValue::Number(
                    storage.open(&scope, &name).clear() as f64
                ))
            }),
        )?;
        runtime.eval(JAWNOS_CACHES_SHIM_JS)?;
        Ok(())
    }
}

/// JavaScript that exposes the host functions as a synchronous helper and
/// installs the asynchronous `caches` API over the same store.
pub const JAWNOS_CACHES_SHIM_JS: &str = r#"
(function () {
  function promise(fn) {
    try { return Promise.resolve(fn()); }
    catch (error) { return Promise.reject(error); }
  }
  function requestUrl(request) {
    if (request && typeof request === 'object' && request.url !== undefined) {
      return String(request.url);
    }
    return String(request);
  }
  function makeResponse(url, status, body, contentType) {
    var response = {
      url: String(url),
      status: Number(status),
      ok: Number(status) >= 200 && Number(status) < 300,
      _body: body === null || body === undefined ? "" : String(body),
      contentType: contentType === null || contentType === undefined ? null : String(contentType),
      headers: {
        get: function (name) {
          return String(name).toLowerCase() === "content-type" ? this._contentType : null;
        },
        _contentType: contentType === null || contentType === undefined ? null : String(contentType)
      },
      text: function () { return Promise.resolve(this._body); },
      json: function () {
        try { return Promise.resolve(JSON.parse(this._body)); }
        catch (error) { return Promise.reject(error); }
      },
      clone: function () { return makeResponse(url, status, this._body, this.contentType); }
    };
    return response;
  }
  function matchResponse(key, url) {
    var status = Number(__jawn_caches_match_status(key, String(url)));
    if (status === 0) { return null; }
    var body = __jawn_caches_match_body(key, String(url));
    var type = __jawn_caches_match_type(key, String(url));
    return makeResponse(url, status, body, type);
  }
  function openAsyncCache(key) {
    return {
      name: key,
      put: function (request, response) {
        return promise(function () {
          var url = requestUrl(request);
          var status = response && response.status !== undefined ? Number(response.status) : 200;
          var body = typeof response === 'string'
            ? response
            : (response && response._body !== undefined ? String(response._body) : "");
          var type = response && response.contentType !== undefined && response.contentType !== null
            ? String(response.contentType)
            : (response && response.headers && typeof response.headers.get === 'function'
              ? response.headers.get("content-type") : null);
          __jawn_caches_put(
            key, url, status,
            type === null || type === undefined ? "text/plain" : String(type),
            body
          );
        });
      },
      match: function (request) {
        return promise(function () { return matchResponse(key, requestUrl(request)); });
      },
      matchAll: function () {
        return promise(function () {
          var urls = JSON.parse(String(__jawn_caches_keys_in(key)));
          var out = [];
          for (var i = 0; i < urls.length; i++) {
            var response = matchResponse(key, urls[i]);
            if (response) { out.push(response); }
          }
          return out;
        });
      },
      delete: function (request) {
        return promise(function () {
          return __jawn_caches_delete_entry(key, requestUrl(request));
        });
      },
      keys: function () {
        return promise(function () {
          return JSON.parse(String(__jawn_caches_keys_in(key))).map(function (url) {
            return { url: url };
          });
        });
      },
      clear: function () {
        return promise(function () { return __jawn_caches_clear_entries(key); });
      }
    };
  }
  function openCache(name) {
    var key = String(name);
    return {
      name: key,
      put: function (url, status, body, contentType) {
        __jawn_caches_put(
          key, String(url), Number(status),
          String(contentType === undefined ? "text/plain" : contentType),
          String(body)
        );
      },
      match: function (url) {
        var status = __jawn_caches_match_status(key, String(url));
        if (status === 0) { return null; }
        var body = __jawn_caches_match_body(key, String(url));
        var type = __jawn_caches_match_type(key, String(url));
        return {
          url: String(url),
          status: status,
          ok: status >= 200 && status < 300,
          _body: body === null ? "" : String(body),
          contentType: type === null ? null : String(type),
          text: function () { return this._body; }
        };
      },
      delete: function (url) {
        return __jawn_caches_delete_entry(key, String(url));
      },
      keys: function () { return JSON.parse(String(__jawn_caches_keys_in(key))); },
      clear: function () { return __jawn_caches_clear_entries(key); }
    };
  }
  globalThis.jawnosCaches = {
    open: function (name) {
      __jawn_caches_open(String(name));
      return openCache(name);
    },
    has: function (name) { return __jawn_caches_has(String(name)); },
    delete: function (name) { return __jawn_caches_delete(String(name)); },
    keys: function () { return JSON.parse(String(__jawn_caches_keys())); }
  };
  globalThis.caches = {
    open: function (name) {
      return promise(function () {
        var key = String(name);
        __jawn_caches_open(key);
        return openAsyncCache(key);
      });
    },
    has: function (name) {
      return promise(function () { return !!__jawn_caches_has(String(name)); });
    },
    delete: function (name) {
      return promise(function () { return !!__jawn_caches_delete(String(name)); });
    },
    keys: function () {
      return promise(function () { return JSON.parse(String(__jawn_caches_keys())); });
    },
    match: function (request) {
      return promise(function () {
        var url = requestUrl(request);
        var names = JSON.parse(String(__jawn_caches_keys()));
        for (var i = 0; i < names.length; i++) {
          var found = matchResponse(names[i], url);
          if (found) { return found; }
        }
        return null;
      });
    }
  };
})();
"#;

/// One named cache handle for `origin`.
#[derive(Clone, Debug)]
pub struct Cache {
    storage: CacheStorage,
    origin: String,
    name: String,
}

impl Cache {
    pub fn name(&self) -> &str {
        &self.name
    }

    /// Store `response` under `request_url`; replaces an existing entry.
    pub fn put(&self, request_url: &str, response: &HttpResponse) -> Result<(), CacheStorageError> {
        let key = cache_key(request_url)?;
        if response.status == 206 {
            return Err(CacheStorageError::UncacheableStatus(response.status));
        }
        if let Some(vary) = response.headers.get("vary") {
            if vary.split(',').any(|part| part.trim() == "*") {
                return Err(CacheStorageError::VaryStar(key));
            }
        }
        let mut stored = response.clone();
        stored.headers.remove("set-cookie");
        stored.from_cache = false;
        let mut root = self.storage.lock();
        let cache = root
            .entry(self.origin.clone())
            .or_default()
            .entry(self.name.clone())
            .or_default();
        cache.entries.insert(key, stored);
        Ok(())
    }

    /// Match a stored response by URL (the fragment is ignored).
    pub fn match_response(&self, request_url: &str) -> Option<HttpResponse> {
        let key = request_url
            .trim()
            .split('#')
            .next()
            .unwrap_or(request_url)
            .to_string();
        let root = self.storage.lock();
        root.get(&self.origin)
            .and_then(|caches| caches.get(&self.name))
            .and_then(|cache| cache.entries.get(&key).cloned())
    }

    /// Match a stored response ignoring the query string as well as the
    /// fragment.
    pub fn match_ignore_search(&self, request_url: &str) -> Option<HttpResponse> {
        let wanted = without_query(request_url);
        let root = self.storage.lock();
        let cache = root
            .get(&self.origin)
            .and_then(|caches| caches.get(&self.name))?;
        cache
            .entries
            .iter()
            .find(|(key, _)| without_query(key) == wanted)
            .map(|(_, value)| value.clone())
    }

    pub fn delete(&self, request_url: &str) -> bool {
        let key = request_url
            .trim()
            .split('#')
            .next()
            .unwrap_or(request_url)
            .to_string();
        let mut root = self.storage.lock();
        root.get_mut(&self.origin)
            .and_then(|caches| caches.get_mut(&self.name))
            .map_or(false, |cache| cache.entries.remove(&key).is_some())
    }

    pub fn keys(&self) -> Vec<String> {
        self.storage
            .lock()
            .get(&self.origin)
            .and_then(|caches| caches.get(&self.name))
            .map_or_else(Vec::new, |cache| cache.entries.keys().cloned().collect())
    }

    pub fn len(&self) -> usize {
        self.keys().len()
    }

    pub fn is_empty(&self) -> bool {
        self.len() == 0
    }

    /// Remove every entry in the cache; returns the count removed.
    pub fn clear(&self) -> usize {
        let mut root = self.storage.lock();
        let Some(cache) = root
            .get_mut(&self.origin)
            .and_then(|caches| caches.get_mut(&self.name))
        else {
            return 0;
        };
        let removed = cache.entries.len();
        cache.entries.clear();
        removed
    }
}

fn cache_key(url: &str) -> Result<String, CacheStorageError> {
    let trimmed = url.trim();
    if !(trimmed.starts_with("http://") || trimmed.starts_with("https://")) {
        return Err(CacheStorageError::InvalidUrl(url.to_string()));
    }
    Ok(trimmed.split('#').next().unwrap_or(trimmed).to_string())
}

fn without_query(url: &str) -> String {
    url.trim()
        .split('#')
        .next()
        .unwrap_or(url)
        .split('?')
        .next()
        .unwrap_or(url)
        .to_string()
}

fn string_arg(value: Option<&JsValue>, what: &str) -> Result<String, JsError> {
    value
        .and_then(JsValue::as_str)
        .map(|text| text.to_string())
        .ok_or_else(|| JsError::new(format!("{what} must be a string")))
}

fn json_quote(text: &str) -> String {
    let mut out = String::with_capacity(text.len() + 2);
    out.push('"');
    for ch in text.chars() {
        match ch {
            '"' => out.push_str("\\\""),
            '\\' => out.push_str("\\\\"),
            '\n' => out.push_str("\\n"),
            '\r' => out.push_str("\\r"),
            '\t' => out.push_str("\\t"),
            c if (c as u32) < 0x20 => out.push_str(&format!("\\u{:04x}", c as u32)),
            c => out.push(c),
        }
    }
    out.push('"');
    out
}

fn json_array(items: &[String]) -> String {
    let quoted: Vec<String> = items.iter().map(|item| json_quote(item)).collect();
    format!("[{}]", quoted.join(","))
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::net::HeaderMap as NetHeaderMap;
    use crate::Page;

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

    #[test]
    fn cache_storage_is_origin_scoped_and_stores_responses() {
        let storage = CacheStorage::new();
        let cache = storage.open("https://example.com", "v1");
        assert!(storage.has("https://example.com", "v1"));
        assert_eq!(storage.keys("https://example.com"), vec!["v1"]);
        assert!(storage.keys("https://other.test").is_empty());

        cache
            .put(
                "https://example.com/app.js#frag",
                &response(
                    200,
                    &[
                        ("content-type", "text/javascript"),
                        ("set-cookie", "a=1; Path=/"),
                    ],
                    "code",
                ),
            )
            .unwrap();
        let matched = cache.match_response("https://example.com/app.js").unwrap();
        assert_eq!(matched.status, 200);
        assert_eq!(String::from_utf8_lossy(&matched.body), "code");
        assert_eq!(matched.headers.get("content-type"), Some("text/javascript"));
        assert!(!matched.from_cache);
        assert!(
            matched.headers.get("set-cookie").is_none(),
            "Set-Cookie is stripped"
        );
        assert_eq!(cache.keys(), vec!["https://example.com/app.js"]);

        cache
            .put(
                "https://example.com/app.js",
                &response(200, &[], "updated"),
            )
            .unwrap();
        assert_eq!(
            String::from_utf8_lossy(&cache.match_response("https://example.com/app.js").unwrap().body),
            "updated"
        );
        assert!(cache.delete("https://example.com/app.js#x"));
        assert!(cache.is_empty());
        assert!(storage.delete("https://example.com", "v1"));
        assert!(!storage.has("https://example.com", "v1"));
        assert!(!storage.delete("https://example.com", "v1"));
    }

    #[test]
    fn cache_storage_validates_urls_status_and_vary_star() {
        let storage = CacheStorage::new();
        let cache = storage.open("https://example.com", "v1");
        assert_eq!(
            cache.put("/relative", &response(200, &[], "x")),
            Err(CacheStorageError::InvalidUrl("/relative".to_string()))
        );
        assert_eq!(
            cache.put("ftp://example.com/a", &response(200, &[], "x")),
            Err(CacheStorageError::InvalidUrl("ftp://example.com/a".to_string()))
        );
        assert_eq!(
            cache.put("https://example.com/a", &response(206, &[], "part")),
            Err(CacheStorageError::UncacheableStatus(206))
        );
        assert_eq!(
            cache.put("https://example.com/a", &response(200, &[("vary", "*")], "x")),
            Err(CacheStorageError::VaryStar("https://example.com/a".to_string()))
        );
        cache
            .put("https://example.com/a?x=1", &response(200, &[], "one"))
            .unwrap();
        assert!(cache.match_response("https://example.com/a?y=2").is_none());
        assert_eq!(
            String::from_utf8_lossy(
                &cache
                    .match_ignore_search("https://example.com/a?y=2")
                    .unwrap()
                    .body
            ),
            "one"
        );
        assert_eq!(cache.clear(), 1);
        assert!(cache.is_empty());
    }

    #[test]
    fn cache_storage_host_functions_cross_the_runtime_seam() {
        use crate::runtime::test_support::RecordingRuntime;
        let storage = CacheStorage::new();
        let mut runtime = RecordingRuntime::new();
        storage
            .install_host_functions("https://example.com", &mut runtime)
            .unwrap();
        assert!(runtime
            .evals
            .iter()
            .any(|script| script.contains("jawnosCaches")));
        let shim = runtime
            .evals
            .iter()
            .find(|script| script.contains("globalThis.caches"))
            .expect("the async caches API shim is installed");
        assert!(shim.contains("Promise.resolve"), "the API returns promises");
        assert!(shim.contains("openAsyncCache"), "named caches are async handles");
        assert!(shim.contains("matchAll"), "Cache.matchAll is present");
        assert!(shim.contains("requestUrl"), "Request objects and URLs both match");

        runtime
            .call_global("__jawn_caches_open", &["v1".into()])
            .unwrap();
        runtime
            .call_global(
                "__jawn_caches_put",
                &[
                    "v1".into(),
                    "https://example.com/a.js".into(),
                    JsValue::Number(200.0),
                    "text/javascript".into(),
                    "console.log(1)".into(),
                ],
            )
            .unwrap();
        assert_eq!(
            runtime
                .call_global(
                    "__jawn_caches_match_status",
                    &["v1".into(), "https://example.com/a.js".into()],
                )
                .unwrap(),
            JsValue::Number(200.0)
        );
        assert_eq!(
            runtime
                .call_global(
                    "__jawn_caches_match_body",
                    &["v1".into(), "https://example.com/a.js".into()],
                )
                .unwrap(),
            JsValue::String("console.log(1)".into())
        );
        assert_eq!(
            runtime
                .call_global(
                    "__jawn_caches_match_type",
                    &["v1".into(), "https://example.com/a.js".into()],
                )
                .unwrap(),
            JsValue::String("text/javascript".into())
        );
        assert_eq!(
            runtime
                .call_global("__jawn_caches_keys_in", &["v1".into()])
                .unwrap(),
            JsValue::String("[\"https://example.com/a.js\"]".into())
        );
        assert_eq!(
            runtime
                .call_global("__jawn_caches_has", &["v1".into()])
                .unwrap(),
            JsValue::Bool(true)
        );
        assert_eq!(
            runtime
                .call_global(
                    "__jawn_caches_delete_entry",
                    &["v1".into(), "https://example.com/a.js".into()],
                )
                .unwrap(),
            JsValue::Bool(true)
        );
        assert_eq!(
            runtime
                .call_global("__jawn_caches_keys", &[])
                .unwrap(),
            JsValue::String("[\"v1\"]".into())
        );
        assert!(
            runtime
                .call_global("__jawn_caches_put", &["v1".into(), "/bad".into(), 200.0.into(), "".into(), "x".into()])
                .is_err()
        );
    }

    #[test]
    fn page_cache_storage_round_trips_through_the_page_api() {
        let page = Page::parse("<p>hi</p>");
        let cache = page
            .cache_storage
            .open("https://example.com", "assets");
        cache
            .put(
                "https://example.com/a.css",
                &response(200, &[("content-type", "text/css")], "body{}"),
            )
            .unwrap();
        assert_eq!(
            String::from_utf8_lossy(
                &page
                    .cache_storage
                    .open("https://example.com", "assets")
                    .match_response("https://example.com/a.css")
                    .unwrap()
                    .body
            ),
            "body{}"
        );
        let mut runtime = crate::runtime::test_support::RecordingRuntime::new();
        page.install_cache_storage_host_functions("https://example.com/page", &mut runtime)
            .unwrap();
        assert_eq!(
            runtime
                .call_global(
                    "__jawn_caches_match_body",
                    &["assets".into(), "https://example.com/a.css".into()],
                )
                .unwrap(),
            JsValue::String("body{}".into())
        );
        assert!(page
            .install_cache_storage_host_functions("not a url", &mut runtime)
            .is_err());
    }
}
