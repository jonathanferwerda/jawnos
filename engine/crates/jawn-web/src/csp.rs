//! Content Security Policy for `jawn-web` (A5).
//!
//! `ContentSecurityPolicy` parses one or more `Content-Security-Policy`
//! header/meta values into directives (`default-src`, `connect-src`,
//! `script-src`, `img-src`, ...) and answers URL allow-list checks with
//! `'none'`, `'self'`, `*`, scheme sources and host sources (`example.com`,
//! `*.example.com`, optional port and path prefix). Multiple policies all
//! apply. Inline scripts may match a `'nonce-...'` or `'sha256-...'` source in
//! addition to `'unsafe-inline'`. Report-only policies and report endpoints
//! remain.

use std::collections::BTreeMap;
use std::fmt;

use crate::storage::parse_origin;

/// A parsed Content Security Policy (one or more policy strings).
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct ContentSecurityPolicy {
    policies: Vec<Policy>,
}

#[derive(Clone, Debug, PartialEq, Eq)]
struct Policy {
    directives: BTreeMap<String, Vec<String>>,
}

impl ContentSecurityPolicy {
    pub fn new() -> ContentSecurityPolicy {
        ContentSecurityPolicy::default()
    }

    /// Add one header or `<meta>` policy value (multiple values are added as
    /// separate policies; comma-separated policies inside one value are split).
    pub fn add_header(&mut self, value: &str) {
        for raw in value.split(',') {
            let raw = raw.trim();
            if raw.is_empty() {
                continue;
            }
            let mut directives = BTreeMap::new();
            for part in raw.split(';') {
                let mut tokens = part.split_whitespace();
                let Some(name) = tokens.next() else {
                    continue;
                };
                let name = name.to_ascii_lowercase();
                let sources: Vec<String> = tokens.map(|token| token.to_string()).collect();
                directives.insert(name, sources);
            }
            if !directives.is_empty() {
                self.policies.push(Policy { directives });
            }
        }
    }

    pub fn parse(value: &str) -> ContentSecurityPolicy {
        let mut policy = ContentSecurityPolicy::new();
        policy.add_header(value);
        policy
    }

    pub fn is_empty(&self) -> bool {
        self.policies.is_empty()
    }

    pub fn len(&self) -> usize {
        self.policies.len()
    }

    /// Whether `target_url` is allowed for `directive` from `page_url`. An
    /// absent directive falls back to `default-src`; a policy that names
    /// neither allows everything.
    pub fn allows(&self, directive: &str, page_url: &str, target_url: &str) -> bool {
        if self.policies.is_empty() {
            return true;
        }
        self.policies
            .iter()
            .all(|policy| policy_allows(policy, directive, page_url, target_url))
    }

    /// Whether `target_url` is allowed for `connect-src` from `page_url`.
    pub fn allows_connect(&self, page_url: &str, target_url: &str) -> bool {
        self.allows("connect-src", page_url, target_url)
    }

    /// Whether inline `<script>` elements may run (no policy, or every policy's
    /// `script-src`/`default-src` includes `'unsafe-inline'`).
    pub fn allows_inline_script(&self) -> bool {
        if self.policies.is_empty() {
            return true;
        }
        self.policies.iter().all(|policy| {
            let sources = policy
                .directives
                .get("script-src")
                .or_else(|| policy.directives.get("default-src"));
            match sources {
                None => true,
                Some(sources) => sources
                    .iter()
                    .any(|source| source.eq_ignore_ascii_case("'unsafe-inline'")),
            }
        })
    }

    /// Whether one inline `<script>` may run under this policy: every policy
    /// allows `'unsafe-inline'`, or its `script-src`/`default-src` names the
    /// element's `'nonce-...'` or the body's `'sha256-...'` hash.
    pub fn allows_inline_script_with(&self, nonce: Option<&str>, code: &str) -> bool {
        if self.policies.is_empty() {
            return true;
        }
        let hash_token = format!(
            "'sha256-{}'",
            crate::pins::base64_encode(&crate::pins::sha256(code.as_bytes()))
        );
        let nonce = nonce.map(str::trim).filter(|value| !value.is_empty());
        self.policies.iter().all(|policy| {
            let sources = policy
                .directives
                .get("script-src")
                .or_else(|| policy.directives.get("default-src"));
            let Some(sources) = sources else {
                return true;
            };
            if sources
                .iter()
                .any(|source| source.eq_ignore_ascii_case("'unsafe-inline'"))
            {
                return true;
            }
            if let Some(nonce) = nonce {
                let token = format!("'nonce-{nonce}'");
                if sources.iter().any(|source| source == &token) {
                    return true;
                }
            }
            sources.iter().any(|source| source == &hash_token)
        })
    }
}

