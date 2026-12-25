//! Cache Storage (the Service Worker Cache API core) for `jawn-web` (A5).
//!
//! Named caches belong to an origin and hold request-URL â `HttpResponse`
//! pairs. `put` refuses non-http(s) URLs, `206 Partial Content` responses and
//! `Vary: *` (as the browser Cache API does), strips `Set-Cookie` before
//! storing and replaces an existing entry at the same URL. Matching ignores
//! the URL fragment; `match_ignore_search` also ignores the query string.
//! Host functions (`__jawn_caches_*`) expose the store to page script;
//! `JAWNOS_CACHES_SHIM_JS` installs both the small synchronous `jawnosCaches`
//! helper and the Promise-returning asynchronous `caches` API (`open`/`has`/
//! `delete`/`keys`/`match` with async `Cache` `put`/`match`/`matchAll`/`keys`/
//! `delete`/`clear`).
//!
//! `save_to_path`/`load_from_path` persist the whole store (per origin, cache
//! name, request URL, status, headers and body) atomically in a versioned
//! binary file, so a service-worker cache survives a restart; a malformed file
//! is refused without touching the live caches.

use std::collections::BTreeMap;
use std::fmt;
use std::fs;
use std::io;
use std::path::Path;
use std::sync::{Arc, Mutex, MutexGuard};
use std::time::{SystemTime, UNIX_EPOCH};

use crate::net::{HeaderMap, HttpResponse};
use crate::runtime::{JsError, JsRuntime, JsValue};

const CACHE_STORAGE_MAGIC: &[u8] = b"JWCS1";
const MAX_CACHE_STORAGE_FILE_BYTES: usize = 64 * 1024 * 1024;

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

/// Cache query options (`Cache.match`/`CacheStorage.match`). The cache key is
/// the request URL, so `ignore_method` and `ignore_vary` are accepted for API
/// compatibility; `ignore_search` also matches ignoring the query string.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct CacheQueryOptions {
    pub ignore_search: bool,
    pub ignore_method: bool,
    pub ignore_vary: bool,
}

impl CacheQueryOptions {
    pub fn new() -> CacheQueryOptions {
        CacheQueryOptions::default()
    }

    pub fn with_ignore_search(mut self) -> CacheQueryOptions {
        self.ignore_search = true;
        self
    }

    pub fn with_ignore_method(mut self) -> CacheQueryOptions {
        self.ignore_method = true;
        self
    }

