//! Origin-scoped browser storage for `jawn-web` (A5): URLs and origins, a
//! cookie jar, and `localStorage`/`sessionStorage` semantics.
//!
//! The engine keeps storage as plain Rust state owned by the host so the
//! network layer, page scripts and the Android/Linux shells share one model.
//! Origins are `scheme://host[:port]` with default ports dropped; cookies
//! follow host-only/domain, path, `Secure` and `Max-Age` rules; Web Storage is
//! a per-origin key/value map with a quota. Host functions
//! (`__jawn_storage_*`, `__jawn_cookie_*`) expose the state to page script
//! through the `JsRuntime` seam and `STORAGE_SHIM_JS` installs the
//! `localStorage`/`sessionStorage` globals on top of them. A durable `Profile`
//! persists persistent cookies and per-origin `localStorage` to disk and
//! restores them into a fresh jar/storage (session cookies and
//! `sessionStorage` drop on load, like a browser restart).

use std::collections::BTreeMap;
use std::fmt;
use std::fs;
use std::path::Path;
use std::sync::{Arc, Mutex, MutexGuard};
use std::time::{SystemTime, UNIX_EPOCH};

use crate::hardening::{with_host_boundary, BoundaryError};
use crate::runtime::{JsError, JsRuntime, JsValue};

/// Default per-origin, per-area Web Storage quota (5 MiB of key+value bytes).
pub const DEFAULT_STORAGE_QUOTA_BYTES: usize = 5 * 1024 * 1024;

/// JavaScript that installs `localStorage` and `sessionStorage` over the
/// `__jawn_storage_*` host functions.
pub const STORAGE_SHIM_JS: &str = r#"
(function () {
  function make(name) {
    var api = {
      getItem: function (k) {
        var v = __jawn_storage_get(name, String(k));
        return v === null ? null : String(v);
      },
      setItem: function (k, v) { __jawn_storage_set(name, String(k), String(v)); },
      removeItem: function (k) { __jawn_storage_remove(name, String(k)); },
      clear: function () { __jawn_storage_clear(name); },
      key: function (i) {
        var v = __jawn_storage_key(name, i);
        return v === null ? null : String(v);
      }
    };
    Object.defineProperty(api, "length", {
      get: function () { return __jawn_storage_length(name); }
    });
    return api;
  }
  globalThis.localStorage = make("local");
  globalThis.sessionStorage = make("session");
})();
"#;

fn now_seconds() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|elapsed| elapsed.as_secs())
        .unwrap_or(0)
}

/// A parsed origin: lowercase scheme and host, explicit non-default port.
#[derive(Clone, Debug, PartialEq, Eq, Hash)]
pub struct Origin {
    pub scheme: String,
    pub host: String,
    pub port: Option<u16>,
}

impl Origin {
    pub fn as_string(&self) -> String {
        match self.port {
            Some(port) => format!("{}://{}:{}", self.scheme, self.host, port),
            None => format!("{}://{}", self.scheme, self.host),
        }
    }
}

/// Parse the origin of an absolute `scheme://host[:port]/...` URL. Default
/// ports (80 for http, 443 for https) are dropped and userinfo is ignored.
pub fn parse_origin(url: &str) -> Option<Origin> {
    let trimmed = url.trim();
    let (scheme, rest) = trimmed.split_once("://")?;
    let scheme = scheme.to_ascii_lowercase();
    if scheme.is_empty() {
        return None;
    }
    let authority = rest.split(['/', '?', '#']).next().unwrap_or("");
    let host_port = authority.rsplit('@').next().unwrap_or(authority);
    if host_port.is_empty() {
        return None;
    }
    let (host, port) = if host_port.starts_with('[') {
        let end = host_port.find(']')?;
        let host = host_port[..=end].to_ascii_lowercase();
        let tail = &host_port[end + 1..];
        let port = if tail.is_empty() {
            None
        } else if let Some(digits) = tail.strip_prefix(':') {
            Some(digits.parse::<u16>().ok()?)
        } else {
            return None;
        };
        (host, port)
    } else if let Some((host, digits)) = host_port.rsplit_once(':') {
        let port = if digits.is_empty() {
            None
        } else {
            Some(digits.parse::<u16>().ok()?)
        };
        (host.to_ascii_lowercase(), port)
    } else {
        (host_port.to_ascii_lowercase(), None)
    };
    if host.is_empty() {
        return None;
    }
    let port = match (scheme.as_str(), port) {
        ("http", Some(80)) => None,
        ("https", Some(443)) => None,
        _ => port,
    };
    Some(Origin { scheme, host, port })
}

/// The canonical origin string for a URL.
pub fn origin_of(url: &str) -> Option<String> {
    parse_origin(url).map(|origin| origin.as_string())
}

/// The request path of a URL (without query or fragment), defaulting to `/`.
pub fn url_path(url: &str) -> String {
    let trimmed = url.trim();
    let Some((_, rest)) = trimmed.split_once("://") else {
        return "/".to_string();
    };
    let authority_end = rest.find(['/', '?', '#']).unwrap_or(rest.len());
    let after_authority = &rest[authority_end..];
    if !after_authority.starts_with('/') {
        return "/".to_string();
    }
    let path_end = after_authority.find(['?', '#']).unwrap_or(after_authority.len());
    let path = &after_authority[..path_end];
    if path.is_empty() {
        "/".to_string()
    } else {
        path.to_string()
    }
}

/// True for a public suffix that must not be accepted as a cookie `Domain`
/// attribute: every single-label name (a TLD) plus a built-in subset of common
/// multi-label public suffixes. This is a pragmatic backstop until the full
/// Public Suffix List ships with the engine.
const PUBLIC_SUFFIXES: &[&str] = &[
    "ac.jp",
    "ac.nz",
    "ac.uk",
    "amazonaws.com",
    "appspot.com",
    "azurewebsites.net",
    "blogspot.com",
    "cloudfront.net",
    "co.il",
    "co.in",
    "co.jp",
    "co.kr",
    "co.nz",
    "co.uk",
    "co.za",
    "com.au",
    "com.br",
    "com.cn",
    "com.hk",
    "com.mx",
    "com.sg",
    "com.tr",
    "firebaseapp.com",
    "github.io",
    "gitlab.io",
    "gov.uk",
    "herokuapp.com",
    "ne.jp",
    "net.au",
    "net.nz",
    "org.au",
    "org.nz",
    "org.uk",
    "pages.dev",
    "web.app",
    "workers.dev",
];

/// True when `domain` is a public suffix (a single-label TLD or a known
/// multi-label suffix) and therefore cannot be a cookie Domain attribute.
pub fn is_public_suffix(domain: &str) -> bool {
    let domain = domain.trim().trim_start_matches('.').to_ascii_lowercase();
    if domain.is_empty() {
        return true;
    }
    !domain.contains('.') || PUBLIC_SUFFIXES.contains(&domain.as_str())
}

/// The registrable site used for SameSite checks: an IP address as itself,
/// otherwise the public suffix plus one label below it.
fn registrable_site(host: &str) -> String {
    let host = host.trim().trim_start_matches('.').to_ascii_lowercase();
    if host.parse::<std::net::IpAddr>().is_ok() {
        return host;
    }
    let labels: Vec<&str> = host.split('.').filter(|label| !label.is_empty()).collect();
    if labels.len() <= 2 {
        return labels.join(".");
    }
    let last_two = format!(
        "{}.{}",
        labels[labels.len() - 2],
        labels[labels.len() - 1]
    );
    if is_public_suffix(&last_two) && labels.len() >= 3 {
        format!("{}.{}", labels[labels.len() - 3], last_two)
    } else {
        last_two
    }
}

/// The schemeful site used as a cookie partition key: scheme plus
/// registrable site.
pub fn site_of(url: &str) -> Option<String> {
    let origin = parse_origin(url)?;
    Some(format!(
        "{}://{}",
        origin.scheme,
        registrable_site(&origin.host)
    ))
}

/// True when two URLs share a scheme and registrable site (schemeful
/// same-site, RFC 6265bis).
pub fn is_same_site(a: &str, b: &str) -> bool {
    let (Some(a), Some(b)) = (parse_origin(a), parse_origin(b)) else {
        return false;
    };
    a.scheme == b.scheme && registrable_site(&a.host) == registrable_site(&b.host)
}

fn domain_matches(host: &str, domain: &str) -> bool {
    if host == domain {
        return true;
    }
    host.len() > domain.len()
        && host.ends_with(domain)
        && host.as_bytes()[host.len() - domain.len() - 1] == b'.'
}

fn path_matches(cookie_path: &str, request_path: &str) -> bool {
    if request_path == cookie_path {
        return true;
    }
    if !request_path.starts_with(cookie_path) {
        return false;
    }
    cookie_path.ends_with('/')
        || request_path.as_bytes().get(cookie_path.len()) == Some(&b'/')
}

/// Parse a cookie `Expires` date (RFC 1123 / RFC 850 / asctime shapes such as
/// `Wed, 21 Oct 2015 07:28:00 GMT` or `21-Oct-15 07:28:00`) to unix seconds.
fn parse_cookie_expires(value: &str) -> Option<u64> {
    let normalized = value.replace([',', '-'], " ");
    let tokens: Vec<String> = normalized
        .split_whitespace()
        .map(|token| token.to_ascii_lowercase())
        .collect();
    let month_index = tokens.iter().position(|token| month_number(token).is_some())?;
    let month = month_number(&tokens[month_index])?;
    let day = tokens[..month_index]
        .iter()
        .rev()
        .find_map(|token| parse_date_number(token, 1, 31))?;
    let year = tokens[month_index + 1..]
        .iter()
        .find_map(|token| parse_cookie_year(token))?;
    if day > days_in_month(month, year) {
        return None;
    }
    let (hour, minute, second) = tokens.iter().find_map(|token| parse_cookie_time(token))?;
    let days = days_from_civil(year, month, day);
    if days < 0 {
        return None;
    }
    Some(
        (days as u64) * 86_400
            + (hour as u64) * 3_600
            + (minute as u64) * 60
            + second as u64,
    )
}

fn month_number(token: &str) -> Option<u32> {
    match token {
        "jan" => Some(1),
        "feb" => Some(2),
        "mar" => Some(3),
        "apr" => Some(4),
        "may" => Some(5),
        "jun" => Some(6),
        "jul" => Some(7),
        "aug" => Some(8),
        "sep" => Some(9),
        "oct" => Some(10),
        "nov" => Some(11),
        "dec" => Some(12),
        _ => None,
    }
}

fn parse_date_number(token: &str, min: u32, max: u32) -> Option<u32> {
    if token.is_empty() || !token.bytes().all(|byte| byte.is_ascii_digit()) {
        return None;
    }
    let number = token.parse::<u32>().ok()?;
    if number >= min && number <= max {
        Some(number)
    } else {
        None
    }
}

fn parse_cookie_year(token: &str) -> Option<i32> {
    if token.is_empty() || !token.bytes().all(|byte| byte.is_ascii_digit()) {
        return None;
    }
    let number = token.parse::<i32>().ok()?;
    match token.len() {
        4 => Some(number),
        2 => Some(if number >= 70 { 1900 + number } else { 2000 + number }),
        _ => None,
    }
}

fn parse_cookie_time(token: &str) -> Option<(u32, u32, u32)> {
    let mut parts = token.split(':');
    let hour = parts.next()?;
    let minute = parts.next()?;
    let second = parts.next()?;
    if parts.next().is_some() {
        return None;
    }
    let hour = parse_date_number(hour, 0, 23)?;
    let minute = parse_date_number(minute, 0, 59)?;
    let second = parse_date_number(second, 0, 60)?.min(59);
    Some((hour, minute, second))
}

