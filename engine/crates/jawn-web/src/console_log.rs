//! Page console/error log with privacy filtering and rate limits (A4.4).
//!
//! Page `console.*` calls and captured script failures go through the house
//! privacy filter before reaching the log, are deduplicated with a repeat count,
//! capped by entry/message/rate limits, and drained by the host with `take()`.
//! The host may install its own filter (`set_filter`); the built-in default
//! redacts obvious secrets (password/token/authorization/... pairs, bearer
//! tokens and long base64-ish runs) so a page can never log a credential raw.

use std::sync::{Arc, Mutex};

/// A host-supplied privacy filter: input text in, filtered text out.
pub type PrivacyFilter = Arc<dyn Fn(&str) -> String + Send + Sync>;

pub const DEFAULT_CONSOLE_ENTRIES: usize = 64;
pub const DEFAULT_CONSOLE_MESSAGE_BYTES: usize = 1024;
pub const DEFAULT_CONSOLE_MESSAGES: usize = 512;

#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub enum ConsoleLevel {
    Log,
    Info,
    Warn,
    Error,
    Debug,
}

impl ConsoleLevel {
    pub fn as_str(&self) -> &'static str {
        match self {
            ConsoleLevel::Log => "log",
            ConsoleLevel::Info => "info",
            ConsoleLevel::Warn => "warn",
            ConsoleLevel::Error => "error",
            ConsoleLevel::Debug => "debug",
        }
    }

    pub fn parse(value: &str) -> Option<ConsoleLevel> {
        match value {
            "log" => Some(ConsoleLevel::Log),
            "info" => Some(ConsoleLevel::Info),
            "warn" => Some(ConsoleLevel::Warn),
            "error" => Some(ConsoleLevel::Error),
            "debug" => Some(ConsoleLevel::Debug),
            _ => None,
        }
    }
}

/// One pending console line (deduplicated with a repeat count).
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct ConsoleEntry {
    pub level: ConsoleLevel,
    pub message: String,
    pub count: usize,
}

impl ConsoleEntry {
    /// One printable line for the house log.
    pub fn line(&self) -> String {
        if self.count > 1 {
            format!("{}: {} (x{})", self.level.as_str(), self.message, self.count)
        } else {
            format!("{}: {}", self.level.as_str(), self.message)
        }
    }
}

struct ConsoleInner {
    entries: Vec<ConsoleEntry>,
    messages_seen: usize,
    dropped: usize,
    max_entries: usize,
    max_message_bytes: usize,
    max_messages: usize,
    filter: PrivacyFilter,
}

/// A shareable page console log (the host functions hold a clone).
#[derive(Clone)]
pub struct ConsoleLog {
    inner: Arc<Mutex<ConsoleInner>>,
}

impl Default for ConsoleLog {
    fn default() -> ConsoleLog {
        ConsoleLog::new()
    }
}

impl ConsoleLog {
    pub fn new() -> ConsoleLog {
        ConsoleLog::with_limits(
            DEFAULT_CONSOLE_ENTRIES,
            DEFAULT_CONSOLE_MESSAGE_BYTES,
            DEFAULT_CONSOLE_MESSAGES,
        )
    }

    pub fn with_limits(
        max_entries: usize,
        max_message_bytes: usize,
        max_messages: usize,
    ) -> ConsoleLog {
        ConsoleLog {
            inner: Arc::new(Mutex::new(ConsoleInner {
                entries: Vec::new(),
                messages_seen: 0,
                dropped: 0,
                max_entries: max_entries.max(1),
                max_message_bytes: max_message_bytes.max(16),
                max_messages: max_messages.max(1),
                filter: Arc::new(privacy_filter_text),
            })),
        }
    }

    /// Replace the privacy filter (the host shell can install the house one).
    pub fn set_filter(&self, filter: PrivacyFilter) {
        if let Ok(mut inner) = self.inner.lock() {
            inner.filter = filter;
        }
    }

