//! URL and URLSearchParams core for `jawn-web` (A4/A5).
//!
//! `Url` parses and resolves absolute/relative URLs against the page URL,
//! exposes the scheme/host/port/path/query/fragment parts and the canonical
//! `origin`/`href`, and `UrlSearchParams` parses, mutates and serializes query
//! strings with percent-encoding (`+` for space). `JAWNOS_URL_SHIM_JS`
//! installs `URL` and `URLSearchParams` over the `__jawn_url_*` host
//! functions.

use std::fmt;

use crate::net::resolve_url;
use crate::runtime::{JsError, JsRuntime, JsValue};
use crate::storage::parse_origin;

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum UrlError {
    InvalidUrl(String),
    InvalidPort(String),
    EmptyHostname,
}

impl fmt::Display for UrlError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            UrlError::InvalidUrl(url) => write!(f, "invalid URL: {url}"),
            UrlError::InvalidPort(port) => write!(f, "invalid URL port: {port}"),
            UrlError::EmptyHostname => f.write_str("URL hostname cannot be empty"),
        }
    }
}

impl std::error::Error for UrlError {}

/// A parsed URL with the fields page script expects.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Url {
    pub protocol: String,
    pub username: String,
    pub password: String,
    pub hostname: String,
    pub port: String,
    pub pathname: String,
    pub search: String,
    pub hash: String,
    pub origin: String,
}

impl Url {
    /// Parse `input` against an optional `base` URL.
    pub fn parse(input: &str, base: Option<&str>) -> Result<Url, UrlError> {
        let resolved = match base {
            Some(base) => resolve_url(base, input)
                .ok_or_else(|| UrlError::InvalidUrl(input.trim().to_string()))?,
            None => {
                let trimmed = input.trim();
                if !trimmed.contains("://") {
                    return Err(UrlError::InvalidUrl(trimmed.to_string()));
                }
                trimmed.to_string()
            }
        };
        let origin = parse_origin(&resolved)
            .ok_or_else(|| UrlError::InvalidUrl(input.trim().to_string()))?;
        let scheme = origin.scheme.clone();
        let hostname = origin.host.clone();
        let port = origin
            .port
            .map(|value| value.to_string())
            .unwrap_or_default();
        let origin_string = origin.as_string();
        let after_scheme = resolved
            .split_once("://")
            .map(|(_, rest)| rest)
            .unwrap_or("");
        let authority_end = after_scheme
            .find(['/', '?', '#'])
            .unwrap_or(after_scheme.len());
        let authority = &after_scheme[..authority_end];
        let (username, password) = match authority.rsplit_once('@') {
            Some((userinfo, _)) => match userinfo.split_once(':') {
                Some((user, pass)) => (user.to_string(), pass.to_string()),
                None => (userinfo.to_string(), String::new()),
            },
            None => (String::new(), String::new()),
        };
        let rest = &after_scheme[authority_end..];
        let (before_hash, hash_part) = match rest.split_once('#') {
            Some((left, right)) => (left, Some(right)),
            None => (rest, None),
        };
        let (path_part, search_part) = match before_hash.split_once('?') {
            Some((left, right)) => (left, Some(right)),
            None => (before_hash, None),
        };
        let pathname = if path_part.is_empty() {
            "/".to_string()
        } else {
            path_part.to_string()
        };
        let search = match search_part {
            Some(query) if !query.is_empty() => format!("?{query}"),
            _ => String::new(),
        };
        let hash = match hash_part {
            Some(fragment) if !fragment.is_empty() => format!("#{fragment}"),
            _ => String::new(),
        };
        Ok(Url {
            protocol: format!("{}:", scheme),
            username,
            password,
            hostname,
            port,
            pathname,
            search,
            hash,
            origin: origin_string,
        })
    }

    /// `hostname[:port]` (the empty port is omitted).
    pub fn host(&self) -> String {
        if self.port.is_empty() {
            self.hostname.clone()
        } else {
            format!("{}:{}", self.hostname, self.port)
        }
    }