fn days_in_month(month: u32, year: i32) -> u32 {
    match month {
        1 | 3 | 5 | 7 | 8 | 10 | 12 => 31,
        4 | 6 | 9 | 11 => 30,
        2 => {
            let leap = (year % 4 == 0 && year % 100 != 0) || year % 400 == 0;
            if leap {
                29
            } else {
                28
            }
        }
        _ => 30,
    }
}

/// Days since 1970-01-01 for a proleptic Gregorian civil date.
fn days_from_civil(year: i32, month: u32, day: u32) -> i64 {
    let y = year as i64 - if month <= 2 { 1 } else { 0 };
    let era = if y >= 0 { y } else { y - 399 } / 400;
    let yoe = y - era * 400;
    let mp = ((month + 9) % 12) as i64;
    let doy = (153 * mp + 2) / 5 + day as i64 - 1;
    let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy;
    era * 146_097 + doe - 719_468
}

fn default_cookie_path(request_path: &str) -> String {
    if !request_path.starts_with('/') {
        return "/".to_string();
    }
    match request_path.rfind('/') {
        Some(index) if index > 0 => request_path[..index].to_string(),
        _ => "/".to_string(),
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum SameSite {
    Strict,
    Lax,
    None,
}

/// One stored cookie.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Cookie {
    pub name: String,
    pub value: String,
    /// Lowercase cookie domain without a leading dot.
    pub domain: String,
    /// True when no `Domain` attribute was sent (exact host match only).
    pub host_only: bool,
    pub path: String,
    pub secure: bool,
    pub http_only: bool,
    pub same_site: SameSite,
    /// Unix seconds when the cookie expires; `None` is a session cookie.
    pub expires_at: Option<u64>,
    /// True for a CHIPS partitioned cookie (`Partitioned` attribute).
    pub partitioned: bool,
    /// Top-level site the partitioned cookie is bound to.
    pub partition_key: Option<String>,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum CookieError {
    InvalidUrl(String),
    InvalidCookie(String),
    Blocked(String),
}

impl fmt::Display for CookieError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            CookieError::InvalidUrl(url) => write!(f, "invalid cookie URL: {url}"),
            CookieError::InvalidCookie(reason) => write!(f, "invalid cookie: {reason}"),
            CookieError::Blocked(reason) => write!(f, "cookie blocked by policy: {reason}"),
        }
    }
}

impl std::error::Error for CookieError {}

/// The house cookie policy (A4.4): which cookies the engine agrees to keep.
///
/// The default is permissive for old profiles and tests; `house()` refuses
/// page-written cookies, caps the jar and cookie value size, and can allow or
/// block hosts. The engine is not a standard browser cookie jar.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct CookiePolicy {
    pub accept_http_cookies: bool,
    pub accept_script_cookies: bool,
    pub expose_cookies_to_script: bool,
    pub allowed_domains: Vec<String>,
    pub blocked_domains: Vec<String>,
    pub max_cookies: usize,
    pub max_cookie_value_bytes: usize,
    /// Refuse cookies for a site other than the page's own site (house
    /// default); cross-site `SameSite=None` cookies are dropped too.
    pub block_third_party: bool,
}

impl Default for CookiePolicy {
    fn default() -> CookiePolicy {
        CookiePolicy::permissive()
    }
}

impl CookiePolicy {
    pub fn permissive() -> CookiePolicy {
        CookiePolicy {
            accept_http_cookies: true,
            accept_script_cookies: true,
            expose_cookies_to_script: true,
            allowed_domains: Vec::new(),
            blocked_domains: Vec::new(),
            max_cookies: 3000,
            max_cookie_value_bytes: 4096,
            block_third_party: false,
        }
    }

    /// The house default: server cookies are accepted up to a small budget,
    /// page-script cookies are refused, and non-HttpOnly cookies are readable.
    pub fn house() -> CookiePolicy {
        CookiePolicy {
            accept_http_cookies: true,
            accept_script_cookies: false,
            expose_cookies_to_script: true,
            allowed_domains: Vec::new(),
            blocked_domains: Vec::new(),
            max_cookies: 50,
            max_cookie_value_bytes: 512,
            block_third_party: true,
        }
    }

    /// Refuse every cookie and hide the jar from page script.
    pub fn strict() -> CookiePolicy {
        CookiePolicy {
            accept_http_cookies: false,
            accept_script_cookies: false,
            expose_cookies_to_script: false,
            allowed_domains: Vec::new(),
            blocked_domains: Vec::new(),
            max_cookies: 0,
            max_cookie_value_bytes: 0,
            block_third_party: true,
        }
    }

    /// Turn the third-party cookie block on or off.
    pub fn with_third_party_blocking(mut self, block: bool) -> CookiePolicy {
        self.block_third_party = block;
        self
    }

    pub fn allow_domain(mut self, domain: &str) -> CookiePolicy {
        self.allowed_domains.push(domain.to_ascii_lowercase());
        self
    }

    pub fn block_domain(mut self, domain: &str) -> CookiePolicy {
        self.blocked_domains.push(domain.to_ascii_lowercase());
        self
    }

    pub fn allows_host(&self, host: &str) -> bool {
        let host = host.to_ascii_lowercase();
        if self
            .blocked_domains
            .iter()
            .any(|domain| domain_matches(&host, domain))
        {
            return false;
        }
        if self.allowed_domains.is_empty() {
            return true;
        }
        self.allowed_domains
            .iter()
            .any(|domain| domain_matches(&host, domain))
    }
}

/// A shareable cookie jar: one instance is cloned into host functions and
/// shared with the network layer and page script.
#[derive(Clone, Debug)]
pub struct CookieJar {
    cookies: Arc<Mutex<Vec<Cookie>>>,
    policy: Arc<Mutex<CookiePolicy>>,
}

impl Default for CookieJar {
    fn default() -> CookieJar {
        CookieJar::with_policy(CookiePolicy::permissive())
    }
}

impl CookieJar {
    pub fn new() -> CookieJar {
        CookieJar::default()
    }

    /// A jar governed by a house cookie policy.
    pub fn with_policy(policy: CookiePolicy) -> CookieJar {
        CookieJar {
            cookies: Arc::new(Mutex::new(Vec::new())),
            policy: Arc::new(Mutex::new(policy)),
        }
    }

    pub fn policy(&self) -> CookiePolicy {
        self.policy
            .lock()
            .unwrap_or_else(|poison| poison.into_inner())
            .clone()
    }

    pub fn set_policy(&self, policy: CookiePolicy) {
        *self
            .policy
            .lock()
            .unwrap_or_else(|poison| poison.into_inner()) = policy;
    }