    pub fn with_ignore_vary(mut self) -> CacheQueryOptions {
        self.ignore_vary = true;
        self
    }
}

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

    /// Match a stored response in `name` for `origin` with query options.
    pub fn match_request(
        &self,
        origin: &str,
        name: &str,
        request_url: &str,
        options: &CacheQueryOptions,
    ) -> Option<HttpResponse> {
        self.open(origin, name).match_request(request_url, options)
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

    /// Total stored entries across every origin and cache.
    pub fn len(&self) -> usize {
        self.lock()
            .values()
            .flat_map(|caches| caches.values())
            .map(|cache| cache.entries.len())
            .sum()
    }

    pub fn is_empty(&self) -> bool {
        self.len() == 0
    }

    /// Persist every origin, cache name, request URL, status, header and body
    /// to `path` atomically (temp file + rename); returns the entry count.
    pub fn save_to_path(&self, path: impl AsRef<Path>) -> io::Result<usize> {
        let (out, count) = {
            let root = self.lock();
            let mut out = Vec::new();
            out.extend_from_slice(CACHE_STORAGE_MAGIC);
            let origins: Vec<(&String, &BTreeMap<String, NamedCache>)> = root.iter().collect();
            out.extend_from_slice(&(origins.len() as u32).to_le_bytes());
            for (origin, caches) in origins {
                put_str(&mut out, origin);
                out.extend_from_slice(&(caches.len() as u32).to_le_bytes());
                for (name, cache) in caches {
                    put_str(&mut out, name);
                    out.extend_from_slice(&(cache.entries.len() as u32).to_le_bytes());
                    for (key, response) in &cache.entries {
                        encode_response(&mut out, key, response);
                    }
                }
            }
            let count: usize = root
                .values()
                .flat_map(|caches| caches.values())
                .map(|cache| cache.entries.len())
                .sum();
            (out, count)
        };
        let path = path.as_ref();
        if let Some(parent) = path.parent() {
            if !parent.as_os_str().is_empty() {
                fs::create_dir_all(parent)?;
            }
        }
        let nanos = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .map(|elapsed| elapsed.as_nanos())
            .unwrap_or(0);
        let file_name = path
            .file_name()
            .map(|name| name.to_string_lossy().into_owned())
            .unwrap_or_else(|| "cache_storage".to_string());
        let temp = path.with_file_name(format!(
            ".{file_name}.{}.{nanos}.tmp",
            std::process::id()
        ));
        if let Err(error) = fs::write(&temp, &out) {
            let _ = fs::remove_file(&temp);
            return Err(error);
        }
        if let Err(error) = fs::rename(&temp, path) {
            let _ = fs::remove_file(&temp);
            return Err(error);
        }
        Ok(count)
    }

    /// Replace the live store with the file at `path`; a malformed or truncated
    /// file returns `InvalidData` without touching the current caches.
    pub fn load_from_path(&self, path: impl AsRef<Path>) -> io::Result<usize> {
        let bytes = fs::read(path)?;
        if bytes.len() > MAX_CACHE_STORAGE_FILE_BYTES {
            return Err(invalid_data("cache storage file is too large"));
        }
        if !bytes.starts_with(CACHE_STORAGE_MAGIC) {
            return Err(invalid_data("cache storage file has the wrong magic"));
        }
        let mut cursor = CsCursor {
            bytes: &bytes[CACHE_STORAGE_MAGIC.len()..],
            pos: 0,
        };
        let origin_count = cursor.u32()? as usize;
        if origin_count > 10_000 {
            return Err(invalid_data("cache storage origin count is implausible"));
        }
        let mut loaded: BTreeMap<String, BTreeMap<String, NamedCache>> = BTreeMap::new();
        let mut count = 0usize;
        for _ in 0..origin_count {
            let origin = cursor.string()?;
            let cache_count = cursor.u32()? as usize;
            if cache_count > 10_000 {
                return Err(invalid_data("cache storage cache count is implausible"));
            }
            let mut caches = BTreeMap::new();
            for _ in 0..cache_count {
                let name = cursor.string()?;
                let entry_count = cursor.u32()? as usize;
                if entry_count > 1_000_000 {
                    return Err(invalid_data("cache storage entry count is implausible"));
                }
                let mut named = NamedCache::default();
                for _ in 0..entry_count {
                    let (key, response) = decode_response(&mut cursor)?;
                    named.entries.insert(key, response);
                    count += 1;
                }
                caches.insert(name, named);
            }
            if !caches.is_empty() {
                loaded.insert(origin, caches);
            }
        }
        if cursor.pos != cursor.bytes.len() {
            return Err(invalid_data("cache storage file has trailing bytes"));
        }
        *self.lock() = loaded;
        Ok(count)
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
            crate::hardening::guard_host(Box::new(move |args| {
                let name = string_arg(args.first(), "cache name")?;
                storage.open(&scope, &name);
                Ok(JsValue::Undefined)
            })),
        )?;
        let storage = self.clone();
        let scope = origin.to_string();
        runtime.define_host_function(
            "__jawn_caches_has",
            crate::hardening::guard_host(Box::new(move |args| {
                let name = string_arg(args.first(), "cache name")?;
                Ok(JsValue::Bool(storage.has(&scope, &name)))
            })),
        )?;
        let storage = self.clone();
        let scope = origin.to_string();
        runtime.define_host_function(
            "__jawn_caches_delete",
            crate::hardening::guard_host(Box::new(move |args| {
                let name = string_arg(args.first(), "cache name")?;
                Ok(JsValue::Bool(storage.delete(&scope, &name)))
            })),
        )?;
        let storage = self.clone();
        let scope = origin.to_string();
        runtime.define_host_function(
            "__jawn_caches_keys",
            crate::hardening::guard_host(Box::new(move |_args| {
                Ok(JsValue::String(json_array(&storage.keys(&scope))))
            })),
        )?;
        let storage = self.clone();
        let scope = origin.to_string();
        runtime.define_host_function(
            "__jawn_caches_put",
            crate::hardening::guard_host(Box::new(move |args| {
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
            })),
        )?;
        let storage = self.clone();
        let scope = origin.to_string();
        runtime.define_host_function(
            "__jawn_caches_match_status",
            crate::hardening::guard_host(Box::new(move |args| {
                let name = string_arg(args.first(), "cache name")?;
                let url = string_arg(args.get(1), "cache request URL")?;
                let options = cache_options_arg(args, 2);
                let status = storage
                    .open(&scope, &name)
                    .match_request(&url, &options)
                    .map_or(0.0, |response| response.status as f64);
                Ok(JsValue::Number(status))
            })),
        )?;
        let storage = self.clone();
        let scope = origin.to_string();
        runtime.define_host_function(
            "__jawn_caches_match_body",
            crate::hardening::guard_host(Box::new(move |args| {
                let name = string_arg(args.first(), "cache name")?;
                let url = string_arg(args.get(1), "cache request URL")?;
                let options = cache_options_arg(args, 2);
                Ok(
                    match storage.open(&scope, &name).match_request(&url, &options) {
                        Some(response) => {
                            JsValue::String(String::from_utf8_lossy(&response.body).into_owned())
                        }
                        None => JsValue::Null,
                    },
                )
            })),
        )?;
        let storage = self.clone();
        let scope = origin.to_string();
        runtime.define_host_function(
            "__jawn_caches_match_type",
            crate::hardening::guard_host(Box::new(move |args| {
                let name = string_arg(args.first(), "cache name")?;
                let url = string_arg(args.get(1), "cache request URL")?;
                let options = cache_options_arg(args, 2);
                Ok(
                    match storage
                        .open(&scope, &name)
                        .match_request(&url, &options)
                        .and_then(|response| {
                            response.headers.get("content-type").map(str::to_string)
                        }) {
                        Some(content_type) => JsValue::String(content_type),
                        None => JsValue::Null,
                    },
                )
            })),
        )?;
        let storage = self.clone();
        let scope = origin.to_string();
        runtime.define_host_function(
            "__jawn_caches_delete_entry",
            crate::hardening::guard_host(Box::new(move |args| {
                let name = string_arg(args.first(), "cache name")?;
                let url = string_arg(args.get(1), "cache request URL")?;
                Ok(JsValue::Bool(storage.open(&scope, &name).delete(&url)))
            })),
        )?;
        let storage = self.clone();
        let scope = origin.to_string();
        runtime.define_host_function(
            "__jawn_caches_keys_in",
            crate::hardening::guard_host(Box::new(move |args| {
                let name = string_arg(args.first(), "cache name")?;
                Ok(JsValue::String(json_array(
                    &storage.open(&scope, &name).keys(),
                )))
            })),
        )?;
        let storage = self.clone();
        let scope = origin.to_string();
        runtime.define_host_function(
            "__jawn_caches_clear_entries",
            crate::hardening::guard_host(Box::new(move |args| {
                let name = string_arg(args.first(), "cache name")?;
                Ok(JsValue::Number(
                    storage.open(&scope, &name).clear() as f64
                ))
            })),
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
  function requestMatches(stored, wanted, options) {
    var left = String(stored);
    var right = String(wanted);
    if (options && options.ignoreSearch) {
      left = left.split('#')[0].split('?')[0];
      right = right.split('#')[0].split('?')[0];
    } else {
      left = left.split('#')[0];
      right = right.split('#')[0];
    }
    return left === right;
  }
  function queryFlags(options) {
    options = options || {};
    return [ !!options.ignoreSearch, !!options.ignoreMethod, !!options.ignoreVary ];
  }
  function matchResponse(key, url, options) {
    var flags = queryFlags(options);
    var status = Number(__jawn_caches_match_status(
      key, String(url), flags[0], flags[1], flags[2]));
    if (status === 0) { return null; }
    var body = __jawn_caches_match_body(
      key, String(url), flags[0], flags[1], flags[2]);
    var type = __jawn_caches_match_type(
      key, String(url), flags[0], flags[1], flags[2]);
    return makeResponse(url, status, body, type);
  }
  function openAsyncCache(key) {
    var cache = {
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
      match: function (request, options) {
        return promise(function () {
          return matchResponse(key, requestUrl(request), options);
        });
      },
      matchAll: function (request, options) {
        return promise(function () {
          var urls = JSON.parse(String(__jawn_caches_keys_in(key)));
          var out = [];
          for (var i = 0; i < urls.length; i++) {
            if (request !== undefined && request !== null
                && !requestMatches(urls[i], requestUrl(request), options)) {
              continue;
            }
            var response = matchResponse(key, urls[i], options);
            if (response) { out.push(response); }
          }
          return out;
        });
      },
      add: function (request) {
        if (typeof globalThis.fetch !== 'function') {
          return Promise.reject(new Error('fetch is unavailable'));
        }
        return globalThis.fetch(request).then(function (response) {
          if (!response || !response.ok) {
            throw new Error('cache add failed');
          }
          return cache.put(request, response).then(function () { return undefined; });
        });
      },
      addAll: function (requests) {
        if (!Array.isArray(requests)) {
          return Promise.reject(new TypeError('addAll needs an array of requests'));
        }
        var chain = Promise.resolve();
        for (var i = 0; i < requests.length; i++) {
          chain = chain.then((function (request) {
            return function () { return cache.add(request); };
          })(requests[i]));
        }
        return chain;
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
    return cache;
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
    match: function (request, options) {
      return promise(function () {
        var url = requestUrl(request);
        var names = JSON.parse(String(__jawn_caches_keys()));
        for (var i = 0; i < names.length; i++) {
          var found = matchResponse(names[i], url, options);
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

    /// Match a stored response by URL with query options.
    pub fn match_request(
        &self,
        request_url: &str,
        options: &CacheQueryOptions,
    ) -> Option<HttpResponse> {
        if options.ignore_search {
            self.match_ignore_search(request_url)
        } else {
            self.match_response(request_url)
        }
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

fn invalid_data(message: &str) -> io::Error {
    io::Error::new(io::ErrorKind::InvalidData, message)
}

fn put_str(out: &mut Vec<u8>, value: &str) {
    out.extend_from_slice(&(value.len() as u32).to_le_bytes());
    out.extend_from_slice(value.as_bytes());
}

fn encode_response(out: &mut Vec<u8>, key: &str, response: &HttpResponse) {
    put_str(out, key);
    out.extend_from_slice(&response.status.to_le_bytes());
    put_str(out, &response.status_text);
    put_str(out, &response.url);
    let headers: Vec<(&str, &str)> = response.headers.iter().collect();
    out.extend_from_slice(&(headers.len() as u32).to_le_bytes());
    for (name, value) in headers {
        put_str(out, name);
        put_str(out, value);
    }
    out.extend_from_slice(&(response.body.len() as u32).to_le_bytes());
    out.extend_from_slice(&response.body);
}

struct CsCursor<'a> {
    bytes: &'a [u8],
    pos: usize,
}

impl<'a> CsCursor<'a> {
    fn take(&mut self, length: usize) -> io::Result<&'a [u8]> {
        let remaining = self.bytes.len().saturating_sub(self.pos);
        if length > remaining {
            return Err(invalid_data("cache storage file is truncated"));
        }
        let slice = &self.bytes[self.pos..self.pos + length];
        self.pos += length;
        Ok(slice)
    }

    fn u32(&mut self) -> io::Result<u32> {
        let bytes = self.take(4)?;
        Ok(u32::from_le_bytes([bytes[0], bytes[1], bytes[2], bytes[3]]))
    }

    fn string(&mut self) -> io::Result<String> {
        let length = self.u32()? as usize;
        if length > 16 * 1024 * 1024 {
            return Err(invalid_data("cache storage string is too large"));
        }
        let bytes = self.take(length)?;
        String::from_utf8(bytes.to_vec())
            .map_err(|_| invalid_data("cache storage string is not UTF-8"))
    }

    fn bytes(&mut self) -> io::Result<Vec<u8>> {
        let length = self.u32()? as usize;
        Ok(self.take(length)?.to_vec())
    }
}

fn decode_response(cursor: &mut CsCursor<'_>) -> io::Result<(String, HttpResponse)> {
    let key = cursor.string()?;
    let status_bytes = cursor.take(2)?;
    let status = u16::from_le_bytes([status_bytes[0], status_bytes[1]]);
    let status_text = cursor.string()?;
    let url = cursor.string()?;
    let header_count = cursor.u32()? as usize;
    if header_count > 1024 {
        return Err(invalid_data("too many cache storage headers"));
    }
    let mut headers = HeaderMap::new();
    for _ in 0..header_count {
        let name = cursor.string()?;
        let value = cursor.string()?;
        headers.append(&name, &value);
    }
    let body = cursor.bytes()?;
    Ok((
        key,
        HttpResponse {
            status,
            status_text,
            headers,
            body,
            url,
            from_cache: false,
        },
    ))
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

fn cache_options_arg(args: &[JsValue], offset: usize) -> CacheQueryOptions {
    let flag = |index: usize| match args.get(offset + index) {
        Some(JsValue::Bool(value)) => *value,
        Some(JsValue::Number(value)) => *value != 0.0,
        _ => false,
    };
    CacheQueryOptions {
        ignore_search: flag(0),
        ignore_method: flag(1),
        ignore_vary: flag(2),
    }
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

    #[test]
    fn cache_storage_persists_to_disk_and_refuses_corrupt_files() {
        let dir = std::env::temp_dir();
        let path = dir.join(format!(
            "jawn-cache-storage-{}-{}.bin",
            std::process::id(),
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .map(|elapsed| elapsed.as_nanos())
                .unwrap_or(0)
        ));
        let storage = CacheStorage::new();
        let cache = storage.open("https://example.com", "v1");
        cache
            .put(
                "https://example.com/a.js",
                &response(200, &[("content-type", "text/javascript")], "let a = 1;"),
            )
            .unwrap();
        cache
            .put(
                "https://example.com/b.css",
                &response(200, &[("content-type", "text/css")], "body{}"),
            )
            .unwrap();
        storage.open("https://other.test", "v2");
        assert_eq!(storage.len(), 2);
        assert_eq!(storage.save_to_path(&path).unwrap(), 2);

        let loaded = CacheStorage::new();
        assert_eq!(loaded.load_from_path(&path).unwrap(), 2);
        assert_eq!(loaded.keys("https://example.com"), vec!["v1".to_string()]);
        assert_eq!(loaded.keys("https://other.test"), vec!["v2".to_string()]);
        let restored = loaded
            .open("https://example.com", "v1")
            .match_response("https://example.com/a.js")
            .unwrap();
        assert_eq!(restored.status, 200);
        assert_eq!(restored.text(), "let a = 1;");
        assert_eq!(restored.headers.get("content-type"), Some("text/javascript"));

        // A corrupt file leaves the live store alone; a wrong magic is refused.
        let before = loaded.len();
        let mut corrupt = fs::read(&path).unwrap();
        let last = corrupt.len() - 1;
        corrupt[last] ^= 0x55;
        let bad_path = dir.join(format!("jawn-cache-storage-bad-{}.bin", std::process::id()));
        fs::write(&bad_path, &corrupt).unwrap();
        assert!(loaded.load_from_path(&bad_path).is_err());
        assert_eq!(loaded.len(), before);
        fs::write(&bad_path, b"NOTMAGIC").unwrap();
        assert!(loaded.load_from_path(&bad_path).is_err());
        assert_eq!(loaded.len(), before);
        let _ = fs::remove_file(&path);
        let _ = fs::remove_file(&bad_path);
    }

    #[test]
    fn cache_storage_query_options_and_add_all_shim() {
        let storage = CacheStorage::new();
        let cache = storage.open("https://app.test", "v1");
        cache
            .put(
                "https://app.test/a.js?v=1",
                &response(200, &[("content-type", "text/javascript")], "a"),
            )
            .unwrap();
        assert!(cache
            .match_request("https://app.test/a.js?v=2", &CacheQueryOptions::default())
            .is_none());
        let ignored = CacheQueryOptions::new().with_ignore_search();
        assert_eq!(
            cache
                .match_request("https://app.test/a.js?v=2", &ignored)
                .unwrap()
                .text(),
            "a"
        );
        assert!(ignored.ignore_search && !ignored.ignore_method && !ignored.ignore_vary);
        assert!(CacheQueryOptions::new().with_ignore_method().ignore_method);
        assert!(CacheQueryOptions::new().with_ignore_vary().ignore_vary);
        assert_eq!(
            storage
                .match_request(
                    "https://app.test",
                    "v1",
                    "https://app.test/a.js?v=9",
                    &ignored,
                )
                .unwrap()
                .status,
            200
        );

        let mut runtime = crate::runtime::test_support::RecordingRuntime::new();
        storage
            .install_host_functions("https://app.test", &mut runtime)
            .unwrap();
        let shim = runtime
            .evals
            .iter()
            .find(|script| script.contains("globalThis.caches"))
            .expect("the async caches API shim is installed");
        assert!(shim.contains("ignoreSearch"), "match options reach the shim");
        assert!(shim.contains("addAll"), "Cache.addAll is installed");
        assert!(shim.contains("cache.add(request)"), "Cache.add is installed");
        // Host match honours the ignore-search flag.
        assert_eq!(
            runtime
                .call_global(
                    "__jawn_caches_match_status",
                    &[
                        "v1".into(),
                        "https://app.test/a.js?v=9".into(),
                        JsValue::Bool(true),
                        JsValue::Bool(false),
                        JsValue::Bool(false),
                    ]
                )
                .unwrap(),
            JsValue::Number(200.0)
        );
        assert_eq!(
            runtime
                .call_global(
                    "__jawn_caches_match_status",
                    &["v1".into(), "https://app.test/a.js?v=9".into()]
                )
                .unwrap(),
            JsValue::Number(0.0)
        );
    }
}