    /// Canonical serialized URL.
    pub fn href(&self) -> String {
        let mut authority = String::new();
        if !self.username.is_empty() || !self.password.is_empty() {
            authority.push_str(&self.username);
            if !self.password.is_empty() {
                authority.push(':');
                authority.push_str(&self.password);
            }
            authority.push('@');
        }
        authority.push_str(&self.host());
        format!(
            "{}//{}{}{}{}",
            self.protocol, authority, self.pathname, self.search, self.hash
        )
    }

    pub fn set_pathname(&mut self, value: &str) -> Result<(), UrlError> {
        let trimmed = value.trim();
        if trimmed.is_empty() {
            self.pathname = "/".to_string();
        } else if trimmed.starts_with('/') {
            self.pathname = trimmed.to_string();
        } else {
            self.pathname = format!("/{trimmed}");
        }
        Ok(())
    }

    pub fn set_search(&mut self, value: &str) {
        let trimmed = value.trim();
        if trimmed.is_empty() || trimmed == "?" {
            self.search.clear();
        } else if let Some(rest) = trimmed.strip_prefix('?') {
            self.search = if rest.is_empty() {
                String::new()
            } else {
                format!("?{rest}")
            };
        } else {
            self.search = format!("?{trimmed}");
        }
    }

    pub fn set_hash(&mut self, value: &str) {
        let trimmed = value.trim();
        if trimmed.is_empty() || trimmed == "#" {
            self.hash.clear();
        } else if let Some(rest) = trimmed.strip_prefix('#') {
            self.hash = if rest.is_empty() {
                String::new()
            } else {
                format!("#{rest}")
            };
        } else {
            self.hash = format!("#{trimmed}");
        }
    }

    pub fn set_hostname(&mut self, value: &str) {
        let trimmed = value.trim().to_ascii_lowercase();
        if !trimmed.is_empty() {
            self.hostname = trimmed;
        }
    }

    pub fn set_port(&mut self, value: &str) -> Result<(), UrlError> {
        let trimmed = value.trim();
        if trimmed.is_empty() {
            self.port.clear();
            return Ok(());
        }
        let parsed = trimmed
            .parse::<u16>()
            .map_err(|_| UrlError::InvalidPort(trimmed.to_string()))?;
        let default_port = match self.protocol.as_str() {
            "http:" => 80,
            "https:" => 443,
            _ => 0,
        };
        self.port = if parsed == default_port {
            String::new()
        } else {
            parsed.to_string()
        };
        Ok(())
    }

    pub fn search_params(&self) -> UrlSearchParams {
        UrlSearchParams::parse(&self.search)
    }

    pub fn set_search_params(&mut self, params: &UrlSearchParams) {
        let query = params.to_query_string();
        self.search = if query.is_empty() {
            String::new()
        } else {
            format!("?{query}")
        };
    }

    fn json(&self) -> String {
        format!(
            "{{\"href\":{},\"protocol\":{},\"username\":{},\"password\":{},\
             \"host\":{},\"hostname\":{},\"port\":{},\"pathname\":{},\"search\":{},\
             \"hash\":{},\"origin\":{}}}",
            json_quote(&self.href()),
            json_quote(&self.protocol),
            json_quote(&self.username),
            json_quote(&self.password),
            json_quote(&self.host()),
            json_quote(&self.hostname),
            json_quote(&self.port),
            json_quote(&self.pathname),
            json_quote(&self.search),
            json_quote(&self.hash),
            json_quote(&self.origin)
        )
    }