    fn lock(&self) -> MutexGuard<'_, Vec<Cookie>> {
        self.cookies
            .lock()
            .unwrap_or_else(|poison| poison.into_inner())
    }

    pub fn len(&self) -> usize {
        self.lock().len()
    }

    /// A snapshot of every stored cookie (including expired entries).
    pub fn all_cookies(&self) -> Vec<Cookie> {
        self.lock().clone()
    }

    /// Replace the whole jar, e.g. when restoring a saved profile.
    pub fn replace_cookies(&self, cookies: Vec<Cookie>) {
        *self.lock() = cookies;
    }

    pub fn is_empty(&self) -> bool {
        self.len() == 0
    }

    pub fn clear(&self) {
        self.lock().clear();
    }

    /// Store one `Set-Cookie` header value for a URL. Returns the stored cookie,
    /// or `None` when `Max-Age <= 0` deleted an existing cookie.
    pub fn store_set_cookie(
        &self,
        url: &str,
        header: &str,
        now: u64,
    ) -> Result<Option<Cookie>, CookieError> {
        self.store_cookie(url, header, now, true, None)
    }

    /// Store one `Set-Cookie` header value with an explicit top-level site
    /// for CHIPS `Partitioned` cookies.
    pub fn store_set_cookie_partitioned(
        &self,
        url: &str,
        header: &str,
        top_level_url: Option<&str>,
        now: u64,
    ) -> Result<Option<Cookie>, CookieError> {
        self.store_cookie(url, header, now, true, top_level_url)
    }

    /// Store a cookie set by page script (`document.cookie` /
    /// `__jawn_cookie_set`). The non-HTTP API cannot create an HttpOnly cookie
    /// and cannot overwrite or delete an existing HttpOnly cookie (RFC 6265).
    pub fn store_cookie_from_script(
        &self,
        url: &str,
        header: &str,
        now: u64,
    ) -> Result<Option<Cookie>, CookieError> {
        self.store_cookie(url, header, now, false, None)
    }

    fn store_cookie(
        &self,
        url: &str,
        header: &str,
        now: u64,
        from_http: bool,
        top_level_url: Option<&str>,
    ) -> Result<Option<Cookie>, CookieError> {
        let origin = parse_origin(url).ok_or_else(|| CookieError::InvalidUrl(url.to_string()))?;
        let policy = self.policy();
        if from_http {
            if !policy.accept_http_cookies {
                return Err(CookieError::Blocked("HTTP cookies are refused".to_string()));
            }
        } else if !policy.accept_script_cookies {
            return Err(CookieError::Blocked("script cookies are refused".to_string()));
        }
        if !policy.allows_host(&origin.host) {
            return Err(CookieError::Blocked(format!(
                "cookie host {} is not allowed",
                origin.host
            )));
        }
        let mut parts = header.split(';');
        let pair = parts.next().unwrap_or("").trim();
        let (name, value) = pair
            .split_once('=')
            .ok_or_else(|| CookieError::InvalidCookie(format!("missing '=' in {pair:?}")))?;
        let name = name.trim();
        if name.is_empty() {
            return Err(CookieError::InvalidCookie("empty cookie name".to_string()));
        }
        let value = value.trim().to_string();
        if value.len() > policy.max_cookie_value_bytes {
            return Err(CookieError::Blocked(format!(
                "cookie value exceeds {} bytes",
                policy.max_cookie_value_bytes
            )));
        }
        let request_path = url_path(url);
        let mut path: Option<String> = None;
        let mut domain_attr: Option<String> = None;
        let mut secure = false;
        let mut http_only = false;
        let mut same_site = SameSite::Lax;
        let mut max_age: Option<i64> = None;
        let mut expires_attr: Option<u64> = None;
        let mut partitioned = false;
        for attribute in parts {
            let attribute = attribute.trim();
            if attribute.is_empty() {
                continue;
            }
            let (key, val) = match attribute.split_once('=') {
                Some((key, val)) => (key.trim().to_ascii_lowercase(), val.trim().to_string()),
                None => (attribute.to_ascii_lowercase(), String::new()),
            };
            match key.as_str() {
                "path" if val.starts_with('/') => path = Some(val),
                "domain" if !val.is_empty() => {
                    domain_attr = Some(val.trim_start_matches('.').to_ascii_lowercase());
                }
                "secure" => secure = true,
                "httponly" => http_only = true,
                "samesite" => {
                    same_site = match val.to_ascii_lowercase().as_str() {
                        "strict" => SameSite::Strict,
                        "none" => SameSite::None,
                        _ => SameSite::Lax,
                    };
                }
                "max-age" => {
                    if let Ok(seconds) = val.parse::<i64>() {
                        max_age = Some(seconds);
                    }
                }
                "expires" => {
                    if let Some(when) = parse_cookie_expires(&val) {
                        expires_attr = Some(when);
                    }
                }
                "partitioned" => partitioned = true,
                _ => {}
            }
        }
        // HttpOnly is only honoured from a real HTTP Set-Cookie response;
        // document.cookie cannot set the attribute.
        let http_only = from_http && http_only;
        if same_site == SameSite::None && !secure {
            return Err(CookieError::InvalidCookie(
                "SameSite=None requires Secure".to_string(),
            ));
        }
        if partitioned && !secure {
            return Err(CookieError::InvalidCookie(
                "Partitioned cookies require Secure".to_string(),
            ));
        }
        let has_domain_attribute = domain_attr.is_some();
        let (host_only, domain) = match domain_attr {
            Some(domain) => {
                // Refuse public suffixes (a TLD such as "com" or a multi-label
                // suffix such as "co.uk") as a Domain attribute, so a cookie
                // cannot become a supercookie for an entire public suffix.
                if is_public_suffix(&domain) {
                    return Err(CookieError::InvalidCookie(format!(
                        "refusing cookie for public suffix {domain:?}"
                    )));
                }
                if !domain_matches(&origin.host, &domain) {
                    return Err(CookieError::InvalidCookie(format!(
                        "domain {domain} does not match host {}",
                        origin.host
                    )));
                }
                (false, domain)
            }
            None => (true, origin.host.clone()),
        };
        let path = path.unwrap_or_else(|| default_cookie_path(&request_path));
        // RFC 6265bis cookie name prefixes: `__Secure-` requires Secure and
        // `__Host-` also requires Path=/ with no Domain attribute (host-only).
        if let Some(prefix) = ["__Secure-", "__Host-"]
            .iter()
            .find(|prefix| name.starts_with(**prefix))
        {
            if !secure {
                return Err(CookieError::InvalidCookie(format!(
                    "{prefix} cookie must be Secure"
                )));
            }
            if *prefix == "__Host-" {
                if has_domain_attribute {
                    return Err(CookieError::InvalidCookie(
                        "__Host- cookie must not set Domain".to_string(),
                    ));
                }
                if path != "/" {
                    return Err(CookieError::InvalidCookie(
                        "__Host- cookie must use Path=/".to_string(),
                    ));
                }
            }
        }
        let expires_at = match max_age {
            Some(seconds) if seconds > 0 => Some(now.saturating_add(seconds as u64)),
            Some(_) => None,
            None => expires_attr,
        };
        let partition_key = if partitioned {
            Some(
                top_level_url
                    .and_then(site_of)
                    .unwrap_or_else(|| site_of(url).unwrap_or_else(|| origin.as_string())),
            )
        } else {
            None
        };
        let mut cookies = self.lock();
        if !from_http {
            // RFC 6265: the non-HTTP (document.cookie) API must not evict or
            // replace an existing HttpOnly cookie.
            let protected = cookies.iter().any(|existing| {
                existing.http_only
                    && existing.name == name
                    && existing.domain == domain
                    && existing.path == path
                    && existing.partitioned == partitioned
                    && existing.partition_key == partition_key
            });
            if protected {
                return Ok(None);
            }
        }
        cookies.retain(|cookie| {
            !(cookie.name == name
                && cookie.domain == domain
                && cookie.path == path
                && cookie.partitioned == partitioned
                && cookie.partition_key == partition_key)
        });
        if matches!(max_age, Some(seconds) if seconds <= 0)
            || expires_at.map_or(false, |expires| expires <= now)
        {
            return Ok(None);
        }
        if cookies.len() >= policy.max_cookies {
            return Err(CookieError::Blocked(format!(
                "cookie jar limit {} reached",
                policy.max_cookies
            )));
        }
        let cookie = Cookie {
            name: name.to_string(),
            value,
            domain,
            host_only,
            path,
            secure,
            http_only,
            same_site,
            expires_at,
            partitioned,
            partition_key,
        };
        cookies.push(cookie.clone());
        Ok(Some(cookie))
    }

    /// Matching, unexpired cookies for a URL ordered by longest path first,
    /// then name.
    pub fn cookies_for(&self, url: &str, now: u64) -> Vec<Cookie> {
        let Some(origin) = parse_origin(url) else {
            return Vec::new();
        };
        let request_path = url_path(url);
        let mut matched: Vec<Cookie> = self
            .lock()
            .iter()
            .filter(|cookie| {
                if cookie.expires_at.map_or(false, |expires| expires <= now) {
                    return false;
                }
                if cookie.secure && origin.scheme != "https" {
                    return false;
                }
                let host_matches = if cookie.host_only {
                    cookie.domain == origin.host
                } else {
                    domain_matches(&origin.host, &cookie.domain)
                };
                host_matches && path_matches(&cookie.path, &request_path)
            })
            .cloned()
            .collect();
        matched.sort_by(|a, b| {
            b.path
                .len()
                .cmp(&a.path.len())
                .then_with(|| a.name.cmp(&b.name))
        });
        matched
    }

    /// The `Cookie` request header value for a URL.
    pub fn header_for(&self, url: &str, now: u64) -> String {
        self.cookies_for(url, now)
            .into_iter()
            .filter(|cookie| !cookie.partitioned)
            .map(|cookie| format!("{}={}", cookie.name, cookie.value))
            .collect::<Vec<_>>()
            .join("; ")
    }

    /// Matching cookies for a request made from `top_level_url` (RFC 6265bis
    /// SameSite, plus the house third-party block). `method` and
    /// `top_level_navigation` decide whether a Lax cookie rides along on a
    /// cross-site top-level safe navigation.
    pub fn cookies_for_request(
        &self,
        url: &str,
        top_level_url: Option<&str>,
        method: &str,
        top_level_navigation: bool,
        now: u64,
    ) -> Vec<Cookie> {
        let mut matched = self.cookies_for(url, now);
        let Some(top) = top_level_url else {
            matched.retain(|cookie| !cookie.partitioned);
            return matched;
        };
        let top_site = site_of(top);
        matched.retain(|cookie| {
            !cookie.partitioned || cookie.partition_key.as_deref() == top_site.as_deref()
        });
        let same_site = is_same_site(top, url);
        if !same_site && self.policy().block_third_party {
            return Vec::new();
        }
        let safe_navigation = top_level_navigation
            && matches!(method.trim().to_ascii_uppercase().as_str(), "GET" | "HEAD");
        matched.retain(|cookie| {
            if same_site {
                return true;
            }
            match cookie.same_site {
                SameSite::None => true,
                SameSite::Strict => false,
                SameSite::Lax => safe_navigation,
            }
        });
        matched
    }

    /// The `Cookie` header value for a request made from `top_level_url`,
    /// applying SameSite and the third-party policy to the matched cookies.
    pub fn header_for_request(
        &self,
        url: &str,
        top_level_url: Option<&str>,
        method: &str,
        top_level_navigation: bool,
        now: u64,
    ) -> String {
        self.cookies_for_request(url, top_level_url, method, top_level_navigation, now)
            .into_iter()
            .map(|cookie| format!("{}={}", cookie.name, cookie.value))
            .collect::<Vec<_>>()
            .join("; ")
    }

    /// The `Cookie` header visible to page JavaScript (`document.cookie` /
    /// `__jawn_cookie_header`): HttpOnly cookies are never exposed to script,
    /// even though they are still attached to network requests by
    /// [`CookieJar::header_for`].
    pub fn header_for_script(&self, url: &str, now: u64) -> String {
        if !self.policy().expose_cookies_to_script {
            return String::new();
        }
        let page_site = site_of(url);
        self.cookies_for(url, now)
            .into_iter()
            .filter(|cookie| !cookie.http_only)
            .filter(|cookie| {
                !cookie.partitioned || cookie.partition_key.as_deref() == page_site.as_deref()
            })
            .map(|cookie| format!("{}={}", cookie.name, cookie.value))
            .collect::<Vec<_>>()
            .join("; ")
    }

    /// Drop expired cookies and return how many were removed.
    pub fn prune_expired(&self, now: u64) -> usize {
        let mut cookies = self.lock();
        let before = cookies.len();
        cookies.retain(|cookie| !cookie.expires_at.map_or(false, |expires| expires <= now));
        before - cookies.len()
    }

    /// Install the `__jawn_cookie_header`/`__jawn_cookie_set` host functions.
    pub fn install_host_functions(
        &self,
        url: &str,
        runtime: &mut dyn JsRuntime,
    ) -> Result<(), JsError> {
        let jar = self.clone();
        let page_url = url.to_string();
        runtime.define_host_function(
            "__jawn_cookie_header",
            Box::new(move |args| {
                with_host_boundary(args, 0, 0, |_| {
                    Ok(JsValue::String(jar.header_for_script(&page_url, now_seconds())))
                })
            }),
        )?;
        let jar = self.clone();
        let page_url = url.to_string();
        runtime.define_host_function(
            "__jawn_cookie_set",
            Box::new(move |args| {
                with_host_boundary(args, 1, 1, |arguments| {
                    let header = arguments.string(0).map_err(boundary_error)?;
                    jar.store_cookie_from_script(&page_url, header, now_seconds())
                        .map_err(|error| JsError::new(error.to_string()))?;
                    Ok(JsValue::Undefined)
                })
            }),
        )?;
        Ok(())
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, PartialOrd, Ord)]
pub enum StorageArea {
    Local,
    Session,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum StorageError {
    QuotaExceeded {
        used: usize,
        requested: usize,
        quota: usize,
    },
    NotAllowed(String),
}

impl fmt::Display for StorageError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            StorageError::QuotaExceeded {
                used,
                requested,
                quota,
            } => write!(
                f,
                "storage quota exceeded: {used} + {requested} > {quota} bytes"
            ),
            StorageError::NotAllowed(reason) => write!(f, "storage refused: {reason}"),
        }
    }
}

impl std::error::Error for StorageError {}

#[derive(Debug, Default)]
struct OriginBuckets {
    local: BTreeMap<String, String>,
    session: BTreeMap<String, String>,
}

impl OriginBuckets {
    fn area(&self, area: StorageArea) -> &BTreeMap<String, String> {
        match area {
            StorageArea::Local => &self.local,
            StorageArea::Session => &self.session,
        }
    }

    fn area_mut(&mut self, area: StorageArea) -> &mut BTreeMap<String, String> {
        match area {
            StorageArea::Local => &mut self.local,
            StorageArea::Session => &mut self.session,
        }
    }
}

/// The house storage policy (A4.4): per-origin quota, area allowlist,
/// LRU eviction under the quota and ephemeral profiles. Empty
/// `allowed_origins` means every origin.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct StoragePolicy {
    pub allow_local: bool,
    pub allow_session: bool,
    pub quota_bytes: usize,
    pub allowed_origins: Vec<String>,
    /// Evict least-recently-used entries in the same origin/area to admit a
    /// new write instead of refusing it (A4.4 storage eviction).
    pub evict_on_quota: bool,
}

impl Default for StoragePolicy {
    fn default() -> StoragePolicy {
        StoragePolicy::permissive()
    }
}

impl StoragePolicy {
    pub fn permissive() -> StoragePolicy {
        StoragePolicy {
            allow_local: true,
            allow_session: true,
            quota_bytes: DEFAULT_STORAGE_QUOTA_BYTES,
            allowed_origins: Vec::new(),
            evict_on_quota: false,
        }
    }

    /// The house default: both areas, a 1 MiB quota, every origin allowed
    /// until a profile narrows it.
    pub fn house() -> StoragePolicy {
        StoragePolicy {
            allow_local: true,
            allow_session: true,
            quota_bytes: 1024 * 1024,
            allowed_origins: Vec::new(),
            evict_on_quota: true,
        }
    }