impl fmt::Display for ContentSecurityPolicy {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        for (index, policy) in self.policies.iter().enumerate() {
            if index > 0 {
                f.write_str(", ")?;
            }
            for (position, (name, sources)) in policy.directives.iter().enumerate() {
                if position > 0 {
                    f.write_str("; ")?;
                }
                f.write_str(name)?;
                for source in sources {
                    write!(f, " {source}")?;
                }
            }
        }
        Ok(())
    }
}

fn policy_allows(policy: &Policy, directive: &str, page_url: &str, target_url: &str) -> bool {
    let sources = policy
        .directives
        .get(&directive.to_ascii_lowercase())
        .or_else(|| policy.directives.get("default-src"));
    let Some(sources) = sources else {
        return true;
    };
    if sources.is_empty() {
        return true;
    }
    sources
        .iter()
        .any(|source| source_matches(source, page_url, target_url))
}

fn source_matches(source: &str, page_url: &str, target_url: &str) -> bool {
    if source.eq_ignore_ascii_case("'none'") {
        return false;
    }
    if source.eq_ignore_ascii_case("'self'") {
        return match (parse_origin(page_url), parse_origin(target_url)) {
            (Some(page), Some(target)) => page == target,
            _ => false,
        };
    }
    if let Some(scheme) = source.strip_suffix(':') {
        let target_scheme = target_url
            .split(':')
            .next()
            .unwrap_or("")
            .trim()
            .to_ascii_lowercase();
        return scheme.eq_ignore_ascii_case(&target_scheme);
    }
    let Some(target) = parse_origin(target_url) else {
        return false;
    };
    if source == "*" {
        return matches!(target.scheme.as_str(), "http" | "https" | "ws" | "wss");
    }
    if let Some(scheme) = source.strip_suffix(':') {
        return scheme.eq_ignore_ascii_case(&target.scheme);
    }
    let (scheme, rest) = if let Some((scheme, rest)) = source.split_once("://") {
        (Some(scheme.to_ascii_lowercase()), rest)
    } else {
        (None, source)
    };
    if let Some(scheme) = scheme {
        if !scheme.eq_ignore_ascii_case(&target.scheme) {
            return false;
        }
    }
    let (authority, path) = match rest.find('/') {
        Some(index) => (&rest[..index], &rest[index..]),
        None => (rest, ""),
    };
    let (host_pattern, port) = split_host_port(authority);
    let host_ok = if let Some(suffix) = host_pattern.strip_prefix("*.") {
        target.host == suffix || target.host.ends_with(&format!(".{suffix}"))
    } else {
        target.host.eq_ignore_ascii_case(host_pattern)
    };
    if !host_ok {
        return false;
    }
    if let Some(port) = port {
        let target_port = target.port.unwrap_or_else(|| default_port(&target.scheme));
        if target_port != port {
            return false;
        }
    }
    if path.is_empty() {
        return true;
    }
    let target_path = crate::storage::url_path(target_url);
    target_path == path || target_path.starts_with(&format!("{}/", path.trim_end_matches('/')))
}

fn split_host_port(authority: &str) -> (&str, Option<u16>) {
    if authority.starts_with('[') {
        if let Some(end) = authority.find(']') {
            let host = &authority[..=end];
            let tail = &authority[end + 1..];
            let port = tail
                .strip_prefix(':')
                .and_then(|digits| digits.parse::<u16>().ok());
            return (host, port);
        }
    }
    match authority.rsplit_once(':') {
        Some((host, port)) if port.chars().all(|ch| ch.is_ascii_digit()) => {
            (host, port.parse::<u16>().ok())
        }
        _ => (authority, None),
    }
}