    fn lock(&self) -> std::sync::MutexGuard<'_, ConsoleInner> {
        self.inner.lock().unwrap_or_else(|poison| poison.into_inner())
    }

    /// Record one console/error message. Returns false when the per-drain rate
    /// limit dropped it.
    pub fn record(&self, level: ConsoleLevel, message: &str) -> bool {
        let mut inner = self.lock();
        if inner.messages_seen >= inner.max_messages {
            inner.dropped += 1;
            return false;
        }
        let filtered = (inner.filter)(message);
        let mut text = filtered.trim().to_string();
        if text.is_empty() {
            text = "(empty)".to_string();
        }
        if text.len() > inner.max_message_bytes {
            text = truncate_at_char_boundary(
                &text,
                inner.max_message_bytes.saturating_sub(3),
            );
            text.push('…');
        }
        inner.messages_seen += 1;
        if let Some(entry) = inner
            .entries
            .iter_mut()
            .find(|entry| entry.level == level && entry.message == text)
        {
            entry.count += 1;
            return true;
        }
        if inner.entries.len() >= inner.max_entries {
            inner.entries.remove(0);
            inner.dropped += 1;
        }
        inner.entries.push(ConsoleEntry {
            level,
            message: text,
            count: 1,
        });
        true
    }

    pub fn pending(&self) -> Vec<ConsoleEntry> {
        self.lock().entries.clone()
    }

    /// Drain the pending entries for the house log and start a new rate window.
    pub fn take(&self) -> Vec<ConsoleEntry> {
        let mut inner = self.lock();
        inner.messages_seen = 0;
        std::mem::take(&mut inner.entries)
    }

    pub fn pending_count(&self) -> usize {
        self.lock().entries.len()
    }

    pub fn dropped_count(&self) -> usize {
        self.lock().dropped
    }

    pub fn clear(&self) {
        let mut inner = self.lock();
        inner.entries.clear();
        inner.messages_seen = 0;
    }
}

fn truncate_at_char_boundary(text: &str, max_bytes: usize) -> String {
    if text.len() <= max_bytes {
        return text.to_string();
    }
    let mut end = 0usize;
    for (index, ch) in text.char_indices() {
        if index + ch.len_utf8() > max_bytes {
            break;
        }
        end = index + ch.len_utf8();
    }
    text[..end].to_string()
}

/// Redact `user:password@` credentials embedded in a URL authority.
fn redact_url_credentials(text: &str) -> String {
    let mut out = String::with_capacity(text.len());
    let mut rest = text;
    while let Some(position) = rest.find("://") {
        out.push_str(&rest[..position + 3]);
        let after = &rest[position + 3..];
        let end = after.find(' ').unwrap_or(after.len());
        let authority = &after[..end];
        let host_end = authority
            .find(['/', '?', '#'])
            .unwrap_or(authority.len());
        let host_part = &authority[..host_end];
        if let Some(at) = host_part.rfind('@') {
            out.push_str("[redacted]@");
            out.push_str(&host_part[at + 1..]);
            out.push_str(&authority[host_end..]);
        } else {
            out.push_str(authority);
        }
        rest = &after[end..];
    }
    out.push_str(rest);
    out
}

/// Redact secret query-string parameters (`?token=...&page=2`).
fn redact_query_secrets(text: &str) -> String {
    text.split(' ')
        .map(|token| {
            if !token.contains('=') || !(token.contains('?') || token.contains('&')) {
                return token.to_string();
            }
            let query_start = token.find(|ch| ch == '?' || ch == '&').unwrap();
            let prefix = &token[..query_start + 1];
            let rest = &token[query_start + 1..];
            let (params, suffix) = match rest.find('#') {
                Some(index) => (&rest[..index], &rest[index..]),
                None => (rest, ""),
            };
            let redacted: Vec<String> = params
                .split('&')
                .map(|pair| match pair.split_once('=') {
                    Some((key, value))
                        if !value.is_empty() && is_secret_key(&clean_word(key)) =>
                    {
                        format!("{key}=[redacted]")
                    }
                    _ => pair.to_string(),
                })
                .collect();
            format!("{prefix}{}{suffix}", redacted.join("&"))
        })
        .collect::<Vec<_>>()
        .join(" ")
}