    fn from_build(
        protocol: &str,
        hostname: &str,
        port: &str,
        pathname: &str,
        search: &str,
        hash: &str,
    ) -> Result<Url, UrlError> {
        let mut protocol = protocol.trim().to_ascii_lowercase();
        if !protocol.ends_with(':') {
            protocol.push(':');
        }
        let protocol = format!("{protocol}//");
        let hostname = hostname.trim().to_ascii_lowercase();
        if hostname.is_empty() {
            return Err(UrlError::EmptyHostname);
        }
        let port = port.trim();
        if !port.is_empty() && port.parse::<u16>().is_err() {
            return Err(UrlError::InvalidPort(port.to_string()));
        }
        let mut url = Url {
            protocol: protocol.trim_end_matches("//").to_string(),
            username: String::new(),
            password: String::new(),
            hostname,
            port: port.to_string(),
            pathname: String::new(),
            search: String::new(),
            hash: String::new(),
            origin: String::new(),
        };
        url.set_pathname(pathname)?;
        url.set_search(search);
        url.set_hash(hash);
        url.origin = format!("{}//{}", url.protocol, url.host());
        Ok(url)
    }
}

/// Ordered parsed/mutable query parameters.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct UrlSearchParams {
    pairs: Vec<(String, String)>,
}

impl UrlSearchParams {
    pub fn new() -> UrlSearchParams {
        UrlSearchParams::default()
    }

    pub fn parse(query: &str) -> UrlSearchParams {
        let trimmed = query.trim().trim_start_matches('?');
        let trimmed = trimmed.split('#').next().unwrap_or(trimmed);
        let mut pairs = Vec::new();
        if trimmed.is_empty() {
            return UrlSearchParams { pairs };
        }
        for part in trimmed.split('&') {
            if part.is_empty() {
                continue;
            }
            let (name, value) = match part.split_once('=') {
                Some((name, value)) => (name, value),
                None => (part, ""),
            };
            pairs.push((
                percent_decode_component(name),
                percent_decode_component(value),
            ));
        }
        UrlSearchParams { pairs }
    }

    pub fn append(&mut self, name: &str, value: &str) {
        self.pairs.push((name.to_string(), value.to_string()));
    }

    pub fn set(&mut self, name: &str, value: &str) {
        let mut first = None;
        let mut next = Vec::with_capacity(self.pairs.len() + 1);
        for (key, existing) in self.pairs.drain(..) {
            if key == name {
                if first.is_none() {
                    next.push((key, value.to_string()));
                    first = Some(());
                }
            } else {
                next.push((key, existing));
            }
        }
        if first.is_none() {
            next.push((name.to_string(), value.to_string()));
        }
        self.pairs = next;
    }

    pub fn delete(&mut self, name: &str) {
        self.pairs.retain(|(key, _)| key != name);
    }

    pub fn get(&self, name: &str) -> Option<&str> {
        self.pairs
            .iter()
            .find(|(key, _)| key == name)
            .map(|(_, value)| value.as_str())
    }

    pub fn get_all(&self, name: &str) -> Vec<&str> {
        self.pairs
            .iter()
            .filter(|(key, _)| key == name)
            .map(|(_, value)| value.as_str())
            .collect()
    }

    pub fn has(&self, name: &str) -> bool {
        self.pairs.iter().any(|(key, _)| key == name)
    }

    pub fn len(&self) -> usize {
        self.pairs.len()
    }

    pub fn is_empty(&self) -> bool {
        self.pairs.is_empty()
    }

    pub fn pairs(&self) -> &[(String, String)] {
        &self.pairs
    }

    pub fn sort(&mut self) {
        self.pairs.sort();
    }

    pub fn to_query_string(&self) -> String {
        self.pairs
            .iter()
            .map(|(name, value)| {
                format!(
                    "{}={}",
                    percent_encode_component(name),
                    percent_encode_component(value)
                )
            })
            .collect::<Vec<_>>()
            .join("&")
    }
}

/// `application/x-www-form-urlencoded` percent encoding (`+` for space).
pub fn percent_encode_component(text: &str) -> String {
    let mut out = String::with_capacity(text.len());
    for byte in text.as_bytes() {
        match *byte {
            b'A'..=b'Z' | b'a'..=b'z' | b'0'..=b'9' | b'-' | b'_' | b'.' | b'~' => {
                out.push(*byte as char)
            }
            b' ' => out.push('+'),
            other => out.push_str(&format!("%{other:02X}")),
        }
    }
    out
}