    /// Session-only storage: localStorage is refused.
    pub fn ephemeral() -> StoragePolicy {
        StoragePolicy {
            allow_local: false,
            allow_session: true,
            quota_bytes: 256 * 1024,
            allowed_origins: Vec::new(),
            evict_on_quota: true,
        }
    }

    pub fn strict() -> StoragePolicy {
        StoragePolicy {
            allow_local: false,
            allow_session: false,
            quota_bytes: 0,
            allowed_origins: Vec::new(),
            evict_on_quota: false,
        }
    }

    /// Turn LRU quota eviction on or off for this policy.
    pub fn with_eviction(mut self, evict_on_quota: bool) -> StoragePolicy {
        self.evict_on_quota = evict_on_quota;
        self
    }

    pub fn allow_origin(mut self, origin: &str) -> StoragePolicy {
        self.allowed_origins.push(origin.to_string());
        self
    }

    pub fn allows_origin(&self, origin: &str) -> bool {
        self.allowed_origins.is_empty()
            || self.allowed_origins.iter().any(|allowed| allowed == origin)
    }

    pub fn allows_area(&self, origin: &str, area: StorageArea) -> bool {
        if !self.allows_origin(origin) {
            return false;
        }
        match area {
            StorageArea::Local => self.allow_local,
            StorageArea::Session => self.allow_session,
        }
    }
}

#[derive(Debug)]
struct StorageState {
    quota_bytes: usize,
    policy: StoragePolicy,
    origins: BTreeMap<String, OriginBuckets>,
    /// Last-use sequence per `(origin, area, key)` for LRU quota eviction.
    recency: BTreeMap<(String, StorageArea, String), u64>,
    clock: u64,
}

impl Default for StorageState {
    fn default() -> StorageState {
        StorageState {
            quota_bytes: DEFAULT_STORAGE_QUOTA_BYTES,
            policy: StoragePolicy::permissive(),
            origins: BTreeMap::new(),
            recency: BTreeMap::new(),
            clock: 0,
        }
    }
}

/// Per-origin `localStorage`/`sessionStorage`. Clones share the same state so
/// host functions and the host shell see one map.
#[derive(Clone, Debug, Default)]
pub struct Storage {
    inner: Arc<Mutex<StorageState>>,
}

impl Storage {
    pub fn new() -> Storage {
        Storage::default()
    }

    /// A storage with a custom per-origin, per-area byte quota.
    pub fn with_quota(quota_bytes: usize) -> Storage {
        let mut policy = StoragePolicy::permissive();
        policy.quota_bytes = quota_bytes;
        Storage {
            inner: Arc::new(Mutex::new(StorageState {
                quota_bytes,
                policy,
                origins: BTreeMap::new(),
                recency: BTreeMap::new(),
                clock: 0,
            })),
        }
    }

    /// A storage governed by a house storage policy.
    pub fn with_policy(policy: StoragePolicy) -> Storage {
        let quota_bytes = policy.quota_bytes;
        Storage {
            inner: Arc::new(Mutex::new(StorageState {
                quota_bytes,
                policy,
                origins: BTreeMap::new(),
                recency: BTreeMap::new(),
                clock: 0,
            })),
        }
    }

    pub fn policy(&self) -> StoragePolicy {
        self.lock().policy.clone()
    }

    pub fn set_policy(&self, policy: StoragePolicy) {
        let mut state = self.lock();
        state.quota_bytes = policy.quota_bytes;
        state.policy = policy;
    }

    fn lock(&self) -> MutexGuard<'_, StorageState> {
        self.inner
            .lock()
            .unwrap_or_else(|poison| poison.into_inner())
    }

    fn used_bytes(state: &StorageState, origin: &str, area: StorageArea) -> usize {
        state
            .origins
            .get(origin)
            .map_or(0, |buckets| {
                buckets
                    .area(area)
                    .iter()
                    .map(|(key, value)| key.len() + value.len())
                    .sum()
            })
    }

    pub fn get_item(&self, origin: &str, area: StorageArea, key: &str) -> Option<String> {
        let mut state = self.lock();
        if !state.policy.allows_area(origin, area) {
            return None;
        }
        let value = state
            .origins
            .get(origin)
            .and_then(|buckets| buckets.area(area).get(key))
            .cloned();
        if value.is_some() {
            state.clock += 1;
            let clock = state.clock;
            state
                .recency
                .insert((origin.to_string(), area, key.to_string()), clock);
        }
        value
    }

    pub fn set_item(
        &self,
        origin: &str,
        area: StorageArea,
        key: &str,
        value: &str,
    ) -> Result<(), StorageError> {
        let mut state = self.lock();
        if !state.policy.allows_area(origin, area) {
            return Err(StorageError::NotAllowed(format!(
                "{origin} {area:?} storage is refused"
            )));
        }
        let used = Storage::used_bytes(&state, origin, area);
        let existing = state
            .origins
            .get(origin)
            .and_then(|buckets| buckets.area(area).get(key))
            .map_or(0, |old| key.len() + old.len());
        let requested = key.len() + value.len();
        let mut projected = used - existing + requested;
        if projected > state.quota_bytes {
            if !state.policy.evict_on_quota || requested > state.quota_bytes {
                return Err(StorageError::QuotaExceeded {
                    used,
                    requested,
                    quota: state.quota_bytes,
                });
            }
            while projected > state.quota_bytes {
                let candidate = {
                    let recency = &state.recency;
                    match state.origins.get(origin) {
                        Some(buckets) => buckets
                            .area(area)
                            .keys()
                            .filter(|candidate| candidate.as_str() != key)
                            .min_by_key(|candidate| {
                                recency
                                    .get(&(origin.to_string(), area, (*candidate).clone()))
                                    .copied()
                                    .unwrap_or(0)
                            })
                            .cloned(),
                        None => None,
                    }
                };
                let Some(old_key) = candidate else {
                    break;
                };
                let old_size = state
                    .origins
                    .get(origin)
                    .and_then(|buckets| buckets.area(area).get(&old_key))
                    .map_or(0, |old| old_key.len() + old.len());
                if let Some(buckets) = state.origins.get_mut(origin) {
                    buckets.area_mut(area).remove(&old_key);
                }
                state
                    .recency
                    .remove(&(origin.to_string(), area, old_key));
                projected = projected.saturating_sub(old_size);
            }
            if projected > state.quota_bytes {
                return Err(StorageError::QuotaExceeded {
                    used,
                    requested,
                    quota: state.quota_bytes,
                });
            }
        }
        state.clock += 1;
        let clock = state.clock;
        state
            .origins
            .entry(origin.to_string())
            .or_default()
            .area_mut(area)
            .insert(key.to_string(), value.to_string());
        state
            .recency
            .insert((origin.to_string(), area, key.to_string()), clock);
        Ok(())
    }

    pub fn remove_item(&self, origin: &str, area: StorageArea, key: &str) {
        let mut state = self.lock();
        state
            .recency
            .remove(&(origin.to_string(), area, key.to_string()));
        if let Some(buckets) = state.origins.get_mut(origin) {
            buckets.area_mut(area).remove(key);
            if buckets.local.is_empty() && buckets.session.is_empty() {
                state.origins.remove(origin);
            }
        }
    }

    pub fn clear(&self, origin: &str, area: StorageArea) {
        let mut state = self.lock();
        state
            .recency
            .retain(|(recency_origin, recency_area, _), _| {
                !(recency_origin == origin && *recency_area == area)
            });
        if let Some(buckets) = state.origins.get_mut(origin) {
            buckets.area_mut(area).clear();
            if buckets.local.is_empty() && buckets.session.is_empty() {
                state.origins.remove(origin);
            }
        }
    }

    /// Clear every origin's `sessionStorage` (navigation/close).
    pub fn clear_session(&self) {
        let mut state = self.lock();
        state
            .recency
            .retain(|(_, area, _), _| *area != StorageArea::Session);
        state.origins.retain(|_, buckets| {
            buckets.session.clear();
            !buckets.local.is_empty()
        });
    }

    /// A snapshot of every origin's `localStorage` entries.
    pub fn local_origins(&self) -> BTreeMap<String, BTreeMap<String, String>> {
        let state = self.lock();
        state
            .origins
            .iter()
            .filter(|(_, buckets)| !buckets.local.is_empty())
            .map(|(origin, buckets)| (origin.clone(), buckets.local.clone()))
            .collect()
    }

    /// Replace all origins' `localStorage` entries (clearing session storage
    /// and any previous local entries).
    pub fn replace_local(&self, origins: BTreeMap<String, BTreeMap<String, String>>) {
        let mut state = self.lock();
        state.origins.clear();
        for (origin, local) in origins {
            if local.is_empty() {
                continue;
            }
            let mut buckets = OriginBuckets::default();
            buckets.local = local;
            state.origins.insert(origin, buckets);
        }
    }

    /// Clear all local and session storage for every origin.
    pub fn clear_all(&self) {
        self.lock().origins.clear();
    }

    pub fn length(&self, origin: &str, area: StorageArea) -> usize {
        let state = self.lock();
        if !state.policy.allows_area(origin, area) {
            return 0;
        }
        state
            .origins
            .get(origin)
            .map_or(0, |buckets| buckets.area(area).len())
    }

    pub fn key(&self, origin: &str, area: StorageArea, index: usize) -> Option<String> {
        let state = self.lock();
        if !state.policy.allows_area(origin, area) {
            return None;
        }
        state
            .origins
            .get(origin)
            .and_then(|buckets| buckets.area(area).keys().nth(index))
            .cloned()
    }

    pub fn all(&self, origin: &str, area: StorageArea) -> Vec<(String, String)> {
        let state = self.lock();
        if !state.policy.allows_area(origin, area) {
            return Vec::new();
        }
        state.origins.get(origin).map_or_else(Vec::new, |buckets| {
            buckets
                .area(area)
                .iter()
                .map(|(key, value)| (key.clone(), value.clone()))
                .collect()
        })
    }

    pub fn set_quota(&self, quota_bytes: usize) {
        let mut state = self.lock();
        state.quota_bytes = quota_bytes;
        state.policy.quota_bytes = quota_bytes;
    }

    pub fn quota(&self) -> usize {
        self.lock().quota_bytes
    }

    /// Register the `__jawn_storage_*` host functions for an origin and
    /// evaluate `STORAGE_SHIM_JS` so page script sees `localStorage` and
    /// `sessionStorage`.
    pub fn install_host_functions(
        &self,
        origin: &str,
        runtime: &mut dyn JsRuntime,
    ) -> Result<(), JsError> {
        let storage = self.clone();
        let scope = origin.to_string();
        runtime.define_host_function(
            "__jawn_storage_get",
            Box::new(move |args| {
                with_host_boundary(args, 2, 2, |arguments| {
                    arguments
                        .string(0)
                        .map_err(boundary_error)?;
                    let area = area_arg(args.first())?;
                    let key = arguments.string(1).map_err(boundary_error)?;
                    Ok(match storage.get_item(&scope, area, key) {
                        Some(value) => JsValue::String(value),
                        None => JsValue::Null,
                    })
                })
            }),
        )?;
        let storage = self.clone();
        let scope = origin.to_string();
        runtime.define_host_function(
            "__jawn_storage_set",
            Box::new(move |args| {
                with_host_boundary(args, 3, 3, |arguments| {
                    arguments
                        .string(0)
                        .map_err(boundary_error)?;
                    let area = area_arg(args.first())?;
                    let key = arguments.string(1).map_err(boundary_error)?;
                    let value = arguments.string(2).map_err(boundary_error)?;
                    storage
                        .set_item(&scope, area, key, value)
                        .map_err(|error| JsError::new(error.to_string()))?;
                    Ok(JsValue::Undefined)
                })
            }),
        )?;
        let storage = self.clone();
        let scope = origin.to_string();
        runtime.define_host_function(
            "__jawn_storage_remove",
            Box::new(move |args| {
                with_host_boundary(args, 2, 2, |arguments| {
                    arguments
                        .string(0)
                        .map_err(boundary_error)?;
                    let area = area_arg(args.first())?;
                    let key = arguments.string(1).map_err(boundary_error)?;
                    storage.remove_item(&scope, area, key);
                    Ok(JsValue::Undefined)
                })
            }),
        )?;
        let storage = self.clone();
        let scope = origin.to_string();
        runtime.define_host_function(
            "__jawn_storage_clear",
            Box::new(move |args| {
                with_host_boundary(args, 1, 1, |arguments| {
                    arguments
                        .string(0)
                        .map_err(boundary_error)?;
                    let area = area_arg(args.first())?;
                    storage.clear(&scope, area);
                    Ok(JsValue::Undefined)
                })
            }),
        )?;
        let storage = self.clone();
        let scope = origin.to_string();
        runtime.define_host_function(
            "__jawn_storage_length",
            Box::new(move |args| {
                with_host_boundary(args, 1, 1, |arguments| {
                    arguments
                        .string(0)
                        .map_err(boundary_error)?;
                    let area = area_arg(args.first())?;
                    Ok(JsValue::Number(storage.length(&scope, area) as f64))
                })
            }),
        )?;
        let storage = self.clone();
        let scope = origin.to_string();
        runtime.define_host_function(
            "__jawn_storage_key",
            Box::new(move |args| {
                with_host_boundary(args, 2, 2, |arguments| {
                    arguments
                        .string(0)
                        .map_err(boundary_error)?;
                    arguments.number(1).map_err(boundary_error)?;
                    let area = area_arg(args.first())?;
                    let index = args
                        .get(1)
                        .and_then(JsValue::as_f64)
                        .filter(|value| *value >= 0.0)
                        .ok_or_else(|| JsError::new("storage index must be a non-negative number"))?;
                    Ok(match storage.key(&scope, area, index as usize) {
                        Some(key) => JsValue::String(key),
                        None => JsValue::Null,
                    })
                })
            }),
        )?;
        runtime.eval(STORAGE_SHIM_JS)?;
        Ok(())
    }
}