fn default_port(scheme: &str) -> u16 {
    match scheme {
        "https" | "wss" => 443,
        _ => 80,
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::net::{HttpResponse, Network, RequestInit, ScriptedTransport};
    use crate::runtime::test_support::RecordingRuntime;
    use crate::storage::CookieJar;

    fn response(status: u16, body: &str) -> HttpResponse {
        HttpResponse {
            status,
            status_text: "OK".to_string(),
            headers: crate::net::HeaderMap::new(),
            body: body.as_bytes().to_vec(),
            url: String::new(),
            from_cache: false,
        }
    }

    #[test]
    fn parses_csp_directives_and_matches_sources() {
        let csp = ContentSecurityPolicy::parse(
            "default-src 'self'; script-src 'self' https://cdn.example.com *.trusted.test; \
             connect-src 'self' https:; img-src data: *",
        );
        assert!(!csp.is_empty());
        assert!(csp.allows("connect-src", "https://app.test/app", "https://api.test/data"));
        assert!(csp.allows("connect-src", "https://app.test/app", "https://app.test/api"));
        assert!(!csp.allows("fetch", "https://app.test/app", "http://api.test/data"));
        assert!(csp.allows("script-src", "https://app.test/app", "https://cdn.example.com/a.js"));
        assert!(csp.allows("script-src", "https://app.test/app", "https://img.trusted.test/a.js"));
        assert!(csp.allows("script-src", "https://app.test/app", "https://trusted.test/a.js"));
        assert!(!csp.allows("script-src", "https://app.test/app", "https://evil.test/a.js"));
        assert!(!csp.allows("script-src", "https://app.test/app", "http://cdn.example.com/a.js"));
        assert!(csp.allows("img-src", "https://app.test/app", "data:image/png;base64,AA"));
        assert!(csp.allows("img-src", "https://app.test/app", "https://any.test/x.png"));

        // Every policy in a comma-separated header must allow.
        let both = ContentSecurityPolicy::parse(
            "connect-src 'self', connect-src 'self' https://api.test",
        );
        assert_eq!(both.len(), 2);
        assert!(!both.allows("connect-src", "https://app.test/app", "https://api.test/x"));
        assert!(both.allows("connect-src", "https://app.test/app", "https://app.test/x"));
        assert!(ContentSecurityPolicy::new().allows("connect-src", "https://a/", "http://b/"));
        assert_eq!(
            csp.to_string().contains("script-src"),
            true,
            "round-trips to text"
        );
    }

    #[test]
    fn csp_blocks_inline_scripts_unless_unsafe_inline() {
        assert!(ContentSecurityPolicy::new().allows_inline_script());
        assert!(!ContentSecurityPolicy::parse("script-src 'self'").allows_inline_script());
        assert!(!ContentSecurityPolicy::parse("default-src 'self'").allows_inline_script());
        assert!(ContentSecurityPolicy::parse("script-src 'self' 'unsafe-inline'").allows_inline_script());
        assert!(!ContentSecurityPolicy::parse(
            "script-src 'unsafe-inline', script-src 'self'"
        )
        .allows_inline_script());
    }

    #[test]
    fn inline_script_nonces_and_sha256_hashes_match_each_policy() {
        let nonce_policy = ContentSecurityPolicy::parse("script-src 'nonce-good' 'self'");
        assert!(nonce_policy.allows_inline_script_with(Some("good"), "run()"));
        assert!(!nonce_policy.allows_inline_script_with(Some("bad"), "run()"));
        assert!(!nonce_policy.allows_inline_script_with(None, "run()"));

        let code = "alert('hash')";
        let digest = crate::pins::base64_encode(&crate::pins::sha256(code.as_bytes()));
        let hash_policy =
            ContentSecurityPolicy::parse(&format!("script-src 'self' 'sha256-{digest}'"));
        assert!(hash_policy.allows_inline_script_with(None, code));
        assert!(!hash_policy.allows_inline_script_with(None, "alert('other')"));
        assert!(hash_policy.allows_inline_script_with(Some("ignored"), code));

        let both = ContentSecurityPolicy::parse(
            "script-src 'nonce-abc'; default-src 'sha256-missing'",
        );
        assert!(!both.allows_inline_script_with(None, "x"));
        assert!(both.allows_inline_script_with(Some("abc"), "x"));
        assert!(ContentSecurityPolicy::new().allows_inline_script_with(None, "anything"));
    }

    #[test]
    fn network_blocks_connect_src_violations() {
        let transport = ScriptedTransport::new(vec![Ok(response(200, "ok"))]);
        let network = Network::with_transport(transport);
        network.set_content_security_policy(ContentSecurityPolicy::parse(
            "connect-src 'self' https://api.test",
        ));
        let cookies = CookieJar::new();
        let error = network
            .fetch(
                "https://app.test/app",
                "https://other.test/data",
                &RequestInit::default(),
                &cookies,
                100,
            )
            .unwrap_err();
        match error {
            crate::net::NetError::CspBlocked { directive, .. } => {
                assert_eq!(directive, "connect-src");
            }
            other => panic!("unexpected error: {other:?}"),
        }
        network
            .fetch(
                "https://app.test/app",
                "https://app.test/api",
                &RequestInit::default(),
                &cookies,
                100,
            )
            .unwrap();
        assert_eq!(network.content_security_policy().len(), 1);
    }

    #[test]
    fn page_meta_csp_blocks_inline_scripts() {
        use crate::Page;
        let mut page = Page::parse(
            "<meta http-equiv=\"Content-Security-Policy\" content=\"script-src 'self'\">\
             <script>first()</script>",
        );
        assert_eq!(page.csp.len(), 1);
        let mut runtime = RecordingRuntime::new();
        page.run_scripts(&mut runtime).unwrap();
        assert!(runtime.evals.is_empty(), "inline script blocked by CSP");
        page.apply_csp_header("script-src 'self' 'unsafe-inline'");
        page.run_scripts(&mut runtime).unwrap();
        assert!(!runtime.evals.is_empty(), "unsafe-inline allows the script");
    }
}