/// Percent-decode `text` (`+` becomes a space; an invalid `%` stays literal).
pub fn percent_decode_component(text: &str) -> String {
    let bytes = text.as_bytes();
    let mut out = Vec::with_capacity(bytes.len());
    let mut index = 0;
    while index < bytes.len() {
        match bytes[index] {
            b'+' => {
                out.push(b' ');
                index += 1;
            }
            b'%' if index + 2 < bytes.len() => {
                let high = hex_value(bytes[index + 1]);
                let low = hex_value(bytes[index + 2]);
                if let (Some(high), Some(low)) = (high, low) {
                    out.push((high << 4) | low);
                    index += 3;
                } else {
                    out.push(b'%');
                    index += 1;
                }
            }
            other => {
                out.push(other);
                index += 1;
            }
        }
    }
    String::from_utf8_lossy(&out).into_owned()
}

fn hex_value(byte: u8) -> Option<u8> {
    match byte {
        b'0'..=b'9' => Some(byte - b'0'),
        b'a'..=b'f' => Some(byte - b'a' + 10),
        b'A'..=b'F' => Some(byte - b'A' + 10),
        _ => None,
    }
}

/// Register the `__jawn_url_*` host functions and evaluate
/// `JAWNOS_URL_SHIM_JS`.
pub fn install_host_functions(runtime: &mut dyn JsRuntime) -> Result<(), JsError> {
    runtime.define_host_function(
        "__jawn_url_parse",
        crate::hardening::guard_host(Box::new(move |args| {
            let base = args
                .first()
                .and_then(JsValue::as_str)
                .map(|text| text.to_string());
            let input = string_arg(args.get(1), "URL input")?;
            let parsed = Url::parse(&input, base.as_deref())
                .map_err(|error| JsError::new(error.to_string()))?;
            Ok(JsValue::String(parsed.json()))
        })),
    )?;
    runtime.define_host_function(
        "__jawn_url_build",
        crate::hardening::guard_host(Box::new(move |args| {
            let protocol = string_arg(args.first(), "URL protocol")?;
            let hostname = string_arg(args.get(1), "URL hostname")?;
            let port = string_arg(args.get(2), "URL port")?;
            let pathname = string_arg(args.get(3), "URL pathname")?;
            let search = string_arg(args.get(4), "URL search")?;
            let hash = string_arg(args.get(5), "URL hash")?;
            let url = Url::from_build(&protocol, &hostname, &port, &pathname, &search, &hash)
                .map_err(|error| JsError::new(error.to_string()))?;
            Ok(JsValue::String(url.href()))
        })),
    )?;
    runtime.define_host_function(
        "__jawn_url_encode",
        crate::hardening::guard_host(Box::new(move |args| {
            let text = string_arg(args.first(), "URL encode text")?;
            Ok(JsValue::String(percent_encode_component(&text)))
        })),
    )?;
    runtime.define_host_function(
        "__jawn_url_decode",
        crate::hardening::guard_host(Box::new(move |args| {
            let text = string_arg(args.first(), "URL decode text")?;
            Ok(JsValue::String(percent_decode_component(&text)))
        })),
    )?;
    runtime.eval(JAWNOS_URL_SHIM_JS)?;
    Ok(())
}