fn is_secret_key(word: &str) -> bool {
    matches!(
        word,
        "password"
            | "passwd"
            | "pass"
            | "passphrase"
            | "token"
            | "access_token"
            | "refresh_token"
            | "secret"
            | "api_key"
            | "apikey"
            | "api-key"
            | "authorization"
            | "cookie"
            | "session"
            | "sessionid"
            | "sid"
    ) || word.contains("password")
        || word.contains("passwd")
        || word.ends_with("token")
        || word.ends_with("secret")
        || word.ends_with("api_key")
        || word.ends_with("apikey")
        || word.ends_with("api-key")
        || word.ends_with("authorization")
        || word.ends_with("cookie")
}

fn clean_word(token: &str) -> String {
    token
        .trim_matches(|ch: char| {
            !ch.is_ascii_alphanumeric() && ch != '_' && ch != '-' && ch != '+'
        })
        .to_ascii_lowercase()
}

fn looks_like_token_secret(token: &str) -> bool {
    let trimmed = token.trim_matches(|ch: char| {
        !ch.is_ascii_alphanumeric() && ch != '+' && ch != '/' && ch != '=' && ch != '-' && ch != '_'
    });
    if trimmed.len() < 32 || trimmed.starts_with("http") || trimmed.starts_with('/') {
        return false;
    }
    let mut has_digit = false;
    let mut has_alpha = false;
    for ch in trimmed.chars() {
        if ch.is_ascii_digit() {
            has_digit = true;
        } else if ch.is_ascii_alphabetic() {
            has_alpha = true;
        } else if !matches!(ch, '+' | '/' | '=' | '-' | '_') {
            return false;
        }
    }
    has_digit && has_alpha
}