fn boundary_error(error: BoundaryError) -> JsError {
    JsError::new(error.to_string())
}

fn area_arg(value: Option<&JsValue>) -> Result<StorageArea, JsError> {
    match value.and_then(JsValue::as_str) {
        Some("local") => Ok(StorageArea::Local),
        Some("session") => Ok(StorageArea::Session),
        Some(other) => Err(JsError::new(format!("unknown storage area: {other}"))),
        None => Err(JsError::new("storage area must be \"local\" or \"session\"")),
    }
}

fn string_arg(value: Option<&JsValue>, what: &str) -> Result<String, JsError> {
    value
        .and_then(JsValue::as_str)
        .map(|text| text.to_string())
        .ok_or_else(|| JsError::new(format!("{what} must be a string")))
}

const PROFILE_MAGIC: &[u8] = b"JWPROFILE2";
const PROFILE_MAGIC_V1: &[u8] = b"JWPROFILE1";
const MAX_PROFILE_FILE_BYTES: usize = 64 * 1024 * 1024;
const MAX_PROFILE_ITEMS: usize = 1_000_000;
const MAX_PROFILE_STRING_BYTES: usize = 16 * 1024 * 1024;

/// A saved browser profile: persistent cookies and per-origin `localStorage`.
/// Session cookies and `sessionStorage` are not persisted.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct Profile {
    pub cookies: Vec<Cookie>,
    pub local: BTreeMap<String, BTreeMap<String, String>>,
}

impl Profile {
    /// Capture the persistent part of a jar and storage at `now`.
    pub fn capture(cookies: &CookieJar, storage: &Storage, now: u64) -> Profile {
        let kept = cookies
            .all_cookies()
            .into_iter()
            .filter(|cookie| cookie.expires_at.map_or(false, |expires| expires > now))
            .collect();
        Profile {
            cookies: kept,
            local: storage.local_origins(),
        }
    }

    /// Apply this profile to a jar and storage at `now`: drop expired
    /// cookies, replace the jar and local storage, clear session storage.
    pub fn apply(&self, cookies: &CookieJar, storage: &Storage, now: u64) {
        let kept = self
            .cookies
            .iter()
            .filter(|cookie| cookie.expires_at.map_or(false, |expires| expires > now))
            .cloned()
            .collect();
        cookies.replace_cookies(kept);
        storage.replace_local(self.local.clone());
        storage.clear_session();
    }

    /// Persist the profile to `path` atomically (temp file + rename).
    pub fn save_to_path(&self, path: impl AsRef<Path>) -> std::io::Result<()> {
        let mut out = Vec::new();
        out.extend_from_slice(PROFILE_MAGIC);
        out.extend_from_slice(&(self.cookies.len() as u32).to_le_bytes());
        for cookie in &self.cookies {
            put_profile_str(&mut out, &cookie.name);
            put_profile_str(&mut out, &cookie.value);
            put_profile_str(&mut out, &cookie.domain);
            put_profile_str(&mut out, &cookie.path);
            out.push(cookie.host_only as u8);
            out.push(cookie.secure as u8);
            out.push(cookie.http_only as u8);
            out.push(match cookie.same_site {
                SameSite::Strict => 0,
                SameSite::Lax => 1,
                SameSite::None => 2,
            });
            match cookie.expires_at {
                Some(expires) => {
                    out.push(1);
                    out.extend_from_slice(&expires.to_le_bytes());
                }
                None => out.push(0),
            }
            out.push(cookie.partitioned as u8);
            match &cookie.partition_key {
                Some(key) => {
                    out.push(1);
                    put_profile_str(&mut out, key);
                }
                None => out.push(0),
            }
        }
        out.extend_from_slice(&(self.local.len() as u32).to_le_bytes());
        for (origin, entries) in &self.local {
            put_profile_str(&mut out, origin);
            out.extend_from_slice(&(entries.len() as u32).to_le_bytes());
            for (key, value) in entries {
                put_profile_str(&mut out, key);
                put_profile_str(&mut out, value);
            }
        }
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
            .unwrap_or_else(|| "profile".to_string());
        let temp = path.with_file_name(format!(
            ".{file_name}.{}.{nanos}.tmp",
            std::process::id()
        ));
        // The profile holds persistent session cookies: create the temp file
        // owner-only (0600) and fail if that unpredictable name was already
        // created (O_EXCL), so a local user cannot pre-create or symlink it.
        // Non-Unix falls back to the default create mode.
        let write_temp = || -> std::io::Result<()> {
            let mut opts = fs::OpenOptions::new();
            opts.write(true).create_new(true);
            #[cfg(unix)]
            {
                use std::os::unix::fs::OpenOptionsExt;
                opts.mode(0o600);
            }
            let mut file = opts.open(&temp)?;
            std::io::Write::write_all(&mut file, &out)?;
            Ok(())
        };
        if let Err(error) = write_temp() {
            let _ = fs::remove_file(&temp);
            return Err(error);
        }
        if let Err(error) = fs::rename(&temp, path) {
            let _ = fs::remove_file(&temp);
            return Err(error);
        }
        Ok(())
    }

    /// Load a profile from `path`; a malformed file returns `InvalidData`.
    pub fn load_from_path(path: impl AsRef<Path>) -> std::io::Result<Profile> {
        let bytes = fs::read(path)?;
        if bytes.len() > MAX_PROFILE_FILE_BYTES {
            return Err(profile_invalid("profile file is too large"));
        }
        let v2 = if bytes.starts_with(PROFILE_MAGIC) {
            true
        } else if bytes.starts_with(PROFILE_MAGIC_V1) {
            false
        } else {
            return Err(profile_invalid("profile file has the wrong magic"));
        };
        let magic_len = if v2 {
            PROFILE_MAGIC.len()
        } else {
            PROFILE_MAGIC_V1.len()
        };
        let mut cursor = ProfileCursor {
            bytes: &bytes[magic_len..],
            pos: 0,
        };
        let cookie_count = cursor.u32()? as usize;
        if cookie_count > MAX_PROFILE_ITEMS {
            return Err(profile_invalid("profile cookie count is implausible"));
        }
        let mut cookies = Vec::with_capacity(cookie_count.min(1024));
        for _ in 0..cookie_count {
            let name = cursor.string()?;
            let value = cursor.string()?;
            let domain = cursor.string()?;
            let path = cursor.string()?;
            if name.is_empty() || domain.is_empty() || path.is_empty() {
                return Err(profile_invalid("profile cookie is missing a field"));
            }
            let host_only = cursor.flag()?;
            let secure = cursor.flag()?;
            let http_only = cursor.flag()?;
            let same_site = match cursor.byte()? {
                0 => SameSite::Strict,
                1 => SameSite::Lax,
                2 => SameSite::None,
                _ => return Err(profile_invalid("profile cookie has an unknown SameSite")),
            };
            let expires_at = if cursor.flag()? {
                Some(cursor.u64()?)
            } else {
                None
            };
            let (partitioned, partition_key) = if v2 {
                let partitioned = cursor.flag()?;
                let partition_key = if cursor.flag()? {
                    Some(cursor.string()?)
                } else {
                    None
                };
                (partitioned, partition_key)
            } else {
                (false, None)
            };
            cookies.push(Cookie {
                name,
                value,
                domain,
                path,
                host_only,
                secure,
                http_only,
                same_site,
                expires_at,
                partitioned,
                partition_key,
            });
        }
        let origin_count = cursor.u32()? as usize;
        if origin_count > MAX_PROFILE_ITEMS {
            return Err(profile_invalid("profile origin count is implausible"));
        }
        let mut local = BTreeMap::new();
        for _ in 0..origin_count {
            let origin = cursor.string()?;
            if origin.is_empty() || local.contains_key(&origin) {
                return Err(profile_invalid("profile origin is empty or duplicated"));
            }
            let entry_count = cursor.u32()? as usize;
            if entry_count > MAX_PROFILE_ITEMS {
                return Err(profile_invalid("profile entry count is implausible"));
            }
            let mut entries = BTreeMap::new();
            for _ in 0..entry_count {
                let key = cursor.string()?;
                let value = cursor.string()?;
                entries.insert(key, value);
            }
            local.insert(origin, entries);
        }
        if cursor.pos != cursor.bytes.len() {
            return Err(profile_invalid("profile file has trailing bytes"));
        }
        Ok(Profile { cookies, local })
    }
}

/// Save the persistent part of `cookies`/`storage` at `now` to `path`.
pub fn save_profile(
    path: impl AsRef<Path>,
    cookies: &CookieJar,
    storage: &Storage,
    now: u64,
) -> std::io::Result<()> {
    Profile::capture(cookies, storage, now).save_to_path(path)
}

/// Load the profile at `path` and apply it to `cookies`/`storage` at `now`.
/// A malformed file is refused without changing either.
pub fn load_profile(
    path: impl AsRef<Path>,
    cookies: &CookieJar,
    storage: &Storage,
    now: u64,
) -> std::io::Result<()> {
    let profile = Profile::load_from_path(path)?;
    profile.apply(cookies, storage, now);
    Ok(())
}