/// JavaScript shim installing `URL` and `URLSearchParams`.
pub const JAWNOS_URL_SHIM_JS: &str = r##"
(function () {
  function encode(text) { return String(__jawn_url_encode(String(text))); }
  function decode(text) { return String(__jawn_url_decode(String(text))); }
  function URLSearchParams(init) {
    this._pairs = [];
    this._onChange = null;
    if (init === undefined || init === null) { return; }
    if (typeof init === "string") {
      this._parse(init);
    } else if (typeof init === "object") {
      if (Object.prototype.toString.call(init) === "[object Array]") {
        for (var i = 0; i < init.length; i++) {
          this.append(init[i][0], init[i][1]);
        }
      } else {
        var keys = Object.keys(init);
        for (var k = 0; k < keys.length; k++) {
          this.append(keys[k], init[keys[k]]);
        }
      }
    }
  }
  URLSearchParams.prototype = {
    _parse: function (text) {
      var raw = String(text);
      if (raw.charAt(0) === "?") { raw = raw.slice(1); }
      if (raw === "") { return; }
      var parts = raw.split("&");
      for (var i = 0; i < parts.length; i++) {
        if (parts[i] === "") { continue; }
        var eq = parts[i].indexOf("=");
        if (eq < 0) {
          this._pairs.push([decode(parts[i]), ""]);
        } else {
          this._pairs.push([
            decode(parts[i].slice(0, eq)),
            decode(parts[i].slice(eq + 1))
          ]);
        }
      }
    },
    _changed: function () {
      if (typeof this._onChange === "function") { this._onChange(this.toString()); }
    },
    append: function (name, value) {
      this._pairs.push([String(name), String(value)]);
      this._changed();
    },
    delete: function (name) {
      var key = String(name);
      this._pairs = this._pairs.filter(function (pair) { return pair[0] !== key; });
      this._changed();
    },
    get: function (name) {
      var key = String(name);
      for (var i = 0; i < this._pairs.length; i++) {
        if (this._pairs[i][0] === key) { return this._pairs[i][1]; }
      }
      return null;
    },
    getAll: function (name) {
      var key = String(name);
      var out = [];
      for (var i = 0; i < this._pairs.length; i++) {
        if (this._pairs[i][0] === key) { out.push(this._pairs[i][1]); }
      }
      return out;
    },
    has: function (name) {
      return this.get(name) !== null;
    },
    set: function (name, value) {
      var key = String(name);
      var text = String(value);
      var found = false;
      var next = [];
      for (var i = 0; i < this._pairs.length; i++) {
        if (this._pairs[i][0] === key) {
          if (!found) { next.push([key, text]); found = true; }
        } else {
          next.push(this._pairs[i]);
        }
      }
      if (!found) { next.push([key, text]); }
      this._pairs = next;
      this._changed();
    },
    sort: function () {
      this._pairs.sort(function (left, right) {
        if (left[0] < right[0]) { return -1; }
        if (left[0] > right[0]) { return 1; }
        if (left[1] < right[1]) { return -1; }
        if (left[1] > right[1]) { return 1; }
        return 0;
      });
      this._changed();
    },
    toString: function () {
      var out = [];
      for (var i = 0; i < this._pairs.length; i++) {
        out.push(encode(this._pairs[i][0]) + "=" + encode(this._pairs[i][1]));
      }
      return out.join("&");
    },
    forEach: function (callback) {
      for (var i = 0; i < this._pairs.length; i++) {
        callback(this._pairs[i][1], this._pairs[i][0], this);
      }
    }
  };

  function URL(input, base) {
    var parsed = JSON.parse(String(
      __jawn_url_parse(base === undefined || base === null ? null : String(base), String(input))
    ));
    this._fields = parsed;
    this.searchParams = new URLSearchParams(parsed.search);
    var self = this;
    this.searchParams._onChange = function (query) {
      self._fields.search = query === "" ? "" : "?" + query;
      self._sync();
    };
  }
  URL.prototype = {
    _sync: function () {
      this._fields.href = String(__jawn_url_build(
        this._fields.protocol,
        this._fields.hostname,
        this._fields.port,
        this._fields.pathname,
        this._fields.search,
        this._fields.hash
      ));
      this._fields.host = this._fields.hostname + (this._fields.port ? ":" + this._fields.port : "");
      this._fields.origin = this._fields.protocol + "//" + this._fields.host;
      return this._fields.href;
    },
    get href() { return this._fields.href; },
    set href(value) {
      var parsed = JSON.parse(String(__jawn_url_parse(null, String(value))));
      this._fields = parsed;
      this.searchParams = new URLSearchParams(parsed.search);
      var self = this;
      this.searchParams._onChange = function (query) {
        self._fields.search = query === "" ? "" : "?" + query;
        self._sync();
      };
    },
    get protocol() { return this._fields.protocol; },
    set protocol(value) {
      var text = String(value).toLowerCase();
      if (text.charAt(text.length - 1) !== ":") { text += ":"; }
      this._fields.protocol = text;
      this._sync();
    },
    get username() { return this._fields.username; },
    set username(value) { this._fields.username = String(value); this._sync(); },
    get password() { return this._fields.password; },
    set password(value) { this._fields.password = String(value); this._sync(); },
    get host() { return this._fields.host; },
    set host(value) {
      var text = String(value);
      var colon = text.lastIndexOf(":");
      if (colon > 0 && text.charAt(0) !== "[") {
        this._fields.hostname = text.slice(0, colon).toLowerCase();
        this._fields.port = text.slice(colon + 1);
      } else {
        this._fields.hostname = text.toLowerCase();
        this._fields.port = "";
      }
      this._sync();
    },
    get hostname() { return this._fields.hostname; },
    set hostname(value) { this._fields.hostname = String(value).toLowerCase(); this._sync(); },
    get port() { return this._fields.port; },
    set port(value) { this._fields.port = String(value); this._sync(); },
    get pathname() { return this._fields.pathname; },
    set pathname(value) {
      var text = String(value);
      if (text.charAt(0) !== "/") { text = "/" + text; }
      this._fields.pathname = text;
      this._sync();
    },
    get search() { return this._fields.search; },
    set search(value) {
      var text = String(value);
      if (text !== "" && text.charAt(0) !== "?") { text = "?" + text; }
      if (text === "?") { text = ""; }
      this._fields.search = text;
      this.searchParams = new URLSearchParams(text);
      var self = this;
      this.searchParams._onChange = function (query) {
        self._fields.search = query === "" ? "" : "?" + query;
        self._sync();
      };
      this._sync();
    },
    get hash() { return this._fields.hash; },
    set hash(value) {
      var text = String(value);
      if (text !== "" && text.charAt(0) !== "#") { text = "#" + text; }
      if (text === "#") { text = ""; }
      this._fields.hash = text;
      this._sync();
    },
    get origin() { return this._fields.origin; },
    toString: function () { return this._fields.href; },
    toJSON: function () { return this._fields.href; }
  };
  globalThis.URL = globalThis.URL || URL;
  globalThis.URLSearchParams = globalThis.URLSearchParams || URLSearchParams;
})();
"##;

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
    use crate::Page;

    #[test]
    fn url_parses_resolves_and_serializes_parts() {
        let url = Url::parse("https://user:pass@Example.COM:8443/a/b?x=1#top", None).unwrap();
        assert_eq!(url.protocol, "https:");
        assert_eq!(url.username, "user");
        assert_eq!(url.password, "pass");
        assert_eq!(url.hostname, "example.com");
        assert_eq!(url.port, "8443");
        assert_eq!(url.host(), "example.com:8443");
        assert_eq!(url.pathname, "/a/b");
        assert_eq!(url.search, "?x=1");
        assert_eq!(url.hash, "#top");
        assert_eq!(url.origin, "https://example.com:8443");
        assert_eq!(
            url.href(),
            "https://user:pass@example.com:8443/a/b?x=1#top"
        );

        let resolved = Url::parse("../next?q=2", Some("https://example.com/a/b/page")).unwrap();
        assert_eq!(resolved.href(), "https://example.com/a/next?q=2");
        assert_eq!(resolved.port, "");
        assert_eq!(resolved.origin, "https://example.com");

        let default_port = Url::parse("https://example.com:443/", None).unwrap();
        assert_eq!(default_port.port, "");
        assert_eq!(default_port.href(), "https://example.com/");

        assert!(matches!(
            Url::parse("/relative", None),
            Err(UrlError::InvalidUrl(_))
        ));

        let mut url = Url::parse("https://example.com/a", None).unwrap();
        url.set_pathname("b/c").unwrap();
        url.set_search("x=1");
        url.set_hash("#frag");
        assert_eq!(url.href(), "https://example.com/b/c?x=1#frag");
        url.set_port("8443").unwrap();
        assert_eq!(url.port, "8443");
        assert!(matches!(url.set_port("nope"), Err(UrlError::InvalidPort(_))));
        url.set_port("443").unwrap();
        assert_eq!(url.port, "");
        url.set_hostname("Other.TEST");
        assert_eq!(url.hostname, "other.test");
        let built = Url::from_build("https:", "example.com", "", "/a", "?x=1", "#h").unwrap();
        assert_eq!(built.href(), "https://example.com/a?x=1#h");
        assert!(matches!(
            Url::from_build("https:", "", "", "/", "", ""),
            Err(UrlError::EmptyHostname)
        ));
    }

    #[test]
    fn url_search_params_mutate_and_round_trip() {
        let mut params = UrlSearchParams::parse("?a=1&b=hello+world&a=2");
        assert_eq!(params.len(), 3);
        assert_eq!(params.get("a"), Some("1"));
        assert_eq!(params.get_all("a"), vec!["1", "2"]);
        assert_eq!(params.get("b"), Some("hello world"));
        assert!(params.has("a"));
        params.append("c", "x/y&z");
        params.set("a", "3");
        assert_eq!(params.get_all("a"), vec!["3"]);
        params.delete("b");
        assert!(!params.has("b"));
        assert_eq!(params.to_query_string(), "a=3&c=x%2Fy%26z");
        let mut sorted = UrlSearchParams::new();
        sorted.append("z", "1");
        sorted.append("a", "2");
        sorted.sort();
        assert_eq!(sorted.to_query_string(), "a=2&z=1");
        assert_eq!(percent_encode_component("a b/c"), "a+b%2Fc");
        assert_eq!(percent_decode_component("a+b%2Fc%zz"), "a b/c%zz");

        let mut url = Url::parse("https://example.com/p?x=1", None).unwrap();
        let mut params = url.search_params();
        params.set("y", "2");
        url.set_search_params(&params);
        assert_eq!(url.search, "?x=1&y=2");
        assert_eq!(url.href(), "https://example.com/p?x=1&y=2");
    }

    #[test]
    fn url_host_functions_cross_the_runtime_seam() {
        let mut runtime = RecordingRuntime::new();
        install_host_functions(&mut runtime).unwrap();
        let shim = runtime
            .evals
            .iter()
            .find(|script| script.contains("globalThis.URL"))
            .expect("the URL shim is installed");
        assert!(shim.contains("URLSearchParams"));
        assert!(shim.contains("__jawn_url_parse"));
        let parsed = runtime
            .call_global(
                "__jawn_url_parse",
                &[
                    "https://example.com/a/b".into(),
                    "../c?x=1".into(),
                ],
            )
            .unwrap();
        let parsed = parsed.as_str().unwrap();
        assert!(parsed.contains("\"href\":\"https://example.com/c?x=1\""), "{parsed}");
        assert!(parsed.contains("\"origin\":\"https://example.com\""), "{parsed}");
        assert_eq!(
            runtime
                .call_global(
                    "__jawn_url_build",
                    &[
                        "https:".into(),
                        "example.com".into(),
                        "".into(),
                        "/p".into(),
                        "?a=1".into(),
                        "#h".into(),
                    ],
                )
                .unwrap(),
            JsValue::String("https://example.com/p?a=1#h".into())
        );
        assert_eq!(
            runtime
                .call_global("__jawn_url_encode", &["a b/c".into()])
                .unwrap(),
            JsValue::String("a+b%2Fc".into())
        );
        assert_eq!(
            runtime
                .call_global("__jawn_url_decode", &["a+b%2Fc".into()])
                .unwrap(),
            JsValue::String("a b/c".into())
        );
        assert!(runtime
            .call_global("__jawn_url_parse", &[JsValue::Null, "/bad".into()])
            .is_err());
    }

    #[test]
    fn page_url_wiring_exposes_the_shim() {
        let page = Page::parse("<p>hi</p>");
        let mut runtime = RecordingRuntime::new();
        page.install_url_host_functions(&mut runtime).unwrap();
        assert!(runtime
            .evals
            .iter()
            .any(|script| script.contains("URLSearchParams")));
    }
}