/// Built-in conservative privacy filter for page console/error lines.
pub fn privacy_filter_text(text: &str) -> String {
    let cleaned: String = text
        .chars()
        .map(|ch| {
            if ch == '\n' || ch == '\t' || ch == '\r' || ch.is_control() {
                ' '
            } else {
                ch
            }
        })
        .collect();
    let cleaned = redact_query_secrets(&redact_url_credentials(&cleaned));
    let mut out = String::with_capacity(cleaned.len());
    let mut redact_next = false;
    for token in cleaned.split(' ') {
        if token.is_empty() {
            continue;
        }
        if redact_next {
            if !out.is_empty() && !out.ends_with(' ') {
                out.push(' ');
            }
            let word = clean_word(token);
            if word == "bearer" || word == "basic" {
                out.push_str(token);
                redact_next = true;
            } else {
                out.push_str("[redacted]");
                redact_next = false;
            }
            continue;
        }
        let mut keyed = false;
        for separator in ['=', ':'] {
            if let Some((key, value)) = token.split_once(separator) {
                if is_secret_key(&clean_word(key))
                    && !value.is_empty()
                    && !key.contains('?')
                    && !key.contains('&')
                {
                    if !out.is_empty() && !out.ends_with(' ') {
                        out.push(' ');
                    }
                    out.push_str(key);
                    out.push(separator);
                    out.push_str("[redacted]");
                    keyed = true;
                    break;
                }
            }
        }
        if keyed {
            continue;
        }
        let word = clean_word(token);
        if !out.is_empty() && !out.ends_with(' ') {
            out.push(' ');
        }
        if is_secret_key(&word) {
            out.push_str(token);
            redact_next = true;
            continue;
        }
        if word == "bearer" {
            out.push_str(token);
            redact_next = true;
            continue;
        }
        if looks_like_token_secret(token) {
            out.push_str("[redacted]");
            continue;
        }
        out.push_str(token);
    }
    out.trim_end().to_string()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn privacy_filter_redacts_secret_pairs_bearer_and_long_tokens() {
        let filtered = privacy_filter_text("login password=hunter2 token: abc123");
        assert!(!filtered.contains("hunter2"), "{filtered}");
        assert!(!filtered.contains("abc123"), "{filtered}");
        assert!(filtered.contains("password=[redacted]"), "{filtered}");
        assert!(filtered.contains("token: [redacted]"), "{filtered}");

        let bearer = privacy_filter_text("Authorization: Bearer abcdef");
        assert!(!bearer.contains("abcdef"), "{bearer}");
        assert!(bearer.contains("Bearer [redacted]"), "{bearer}");

        let long = "a1".repeat(24);
        let scrubbed = privacy_filter_text(&format!("value {long} end"));
        assert!(!scrubbed.contains(&long), "{scrubbed}");
        assert!(scrubbed.contains("[redacted]"), "{scrubbed}");

        assert_eq!(privacy_filter_text("hello world\nnext"), "hello world next");
        assert_eq!(privacy_filter_text("plain Error: x is undefined"), "plain Error: x is undefined");
    }

    #[test]
    fn privacy_filter_redacts_url_credentials_and_query_secret_tokens() {
        let filtered = privacy_filter_text(
            "fetch failed https://acct:cred@example.test/path?token=qtok42&page=2",
        );
        assert!(!filtered.contains("cred@"), "{filtered}");
        assert!(!filtered.contains("qtok42"), "{filtered}");
        assert!(
            filtered.contains("https://[redacted]@example.test/path"),
            "{filtered}"
        );
        assert!(filtered.contains("token=[redacted]"), "{filtered}");
        assert!(filtered.contains("page=2"), "{filtered}");

        let query_only = privacy_filter_text("/api/items?password=pw999&sort=asc");
        assert!(!query_only.contains("pw999"), "{query_only}");
        assert!(query_only.contains("password=[redacted]"), "{query_only}");
        assert!(query_only.contains("sort=asc"), "{query_only}");

        assert_eq!(
            privacy_filter_text("see https://example.test/path?page=2 now"),
            "see https://example.test/path?page=2 now"
        );
        let auth = privacy_filter_text("Authorization: Basic dXNlcjpwYXNz");
        assert!(!auth.contains("dXNlcjpwYXNz"), "{auth}");
        let set_cookie = privacy_filter_text("Set-Cookie: sid=abc123");
        assert!(!set_cookie.contains("abc123"), "{set_cookie}");
    }

    #[test]
    fn console_log_filters_dedupes_caps_and_rates() {
        let log = ConsoleLog::with_limits(2, 32, 3);
        assert!(log.record(ConsoleLevel::Log, "hello"));
        assert!(log.record(ConsoleLevel::Log, "hello"));
        let entries = log.pending();
        assert_eq!(entries.len(), 1);
        assert_eq!(entries[0].count, 2);
        assert_eq!(entries[0].line(), "log: hello (x2)");

        assert!(log.record(ConsoleLevel::Error, "password=topsecret"));
        let entries = log.pending();
        assert_eq!(entries.len(), 2);
        assert!(entries[1].message.contains("[redacted]"));
        assert!(!entries[1].message.contains("topsecret"));

        // Over the per-drain rate limit: dropped and counted.
        assert!(!log.record(ConsoleLevel::Warn, "third"));
        assert_eq!(log.dropped_count(), 1);
        let taken = log.take();
        assert_eq!(taken.len(), 2);
        assert!(log.pending().is_empty());
        // A new window accepts again; a third distinct entry drops the oldest.
        assert!(log.record(ConsoleLevel::Log, "one"));
        let long = "x".repeat(64);
        assert!(log.record(ConsoleLevel::Log, &long));
        assert!(log.record(ConsoleLevel::Log, "two"));
        assert_eq!(log.pending_count(), 2);
        assert!(!log.pending()[0].message.contains(&long));
    }

    #[test]
    fn console_log_custom_filter_and_levels() {
        let log = ConsoleLog::default();
        log.set_filter(Arc::new(|text| text.replace("secret", "***")));
        assert!(log.record(ConsoleLevel::Warn, "a secret line"));
        assert_eq!(log.pending()[0].message, "a *** line");
        assert_eq!(ConsoleLevel::parse("error"), Some(ConsoleLevel::Error));
        assert_eq!(ConsoleLevel::parse("bogus"), None);
        assert_eq!(ConsoleLevel::Info.as_str(), "info");
        let multibyte = "é".repeat(40);
        let capped = ConsoleLog::with_limits(4, 20, 10);
        capped.record(ConsoleLevel::Log, &multibyte);
        let message = &capped.pending()[0].message;
        assert!(message.len() <= 20, "{}", message.len());
        assert!(message.ends_with('…'));
    }
}