fn profile_invalid(message: &str) -> std::io::Error {
    std::io::Error::new(std::io::ErrorKind::InvalidData, message)
}

fn put_profile_str(out: &mut Vec<u8>, value: &str) {
    out.extend_from_slice(&(value.len() as u32).to_le_bytes());
    out.extend_from_slice(value.as_bytes());
}

struct ProfileCursor<'a> {
    bytes: &'a [u8],
    pos: usize,
}

impl<'a> ProfileCursor<'a> {
    fn take(&mut self, len: usize) -> std::io::Result<&'a [u8]> {
        if len > self.bytes.len().saturating_sub(self.pos) {
            return Err(profile_invalid("profile file is truncated"));
        }
        let slice = &self.bytes[self.pos..self.pos + len];
        self.pos += len;
        Ok(slice)
    }

    fn byte(&mut self) -> std::io::Result<u8> {
        Ok(self.take(1)?[0])
    }

    fn flag(&mut self) -> std::io::Result<bool> {
        match self.byte()? {
            0 => Ok(false),
            1 => Ok(true),
            _ => Err(profile_invalid("profile flag is not 0 or 1")),
        }
    }

    fn u32(&mut self) -> std::io::Result<u32> {
        let bytes = self.take(4)?;
        Ok(u32::from_le_bytes([bytes[0], bytes[1], bytes[2], bytes[3]]))
    }

    fn u64(&mut self) -> std::io::Result<u64> {
        let bytes = self.take(8)?;
        let mut array = [0u8; 8];
        array.copy_from_slice(bytes);
        Ok(u64::from_le_bytes(array))
    }

    fn string(&mut self) -> std::io::Result<String> {
        let len = self.u32()? as usize;
        if len > MAX_PROFILE_STRING_BYTES {
            return Err(profile_invalid("profile string is too long"));
        }
        let bytes = self.take(len)?;
        String::from_utf8(bytes.to_vec()).map_err(|_| profile_invalid("profile string is not UTF-8"))
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::runtime::test_support::RecordingRuntime;

    const ORIGIN: &str = "https://example.com";

    #[test]
    fn parses_origins_default_ports_and_paths() {
        let origin = parse_origin("http://Example.COM:80/a/b?x=1#f").unwrap();
        assert_eq!(origin.scheme, "http");
        assert_eq!(origin.host, "example.com");
        assert_eq!(origin.port, None);
        assert_eq!(origin.as_string(), "http://example.com");
        assert_eq!(url_path("http://Example.COM:80/a/b?x=1#f"), "/a/b");

        let custom = parse_origin("https://example.com:8443/x").unwrap();
        assert_eq!(custom.as_string(), "https://example.com:8443");
        assert_eq!(origin_of("https://user:pass@example.com/y").as_deref(), Some(ORIGIN));
        assert_eq!(origin_of("http://[::1]:8080/z").as_deref(), Some("http://[::1]:8080"));
        assert_eq!(origin_of("not a url"), None);
        assert_eq!(url_path("https://example.com"), "/");
        assert_eq!(url_path("https://example.com?x=1"), "/");
    }

    #[test]
    fn cookies_match_domain_path_secure_and_order() {
        let jar = CookieJar::new();
        jar.store_set_cookie(
            "https://example.com/app/page",
            "sid=abc; Path=/; HttpOnly; SameSite=Lax",
            100,
        )
        .unwrap();
        jar.store_set_cookie("https://example.com/app/page", "theme=dark; Path=/app", 100)
            .unwrap();
        jar.store_set_cookie(
            "https://example.com/app/page",
            "token=1; Secure; Path=/",
            100,
        )
        .unwrap();

        assert_eq!(
            jar.header_for("https://example.com/app/other", 101),
            "theme=dark; sid=abc; token=1"
        );
        assert_eq!(
            jar.header_for("http://example.com/app/other", 101),
            "theme=dark; sid=abc",
            "Secure cookies are not sent over http"
        );
        assert_eq!(
            jar.header_for("https://example.com/apple", 101),
            "sid=abc; token=1",
            "a /app path does not match /apple"
        );

        jar.store_set_cookie("https://example.com/", "host=1", 100).unwrap();
        jar.store_set_cookie(
            "https://example.com/",
            "dom=2; Domain=example.com",
            100,
        )
        .unwrap();
        let sub = jar.header_for("https://sub.example.com/", 100);
        assert!(sub.contains("dom=2"), "domain cookie reaches subdomains: {sub}");
        assert!(!sub.contains("host=1"), "host-only cookie stays on the host: {sub}");
        let same = jar.header_for("https://example.com/", 100);
        assert!(same.contains("host=1") && same.contains("dom=2"), "{same}");
    }

    #[test]
    fn cookies_replace_expire_and_delete() {
        let jar = CookieJar::new();
        jar.store_set_cookie(ORIGIN, "a=1; Path=/", 100).unwrap();
        jar.store_set_cookie(ORIGIN, "a=2; Path=/", 100).unwrap();
        assert_eq!(jar.len(), 1);
        assert_eq!(jar.header_for(ORIGIN, 100), "a=2");

        jar.store_set_cookie(ORIGIN, "tmp=1; Max-Age=10", 100).unwrap();
        assert_eq!(jar.header_for(ORIGIN, 109), "a=2; tmp=1");
        assert_eq!(jar.header_for(ORIGIN, 110), "a=2");
        assert_eq!(jar.prune_expired(110), 1);

        assert_eq!(
            jar.store_set_cookie(ORIGIN, "a=; Max-Age=0", 110).unwrap(),
            None
        );
        assert!(jar.is_empty());
        assert_eq!(jar.header_for(ORIGIN, 110), "");
    }

    #[test]
    fn cookies_reject_bad_input_and_foreign_domains() {
        let jar = CookieJar::new();
        assert!(matches!(
            jar.store_set_cookie("not a url", "a=1", 0),
            Err(CookieError::InvalidUrl(_))
        ));
        assert!(matches!(
            jar.store_set_cookie(ORIGIN, "no-equals", 0),
            Err(CookieError::InvalidCookie(_))
        ));
        assert!(matches!(
            jar.store_set_cookie(ORIGIN, "a=1; Domain=other.com", 0),
            Err(CookieError::InvalidCookie(_))
        ));
        assert!(jar.is_empty());
    }

    #[test]
    fn storage_isolates_origins_and_respects_quota() {
        let storage = Storage::with_quota(8);
        storage.set_item(ORIGIN, StorageArea::Local, "a", "1234567").unwrap();
        assert_eq!(storage.length(ORIGIN, StorageArea::Local), 1);
        assert_eq!(storage.get_item(ORIGIN, StorageArea::Local, "a").as_deref(), Some("1234567"));
        assert_eq!(storage.get_item("https://other.example", StorageArea::Local, "a"), None);

        let error = storage
            .set_item(ORIGIN, StorageArea::Local, "a", "12345678")
            .unwrap_err();
        assert!(matches!(error, StorageError::QuotaExceeded { .. }));
        assert_eq!(
            storage.get_item(ORIGIN, StorageArea::Local, "a").as_deref(),
            Some("1234567"),
            "a refused write leaves the old value"
        );

        storage.set_quota(16);
        storage.set_item(ORIGIN, StorageArea::Local, "b", "x").unwrap();
        assert_eq!(storage.key(ORIGIN, StorageArea::Local, 0).as_deref(), Some("a"));
        assert_eq!(storage.key(ORIGIN, StorageArea::Local, 1).as_deref(), Some("b"));
        assert_eq!(storage.key(ORIGIN, StorageArea::Local, 2), None);

        storage.set_item(ORIGIN, StorageArea::Session, "s", "1").unwrap();
        storage.clear_session();
        assert_eq!(storage.length(ORIGIN, StorageArea::Session), 0);
        assert_eq!(storage.length(ORIGIN, StorageArea::Local), 2);

        storage.remove_item(ORIGIN, StorageArea::Local, "a");
        storage.clear(ORIGIN, StorageArea::Local);
        assert!(storage.all(ORIGIN, StorageArea::Local).is_empty());
    }

    #[test]
    fn storage_and_cookie_host_functions_cross_the_runtime_seam() {
        let storage = Storage::new();
        let jar = CookieJar::new();
        let mut runtime = RecordingRuntime::new();
        storage
            .install_host_functions(ORIGIN, &mut runtime)
            .unwrap();
        jar.install_host_functions(ORIGIN, &mut runtime).unwrap();
        assert!(runtime
            .evals
            .iter()
            .any(|script| script.contains("globalThis.localStorage")));

        runtime
            .call_global(
                "__jawn_storage_set",
                &["local".into(), "k".into(), "v".into()],
            )
            .unwrap();
        assert_eq!(
            runtime
                .call_global("__jawn_storage_get", &["local".into(), "k".into()])
                .unwrap(),
            JsValue::String("v".into())
        );
        assert_eq!(
            runtime
                .call_global("__jawn_storage_length", &["local".into()])
                .unwrap(),
            JsValue::Number(1.0)
        );
        assert_eq!(
            runtime
                .call_global("__jawn_storage_get", &["session".into(), "k".into()])
                .unwrap(),
            JsValue::Null
        );
        assert!(runtime
            .call_global("__jawn_storage_get", &["bogus".into(), "k".into()])
            .is_err());

        runtime
            .call_global("__jawn_cookie_set", &["sid=42; Path=/".into()])
            .unwrap();
        let header = runtime
            .call_global("__jawn_cookie_header", &[])
            .unwrap();
        assert_eq!(header, JsValue::String("sid=42".into()));
        assert!(runtime
            .call_global("__jawn_cookie_set", &["broken".into()])
            .is_err());
    }

    #[test]
    fn httponly_cookies_hide_from_script_but_go_on_the_wire() {
        let jar = CookieJar::new();
        jar.store_set_cookie(
            "https://example.com/",
            "sid=secret; Path=/; HttpOnly",
            100,
        )
        .unwrap();
        jar.store_set_cookie("https://example.com/", "theme=dark; Path=/", 100)
            .unwrap();

        // Network requests still attach the HttpOnly cookie.
        let wire = jar.header_for("https://example.com/app", 101);
        assert!(wire.contains("sid=secret"), "{wire}");
        assert!(wire.contains("theme=dark"), "{wire}");

        // Page JavaScript never sees the HttpOnly cookie.
        let script = jar.header_for_script("https://example.com/app", 101);
        assert!(!script.contains("sid=secret"), "{script}");
        assert!(script.contains("theme=dark"), "{script}");

        let mut runtime = RecordingRuntime::new();
        jar.install_host_functions("https://example.com/", &mut runtime)
            .unwrap();
        let header = runtime
            .call_global("__jawn_cookie_header", &[])
            .unwrap();
        let value = header.as_str().expect("a string cookie header");
        assert!(!value.contains("sid=secret"), "{value}");
        assert!(value.contains("theme=dark"), "{value}");
    }

    #[test]
    fn script_cannot_overwrite_or_delete_an_httponly_cookie() {
        let jar = CookieJar::new();
        jar.store_set_cookie(
            "https://example.com/",
            "sid=original; Path=/; HttpOnly",
            100,
        )
        .unwrap();

        // A document.cookie write with the same name/domain/path is ignored.
        jar.store_cookie_from_script("https://example.com/", "sid=hijacked; Path=/", 101)
            .unwrap();
        let wire = jar.header_for("https://example.com/", 102);
        assert!(wire.contains("sid=original"), "{wire}");
        assert!(!wire.contains("hijacked"), "{wire}");

        // JS cannot expire it either.
        jar.store_cookie_from_script("https://example.com/", "sid=; Max-Age=0", 102)
            .unwrap();
        assert!(jar
            .header_for("https://example.com/", 103)
            .contains("sid=original"));

        // A real HTTP Set-Cookie response can rotate it.
        jar.store_set_cookie(
            "https://example.com/",
            "sid=rotated; Path=/; HttpOnly",
            103,
        )
        .unwrap();
        assert!(jar
            .header_for("https://example.com/", 104)
            .contains("sid=rotated"));
    }

    #[test]
    fn refuses_a_single_label_domain_attribute() {
        let jar = CookieJar::new();
        // A TLD Domain would make the cookie a supercookie for every .com host.
        assert!(is_public_suffix("com"));
        assert!(matches!(
            jar.store_set_cookie("https://evil.com/", "x=1; Domain=com", 0),
            Err(CookieError::InvalidCookie(_))
        ));
        // The parent domain itself is still allowed.
        jar.store_set_cookie("https://example.com/", "x=1; Domain=example.com", 0)
            .unwrap();
    }

    #[test]
    fn refuses_a_multi_label_public_suffix_domain_attribute() {
        let jar = CookieJar::new();
        assert!(is_public_suffix("co.uk"));
        assert!(is_public_suffix("github.io"));
        assert!(!is_public_suffix("example.co.uk"));
        // A public-suffix Domain would hand the cookie to every host under it.
        assert!(matches!(
            jar.store_set_cookie("https://evil.co.uk/", "x=1; Domain=co.uk", 0),
            Err(CookieError::InvalidCookie(_))
        ));
        assert!(matches!(
            jar.store_set_cookie("https://evil.github.io/", "x=1; Domain=github.io", 0),
            Err(CookieError::InvalidCookie(_))
        ));
        // The registrable parent domain and host-only cookies still work.
        jar.store_set_cookie(
            "https://app.example.co.uk/",
            "x=1; Domain=example.co.uk",
            0,
        )
        .unwrap();
        jar.store_set_cookie("https://foo.co.uk/", "host=1; Path=/", 0)
            .unwrap();
    }

    fn profile_test_path(name: &str) -> std::path::PathBuf {
        std::env::temp_dir().join(format!(
            "jawn-web-profile-{name}-{}-{}.bin",
            std::process::id(),
            SystemTime::now()
                .duration_since(UNIX_EPOCH)
                .map(|elapsed| elapsed.as_nanos())
                .unwrap_or(0)
        ))
    }

    #[test]
    fn profile_persists_cookies_and_local_storage_and_drops_session_state() {
        let path = profile_test_path("roundtrip");
        let jar = CookieJar::new();
        jar.store_set_cookie(
            "https://example.com/",
            "sid=abc; Path=/; Max-Age=3600; HttpOnly",
            100,
        )
        .unwrap();
        jar.store_set_cookie("https://example.com/", "session=1; Path=/", 100)
            .unwrap();
        let storage = Storage::new();
        storage
            .set_item("https://example.com", StorageArea::Local, "theme", "dark")
            .unwrap();
        storage
            .set_item("https://example.com", StorageArea::Session, "tab", "3")
            .unwrap();
        save_profile(&path, &jar, &storage, 100).unwrap();

        let restored_jar = CookieJar::new();
        restored_jar
            .store_set_cookie("https://stale.test/", "old=1; Max-Age=3600", 100)
            .unwrap();
        let restored = Storage::new();
        restored
            .set_item("https://stale.test", StorageArea::Local, "old", "1")
            .unwrap();
        load_profile(&path, &restored_jar, &restored, 200).unwrap();

        assert_eq!(restored_jar.len(), 1, "session cookies are not persisted");
        assert!(restored_jar
            .header_for("https://example.com/", 200)
            .contains("sid=abc"));
        assert!(!restored_jar
            .header_for("https://example.com/", 200)
            .contains("session="));
        assert!(!restored_jar
            .header_for("https://stale.test/", 200)
            .contains("old="));
        assert_eq!(
            restored.get_item("https://example.com", StorageArea::Local, "theme"),
            Some("dark".to_string())
        );
        assert_eq!(
            restored.get_item("https://example.com", StorageArea::Session, "tab"),
            None
        );
        assert_eq!(
            restored.get_item("https://stale.test", StorageArea::Local, "old"),
            None
        );
        let _ = fs::remove_file(&path);
    }

    #[cfg(unix)]
    #[test]
    fn profile_file_is_created_owner_only() {
        use std::os::unix::fs::PermissionsExt;
        let path = profile_test_path("modes");
        let jar = CookieJar::new();
        jar.store_set_cookie(
            "https://example.com/",
            "sid=secret; Path=/; HttpOnly; Max-Age=3600",
            100,
        )
        .unwrap();
        let storage = Storage::new();
        save_profile(&path, &jar, &storage, 100).unwrap();

        let mode = fs::metadata(&path).unwrap().permissions().mode();
        assert_eq!(mode & 0o777, 0o600, "profile should be owner-only: {mode:o}");

        let _ = fs::remove_file(&path);
    }

    #[test]
    fn profile_drops_expired_cookies_on_load() {
        let path = profile_test_path("expiry");
        let jar = CookieJar::new();
        jar.store_set_cookie("https://example.com/", "gone=1; Max-Age=10", 100)
            .unwrap();
        let storage = Storage::new();
        save_profile(&path, &jar, &storage, 100).unwrap();
        let restored_jar = CookieJar::new();
        let restored = Storage::new();
        load_profile(&path, &restored_jar, &restored, 200).unwrap();
        assert!(restored_jar.is_empty());
        let _ = fs::remove_file(&path);
    }

    #[test]
    fn corrupt_profile_files_are_rejected_without_touching_state() {
        let path = profile_test_path("corrupt");
        fs::write(&path, b"not a profile").unwrap();
        let jar = CookieJar::new();
        jar.store_set_cookie("https://example.com/", "keep=1; Max-Age=3600", 100)
            .unwrap();
        let storage = Storage::new();
        storage
            .set_item("https://example.com", StorageArea::Local, "k", "v")
            .unwrap();
        assert!(load_profile(&path, &jar, &storage, 100).is_err());
        assert_eq!(jar.len(), 1);
        assert_eq!(
            storage.get_item("https://example.com", StorageArea::Local, "k"),
            Some("v".to_string())
        );

        let good = Profile {
            cookies: Vec::new(),
            local: BTreeMap::new(),
        };
        good.save_to_path(&path).unwrap();
        let mut bytes = fs::read(&path).unwrap();
        bytes.truncate(bytes.len() - 1);
        fs::write(&path, &bytes).unwrap();
        assert!(load_profile(&path, &jar, &storage, 100).is_err());
        assert_eq!(jar.len(), 1);
        let _ = fs::remove_file(&path);
    }

    #[test]
    fn cookie_policy_refuses_script_cookies_blocked_hosts_and_large_jars() {
        let jar = CookieJar::with_policy(CookiePolicy::house());
        assert!(jar
            .store_cookie_from_script("https://example.com/", "a=1", 10)
            .is_err());
        jar.store_set_cookie("https://example.com/", "sid=abc; Path=/", 10)
            .unwrap();
        assert_eq!(jar.len(), 1);
        assert_eq!(jar.header_for_script("https://example.com/x", 10), "sid=abc");

        let blocked = CookiePolicy::house().block_domain("tracker.test");
        let jar = CookieJar::with_policy(blocked);
        assert!(jar
            .store_set_cookie("https://tracker.test/", "t=1", 10)
            .is_err());
        assert!(jar
            .store_set_cookie("https://example.com/", "ok=1", 10)
            .is_ok());

        let mut capped = CookiePolicy::house();
        capped.max_cookies = 1;
        let jar = CookieJar::with_policy(capped);
        jar.store_set_cookie("https://example.com/", "one=1", 10).unwrap();
        assert!(jar
            .store_set_cookie("https://example.com/", "two=2", 10)
            .is_err());

        let mut tiny = CookiePolicy::house();
        tiny.max_cookie_value_bytes = 3;
        let jar = CookieJar::with_policy(tiny);
        assert!(jar
            .store_set_cookie("https://example.com/", "v=abcd", 10)
            .is_err());
        assert!(jar.store_set_cookie("https://example.com/", "v=abc", 10).is_ok());

        let jar = CookieJar::new();
        jar.store_set_cookie("https://example.com/", "sid=1", 10).unwrap();
        jar.set_policy(CookiePolicy::strict());
        assert_eq!(jar.header_for_script("https://example.com/", 10), "");
        assert!(jar
            .store_set_cookie("https://example.com/", "sid=2", 10)
            .is_err());
    }

    #[test]
    fn storage_policy_enforces_origins_ephemeral_profiles_and_quota() {
        let storage = Storage::with_policy(StoragePolicy::ephemeral());
        assert!(storage
            .set_item("https://example.com", StorageArea::Local, "k", "v")
            .is_err());
        assert!(storage
            .set_item("https://example.com", StorageArea::Session, "k", "v")
            .is_ok());
        assert_eq!(
            storage.get_item("https://example.com", StorageArea::Local, "k"),
            None
        );

        let storage = Storage::with_policy(
            StoragePolicy::house().allow_origin("https://example.com"),
        );
        assert!(storage
            .set_item("https://example.com", StorageArea::Local, "k", "v")
            .is_ok());
        assert!(storage
            .set_item("https://other.example", StorageArea::Local, "k", "v")
            .is_err());
        assert_eq!(
            storage.length("https://other.example", StorageArea::Local),
            0
        );

        let mut policy = StoragePolicy::house();
        policy.quota_bytes = 4;
        policy.evict_on_quota = false;
        let storage = Storage::with_policy(policy);
        assert!(storage
            .set_item("https://example.com", StorageArea::Local, "ab", "cd")
            .is_ok());
        assert!(matches!(
            storage.set_item("https://example.com", StorageArea::Local, "x", "y"),
            Err(StorageError::QuotaExceeded { .. })
        ));
    }

    #[test]
    fn storage_evicts_the_least_recently_used_entry_under_the_house_policy() {
        let mut policy = StoragePolicy::house();
        policy.quota_bytes = 8;
        let storage = Storage::with_policy(policy);
        storage
            .set_item("https://example.com", StorageArea::Local, "a", "111")
            .unwrap();
        storage
            .set_item("https://example.com", StorageArea::Local, "b", "222")
            .unwrap();
        assert_eq!(
            storage
                .get_item("https://example.com", StorageArea::Local, "a")
                .as_deref(),
            Some("111")
        );
        storage
            .set_item("https://example.com", StorageArea::Local, "c", "333")
            .unwrap();
        assert_eq!(
            storage
                .get_item("https://example.com", StorageArea::Local, "b"),
            None,
            "the least recently used entry is evicted"
        );
        assert_eq!(
            storage
                .get_item("https://example.com", StorageArea::Local, "a")
                .as_deref(),
            Some("111")
        );
        assert_eq!(
            storage
                .get_item("https://example.com", StorageArea::Local, "c")
                .as_deref(),
            Some("333")
        );
        assert!(matches!(
            storage.set_item(
                "https://example.com",
                StorageArea::Local,
                "huge",
                "0123456789"
            ),
            Err(StorageError::QuotaExceeded { .. })
        ));
        assert_eq!(
            storage.length("https://example.com", StorageArea::Local),
            2,
            "an item larger than the quota is refused without wiping the area"
        );
        let refusing = StoragePolicy::house()
            .with_eviction(false);
        let mut refusing = refusing;
        refusing.quota_bytes = 8;
        let storage = Storage::with_policy(refusing);
        storage
            .set_item("https://example.com", StorageArea::Local, "a", "111")
            .unwrap();
        storage
            .set_item("https://example.com", StorageArea::Local, "b", "222")
            .unwrap();
        assert!(matches!(
            storage.set_item("https://example.com", StorageArea::Local, "c", "333"),
            Err(StorageError::QuotaExceeded { .. })
        ));
        assert_eq!(storage.length("https://example.com", StorageArea::Local), 2);
    }

    #[test]
    fn cookie_name_prefixes_require_secure_host_and_root_path() {
        let jar = CookieJar::new();
        let url = "https://example.com/";
        assert!(jar
            .store_set_cookie(url, "__Secure-a=1; Secure; Path=/", 100)
            .is_ok());
        assert!(matches!(
            jar.store_set_cookie(url, "__Secure-b=2; Path=/", 100),
            Err(CookieError::InvalidCookie(_))
        ));
        assert!(jar
            .store_set_cookie(url, "__Host-a=1; Secure; Path=/", 100)
            .is_ok());
        assert!(jar.header_for("https://example.com/", 100).contains("__Host-a=1"));
        assert!(matches!(
            jar.store_set_cookie(url, "__Host-b=2; Path=/", 100),
            Err(CookieError::InvalidCookie(_))
        ));
        assert!(matches!(
            jar.store_set_cookie(
                url,
                "__Host-c=3; Secure; Path=/; Domain=example.com",
                100
            ),
            Err(CookieError::InvalidCookie(_))
        ));
        assert!(matches!(
            jar.store_set_cookie(url, "__Host-d=4; Secure; Path=/app", 100),
            Err(CookieError::InvalidCookie(_))
        ));
        assert!(matches!(
            jar.store_set_cookie("https://example.com/app/page", "__Host-e=5; Secure", 100),
            Err(CookieError::InvalidCookie(_))
        ));
        // Prefix names are case-sensitive: lower case is an ordinary cookie.
        assert!(jar.store_set_cookie(url, "__secure-f=6; Path=/", 100).is_ok());
        assert!(jar.store_set_cookie(url, "__host-g=7; Path=/", 100).is_ok());
        // Script cookies follow the same prefix rules.
        assert!(matches!(
            jar.store_cookie_from_script(url, "__Host-s=1; Path=/", 100),
            Err(CookieError::InvalidCookie(_))
        ));
        assert!(jar
            .store_cookie_from_script(url, "__Host-t=2; Secure; Path=/", 100)
            .is_ok());
    }

    #[test]
    fn cookie_expires_attribute_parses_and_samesite_none_requires_secure() {
        assert_eq!(
            parse_cookie_expires("Wed, 21 Oct 2015 07:28:00 GMT"),
            Some(1_445_412_480)
        );
        assert_eq!(
            parse_cookie_expires("21-Oct-15 07:28:00"),
            Some(1_445_412_480)
        );
        assert_eq!(parse_cookie_expires("Wed, 21 Oct 2015 07:28:00 GMT").unwrap(), 1_445_412_480);
        assert_eq!(parse_cookie_expires("Thu, 31 Feb 2015 07:28:00 GMT"), None);
        assert_eq!(parse_cookie_expires("not a date"), None);

        let jar = CookieJar::new();
        let url = "https://example.com/";
        // Expires alone sets the expiry once the date is in the future.
        let stored = jar
            .store_set_cookie(
                url,
                "a=1; Expires=Wed, 21 Oct 2015 07:28:00 GMT; Path=/",
                1_445_000_000,
            )
            .unwrap()
            .unwrap();
        assert_eq!(stored.expires_at, Some(1_445_412_480));
        assert!(jar
            .header_for(url, 1_445_400_000)
            .contains("a=1"));
        assert!(!jar
            .header_for(url, 1_445_412_480)
            .contains("a=1"));
        // An already-expired Expires deletes/refuses the cookie.
        assert!(jar
            .store_set_cookie(
                url,
                "a=1; Expires=Wed, 21 Oct 2015 07:28:00 GMT; Path=/",
                1_445_412_480,
            )
            .unwrap()
            .is_none());
        assert!(!jar.header_for(url, 1_445_400_000).contains("a=1"));
        // Max-Age wins over Expires.
        let stored = jar
            .store_set_cookie(
                url,
                "b=2; Max-Age=60; Expires=Wed, 21 Oct 2015 07:28:00 GMT",
                100,
            )
            .unwrap()
            .unwrap();
        assert_eq!(stored.expires_at, Some(160));

        assert!(matches!(
            jar.store_set_cookie(url, "s=1; SameSite=None; Path=/", 100),
            Err(CookieError::InvalidCookie(_))
        ));
        assert!(matches!(
            jar.store_cookie_from_script(url, "s=1; SameSite=None; Path=/", 100),
            Err(CookieError::InvalidCookie(_))
        ));
        let stored = jar
            .store_set_cookie(url, "s=1; SameSite=None; Secure; Path=/", 100)
            .unwrap()
            .unwrap();
        assert_eq!(stored.same_site, SameSite::None);
    }

    #[test]
    fn same_site_and_third_party_policy_gate_request_cookies() {
        assert!(is_same_site("https://a.example.com/x", "https://b.example.com/y"));
        assert!(!is_same_site("https://app.test/", "https://api.test/"));
        assert!(!is_same_site("http://example.com/", "https://example.com/"));
        assert!(is_same_site("https://foo.co.uk/", "https://bar.foo.co.uk/"));
        assert!(!is_same_site("https://foo.co.uk/", "https://other.co.uk/"));

        let jar = CookieJar::new();
        for host in ["app.test", "api.test"] {
            let url = format!("https://{host}/");
            jar.store_set_cookie(
                &url,
                "strict=1; SameSite=Strict; Secure; Path=/",
                100,
            )
            .unwrap();
            jar.store_set_cookie(&url, "lax=1; Path=/", 100).unwrap();
            jar.store_set_cookie(
                &url,
                "none=1; SameSite=None; Secure; Path=/",
                100,
            )
            .unwrap();
        }

        // Same-site sends every cookie.
        let same = jar.header_for_request(
            "https://app.test/api",
            Some("https://app.test/page"),
            "GET",
            false,
            100,
        );
        assert!(same.contains("strict=1") && same.contains("lax=1") && same.contains("none=1"));

        // Cross-site non-navigation drops Strict and Lax, keeps None.
        let cross = jar.header_for_request(
            "https://api.test/data",
            Some("https://app.test/page"),
            "POST",
            false,
            100,
        );
        assert_eq!(cross, "none=1");

        // A cross-site top-level safe navigation carries Lax too.
        let nav = jar.header_for_request(
            "https://api.test/landing",
            Some("https://app.test/page"),
            "GET",
            true,
            100,
        );
        assert!(nav.contains("lax=1") && nav.contains("none=1") && !nav.contains("strict=1"));
        let scripted = jar.header_for_request(
            "https://api.test/landing",
            Some("https://app.test/page"),
            "POST",
            true,
            100,
        );
        assert!(!scripted.contains("lax=1"));

        // The house policy blocks third-party cookies outright, including None.
        let house = CookieJar::with_policy(CookiePolicy::house());
        house
            .store_set_cookie(
                "https://api.test/",
                "none=1; SameSite=None; Secure; Path=/",
                100,
            )
            .unwrap();
        assert_eq!(
            house.header_for_request(
                "https://api.test/data",
                Some("https://app.test/page"),
                "GET",
                false,
                100,
            ),
            ""
        );
        assert!(house
            .header_for_request(
                "https://api.test/data",
                Some("https://api.test/page"),
                "GET",
                false,
                100,
            )
            .contains("none=1"));
    }

    #[test]
    fn storage_and_cookie_host_functions_validate_boundary_arguments() {
        use crate::hardening::{ReentrancyGuard, MAX_HOST_REENTRANCY_DEPTH};
        let storage = Storage::new();
        let jar = CookieJar::new();
        let mut runtime = RecordingRuntime::new();
        storage.install_host_functions(ORIGIN, &mut runtime).unwrap();
        jar.install_host_functions(ORIGIN, &mut runtime).unwrap();

        let error = runtime
            .call_global("__jawn_storage_get", &["local".into()])
            .unwrap_err();
        assert!(error.message.contains("arguments"), "{}", error.message);
        let error = runtime
            .call_global("__jawn_storage_get", &["local".into(), "bad\0key".into()])
            .unwrap_err();
        assert!(error.message.contains("NUL"), "{}", error.message);
        let error = runtime
            .call_global("__jawn_storage_key", &["local".into(), f64::NAN.into()])
            .unwrap_err();
        assert!(error.message.contains("finite number"), "{}", error.message);
        let error = runtime
            .call_global("__jawn_cookie_set", &["bad\0cookie".into()])
            .unwrap_err();
        assert!(error.message.contains("NUL"), "{}", error.message);
        let error = runtime
            .call_global("__jawn_cookie_header", &[1.0.into()])
            .unwrap_err();
        assert!(error.message.contains("arguments"), "{}", error.message);
        let mut held = Vec::new();
        for _ in 0..MAX_HOST_REENTRANCY_DEPTH {
            held.push(ReentrancyGuard::enter().unwrap());
        }
        let error = runtime
            .call_global("__jawn_storage_length", &["local".into()])
            .unwrap_err();
        assert!(error.message.contains("re-entrancy"), "{}", error.message);
        drop(held);
        assert!(runtime
            .call_global("__jawn_storage_length", &["local".into()])
            .is_ok());
    }

    #[test]
    fn partitioned_cookies_require_secure_and_isolate_by_top_level_site() {
        let jar = CookieJar::with_policy(
            CookiePolicy::permissive().with_third_party_blocking(false),
        );
        let url = "https://app.test/";
        assert!(jar.store_set_cookie(url, "p=1; Partitioned; Path=/", 100).is_err());
        let cookie = jar
            .store_set_cookie_partitioned(
                url,
                "p=1; Partitioned; Secure; SameSite=None; Path=/",
                Some("https://top.test/page"),
                100,
            )
            .unwrap()
            .unwrap();
        assert!(cookie.partitioned);
        assert_eq!(cookie.partition_key.as_deref(), Some("https://top.test"));
        assert!(jar.header_for(url, 100).is_empty());
        assert!(jar
            .header_for_request(url, Some("https://top.test/page"), "GET", false, 100)
            .contains("p=1"));
        assert!(!jar
            .header_for_request(url, Some("https://other.test/page"), "GET", false, 100)
            .contains("p=1"));
    }

    #[test]
    fn profile_persists_partitioned_cookie_fields() {
        let path = profile_test_path("partitioned");
        let jar = CookieJar::with_policy(
            CookiePolicy::permissive().with_third_party_blocking(false),
        );
        jar.store_set_cookie_partitioned(
            "https://app.test/",
            "p=1; Partitioned; Secure; SameSite=None; Path=/; Max-Age=3600",
            Some("https://top.test/page"),
            100,
        )
        .unwrap();
        let storage = Storage::new();
        save_profile(&path, &jar, &storage, 100).unwrap();
        let loaded = CookieJar::new();
        load_profile(&path, &loaded, &storage, 100).unwrap();
        let cookies = loaded.all_cookies();
        assert_eq!(cookies.len(), 1);
        assert!(cookies[0].partitioned);
        assert_eq!(cookies[0].partition_key.as_deref(), Some("https://top.test"));
        let _ = fs::remove_file(&path);
        if let Some(parent) = path.parent() {
            let _ = fs::remove_dir_all(parent);
        }
    }
}
