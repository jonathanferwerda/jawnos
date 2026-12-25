//! Session history API core for `jawn-web` (A4).
//!
//! `History` keeps the page's session history entries (URL, title and a
//! serialized state string), resolves `pushState`/`replaceState` URLs against
//! the current entry, refuses cross-origin state changes, truncates forward
//! entries on a new push and caps the stack. `history.pushState`,
//! `replaceState`, `go`, `back`, `forward`, `length` and `state` in
//! `JAWNOS_HISTORY_SHIM_JS` call the `__jawn_history_*` host functions and
//! dispatch `popstate` when the index moves.

use std::fmt;
use std::sync::{Arc, Mutex, MutexGuard};

use crate::net::resolve_url;
use crate::runtime::{JsError, JsRuntime, JsValue};
use crate::storage::origin_of;

pub const MAX_HISTORY_ENTRIES: usize = 50;
pub const MAX_STATE_BYTES: usize = 64 * 1024;

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum HistoryError {
    InvalidUrl(String),
    CrossOrigin { from: String, to: String },
    StateTooLarge(usize),
}

impl fmt::Display for HistoryError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            HistoryError::InvalidUrl(url) => write!(f, "invalid history URL: {url}"),
            HistoryError::CrossOrigin { from, to } => {
                write!(f, "history state cannot cross origin from {from} to {to}")
            }
            HistoryError::StateTooLarge(size) => {
                write!(f, "history state is {size} bytes, over the cap")
            }
        }
    }
}

impl std::error::Error for HistoryError {}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct HistoryEntry {
    pub url: String,
    pub title: String,
    /// Serialized state (`"null"` for the initial entry).
    pub state: String,
}

impl HistoryEntry {
    fn new(url: &str) -> HistoryEntry {
        HistoryEntry {
            url: url.to_string(),
            title: String::new(),
            state: "null".to_string(),
        }
    }
}

#[derive(Debug)]
struct HistoryState {
    entries: Vec<HistoryEntry>,
    index: usize,
    page_url: String,
    origin: Option<String>,
    max_entries: usize,
}

/// Per-page session history; clones share the same state.
#[derive(Clone, Debug)]
pub struct History {
    inner: Arc<Mutex<HistoryState>>,
}

impl Default for History {
    fn default() -> History {
        History::with_limit(MAX_HISTORY_ENTRIES)
    }
}

impl History {
    pub fn new() -> History {
        History::default()
    }

    pub fn with_limit(max_entries: usize) -> History {
        History {
            inner: Arc::new(Mutex::new(HistoryState {
                entries: Vec::new(),
                index: 0,
                page_url: "about:blank".to_string(),
                origin: None,
                max_entries: max_entries.max(1),
            })),
        }
    }

    fn lock(&self) -> MutexGuard<'_, HistoryState> {
        self.inner
            .lock()
            .unwrap_or_else(|poison| poison.into_inner())
    }

    /// Seed the history for `page_url` when it is empty (called when the page
    /// URL is installed).
    pub fn configure(&self, page_url: &str) {
        let mut state = self.lock();
        state.page_url = page_url.to_string();
        state.origin = origin_of(page_url);
        if state.entries.is_empty() {
            state.entries.push(HistoryEntry::new(page_url));
            state.index = 0;
        }
    }

    fn resolve_target(
        state: &HistoryState,
        url: Option<&str>,
    ) -> Result<String, HistoryError> {
        let base = state
            .entries
            .get(state.index)
            .map(|entry| entry.url.as_str())
            .unwrap_or(state.page_url.as_str());
        let target = match url.map(str::trim).filter(|value| !value.is_empty()) {
            Some(reference) => resolve_url(base, reference)
                .ok_or_else(|| HistoryError::InvalidUrl(reference.to_string()))?,
            None => base.to_string(),
        };
        if let Some(origin) = &state.origin {
            let target_origin = origin_of(&target).unwrap_or_default();
            if &target_origin != origin {
                return Err(HistoryError::CrossOrigin {
                    from: origin.clone(),
                    to: target_origin,
                });
            }
        }
        Ok(target)
    }

    fn validate_state(state: &str) -> Result<String, HistoryError> {
        if state.len() > MAX_STATE_BYTES {
            return Err(HistoryError::StateTooLarge(state.len()));
        }
        if state.trim().is_empty() {
            Ok("null".to_string())
        } else {
            Ok(state.to_string())
        }
    }

    /// Push a new entry after the current one; returns the resolved URL.
    pub fn push_state(
        &self,
        state_json: &str,
        title: &str,
        url: Option<&str>,
    ) -> Result<String, HistoryError> {
        let serialized = History::validate_state(state_json)?;
        let mut state = self.lock();
        if state.entries.is_empty() {
            let page_url = state.page_url.clone();
            state.entries.push(HistoryEntry::new(&page_url));
        }
        let target = History::resolve_target(&state, url)?;
        let next_index = state.index + 1;
        state.entries.truncate(next_index);
        state.entries.push(HistoryEntry {
            url: target.clone(),
            title: title.to_string(),
            state: serialized,
        });
        while state.entries.len() > state.max_entries {
            state.entries.remove(0);
        }
        state.index = state.entries.len().saturating_sub(1);
        Ok(target)
    }

    /// Replace the current entry; returns the resolved URL.
    pub fn replace_state(
        &self,
        state_json: &str,
        title: &str,
        url: Option<&str>,
    ) -> Result<String, HistoryError> {
        let serialized = History::validate_state(state_json)?;
        let mut state = self.lock();
        if state.entries.is_empty() {
            let page_url = state.page_url.clone();
            state.entries.push(HistoryEntry::new(&page_url));
        }
        let target = History::resolve_target(&state, url)?;
        let index = state.index.min(state.entries.len() - 1);
        state.entries[index] = HistoryEntry {
            url: target.clone(),
            title: title.to_string(),
            state: serialized,
        };
        state.index = index;
        Ok(target)
    }

    /// Move `delta` entries; returns the new entry when the index moved.
    pub fn go(&self, delta: i32) -> Option<HistoryEntry> {
        if delta == 0 {
            return None;
        }
        let mut state = self.lock();
        if state.entries.is_empty() {
            return None;
        }
        let target = state.index as i64 + delta as i64;
        if target < 0 || target >= state.entries.len() as i64 {
            return None;
        }
        let target = target as usize;
        if target == state.index {
            return None;
        }
        state.index = target;
        state.entries.get(target).cloned()
    }

    pub fn back(&self) -> Option<HistoryEntry> {
        self.go(-1)
    }

    pub fn forward(&self) -> Option<HistoryEntry> {
        self.go(1)
    }

    pub fn current(&self) -> HistoryEntry {
        let state = self.lock();
        state
            .entries
            .get(state.index)
            .cloned()
            .unwrap_or_else(|| HistoryEntry::new(&state.page_url))
    }

    pub fn length(&self) -> usize {
        self.lock().entries.len()
    }

    pub fn index(&self) -> usize {
        self.lock().index
    }

    pub fn entries(&self) -> Vec<HistoryEntry> {
        self.lock().entries.clone()
    }

    pub fn can_go_back(&self) -> bool {
        let state = self.lock();
        state.index > 0
    }

    pub fn can_go_forward(&self) -> bool {
        let state = self.lock();
        state.index + 1 < state.entries.len()
    }

    fn state_json(state: &HistoryState) -> String {
        let entry = state
            .entries
            .get(state.index)
            .cloned()
            .unwrap_or_else(|| HistoryEntry::new(&state.page_url));
        format!(
            "{{\"length\":{},\"index\":{},\"url\":{},\"title\":{},\"state\":{},\
             \"canGoBack\":{},\"canGoForward\":{}}}",
            state.entries.len(),
            state.index,
            json_quote(&entry.url),
            json_quote(&entry.title),
            json_quote(&entry.state),
            state.index > 0,
            state.index + 1 < state.entries.len()
        )
    }

    fn entry_json(entry: &HistoryEntry) -> String {
        format!(
            "{{\"url\":{},\"title\":{},\"state\":{}}}",
            json_quote(&entry.url),
            json_quote(&entry.title),
            json_quote(&entry.state)
        )
    }

    /// Register the `__jawn_history_*` host functions and evaluate
    /// `JAWNOS_HISTORY_SHIM_JS`.
    pub fn install_host_functions(
        &self,
        page_url: &str,
        runtime: &mut dyn JsRuntime,
    ) -> Result<(), JsError> {
        self.configure(page_url);
        let history = self.clone();
        runtime.define_host_function(
            "__jawn_history_push",
            crate::hardening::guard_host(Box::new(move |args| {
                let state = string_arg(args.first(), "history state")?;
                let title = string_arg(args.get(1), "history title")?;
                let url = optional_string(args.get(2));
                history
                    .push_state(&state, &title, url.as_deref())
                    .map(JsValue::String)
                    .map_err(|error| JsError::new(error.to_string()))
            })),
        )?;
        let history = self.clone();
        runtime.define_host_function(
            "__jawn_history_replace",
            crate::hardening::guard_host(Box::new(move |args| {
                let state = string_arg(args.first(), "history state")?;
                let title = string_arg(args.get(1), "history title")?;
                let url = optional_string(args.get(2));
                history
                    .replace_state(&state, &title, url.as_deref())
                    .map(JsValue::String)
                    .map_err(|error| JsError::new(error.to_string()))
            })),
        )?;
        let history = self.clone();
        runtime.define_host_function(
            "__jawn_history_go",
            crate::hardening::guard_host(Box::new(move |args| {
                let delta = args
                    .first()
                    .and_then(JsValue::as_f64)
                    .filter(|value| value.is_finite())
                    .ok_or_else(|| JsError::new("history delta must be a number"))?;
                let delta = delta.round().clamp(i32::MIN as f64, i32::MAX as f64) as i32;
                Ok(match history.go(delta) {
                    Some(entry) => JsValue::String(History::entry_json(&entry)),
                    None => JsValue::Null,
                })
            })),
        )?;
        let history = self.clone();
        runtime.define_host_function(
            "__jawn_history_state",
            crate::hardening::guard_host(Box::new(move |_args| {
                let state = history.lock();
                Ok(JsValue::String(History::state_json(&state)))
            })),
        )?;
        runtime.eval(JAWNOS_HISTORY_SHIM_JS)?;
        Ok(())
    }
}

/// JavaScript shim exposing `history` and `popstate` over the host functions.
pub const JAWNOS_HISTORY_SHIM_JS: &str = r#"
(function () {
  var popstateListeners = [];
  function parseEntry(raw) {
    var entry = JSON.parse(String(raw));
    if (!entry || typeof entry !== "object") { return null; }
    return entry;
  }
  function firePopstate(entry) {
    if (!entry) { return; }
    var state = null;
    if (typeof entry.state === "string" && entry.state !== "" && entry.state !== "null") {
      try { state = JSON.parse(entry.state); } catch (error) { state = null; }
    }
    var event = {
      type: "popstate",
      state: state,
      url: entry.url,
      title: entry.title,
      defaultPrevented: false,
      preventDefault: function () { this.defaultPrevented = true; }
    };
    var handler = globalThis.onpopstate;
    if (typeof handler === "function") {
      try { handler.call(globalThis, event); } catch (error) {}
    }
    var snapshot = popstateListeners.slice();
    for (var i = 0; i < snapshot.length; i++) {
      try { snapshot[i].call(globalThis, event); } catch (error) {}
    }
  }
  function go(delta) {
    var raw = __jawn_history_go(Number(delta) || 0);
    if (raw === null || raw === undefined) { return; }
    firePopstate(parseEntry(raw));
  }
  var previousAdd = globalThis.addEventListener;
  globalThis.addEventListener = function (type, listener, options) {
    if (String(type).toLowerCase() === "popstate" && typeof listener === "function") {
      popstateListeners.push(listener);
      return;
    }
    if (typeof previousAdd === "function") {
      return previousAdd.call(this, type, listener, options);
    }
  };
  var previousRemove = globalThis.removeEventListener;
  globalThis.removeEventListener = function (type, listener, options) {
    if (String(type).toLowerCase() === "popstate") {
      var index = popstateListeners.indexOf(listener);
      if (index >= 0) { popstateListeners.splice(index, 1); }
      return;
    }
    if (typeof previousRemove === "function") {
      return previousRemove.call(this, type, listener, options);
    }
  };
  function snapshot() { return JSON.parse(String(__jawn_history_state())); }
  function serialize(state) {
    if (state === undefined) { return "null"; }
    try { return JSON.stringify(state); } catch (error) { return "null"; }
  }
  globalThis.history = {
    get length() { return snapshot().length; },
    get state() {
      var raw = snapshot().state;
      if (typeof raw !== "string" || raw === "" || raw === "null") { return null; }
      try { return JSON.parse(raw); } catch (error) { return null; }
    },
    get scrollRestoration() { return "auto"; },
    set scrollRestoration(value) {},
    pushState: function (state, title, url) {
      __jawn_history_push(
        serialize(state),
        title === undefined || title === null ? "" : String(title),
        url === undefined || url === null ? null : String(url)
      );
    },
    replaceState: function (state, title, url) {
      __jawn_history_replace(
        serialize(state),
        title === undefined || title === null ? "" : String(title),
        url === undefined || url === null ? null : String(url)
      );
    },
    go: function (delta) { go(Number(delta) || 0); },
    back: function () { go(-1); },
    forward: function () { go(1); }
  };
})();
"#;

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

fn optional_string(value: Option<&JsValue>) -> Option<String> {
    value
        .and_then(JsValue::as_str)
        .map(str::trim)
        .filter(|text| !text.is_empty())
        .map(str::to_string)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::runtime::test_support::RecordingRuntime;
    use crate::Page;

    #[test]
    fn history_push_replace_back_forward_and_bounds() {
        let history = History::new();
        history.configure("https://example.com/app/start");
        assert_eq!(history.length(), 1);
        assert_eq!(history.current().url, "https://example.com/app/start");
        assert!(!history.can_go_back() && !history.can_go_forward());

        let url = history
            .push_state("{\"page\":1}", "One", Some("next"))
            .unwrap();
        assert_eq!(url, "https://example.com/app/next");
        assert_eq!(history.length(), 2);
        assert_eq!(history.index(), 1);
        assert!(history.can_go_back());
        assert_eq!(history.current().state, "{\"page\":1}");
        assert_eq!(history.current().title, "One");

        history
            .replace_state("{\"page\":2}", "Two", Some("/two"))
            .unwrap();
        assert_eq!(history.current().url, "https://example.com/two");
        assert_eq!(history.length(), 2);

        let back = history.back().unwrap();
        assert_eq!(back.url, "https://example.com/app/start");
        assert_eq!(history.index(), 0);
        assert!(history.can_go_forward());
        assert!(history.back().is_none());
        assert!(history.go(-5).is_none());
        assert!(history.go(0).is_none());
        let forward = history.forward().unwrap();
        assert_eq!(forward.url, "https://example.com/two");
        assert!(history.forward().is_none());

        history.back();
        history.push_state("null", "Three", Some("three")).unwrap();
        assert_eq!(history.length(), 2, "forward entries are truncated");
        assert_eq!(history.current().url, "https://example.com/app/three");
        assert!(!history.can_go_forward());

        assert!(matches!(
            history.push_state("null", "", Some("https://evil.test/x")),
            Err(HistoryError::CrossOrigin { .. })
        ));
        assert!(matches!(
            history.push_state(
                &"x".repeat(MAX_STATE_BYTES + 1),
                "",
                Some("/two")
            ),
            Err(HistoryError::StateTooLarge(_))
        ));
        assert_eq!(history.push_state("", "", None).unwrap(), "https://example.com/app/three");
        assert_eq!(history.current().state, "null");

        let limited = History::with_limit(2);
        limited.configure("https://example.com/");
        limited.push_state("1", "", Some("/a")).unwrap();
        limited.push_state("2", "", Some("/b")).unwrap();
        assert_eq!(limited.length(), 2);
        assert_eq!(limited.entries()[0].url, "https://example.com/a");
        assert_eq!(limited.index(), 1);
    }

    #[test]
    fn history_host_functions_cross_the_runtime_seam() {
        let history = History::new();
        let mut runtime = RecordingRuntime::new();
        history
            .install_host_functions("https://example.com/start", &mut runtime)
            .unwrap();
        let shim = runtime
            .evals
            .iter()
            .find(|script| script.contains("globalThis.history"))
            .expect("the history shim is installed");
        assert!(shim.contains("pushState"));
        assert!(shim.contains("popstate"));
        assert!(shim.contains("onpopstate"));
        assert_eq!(
            runtime
                .call_global(
                    "__jawn_history_push",
                    &["{\"a\":1}".into(), "One".into(), "/one".into()],
                )
                .unwrap(),
            JsValue::String("https://example.com/one".into())
        );
        let state = runtime
            .call_global("__jawn_history_state", &[])
            .unwrap();
        let state = state.as_str().unwrap();
        assert!(state.contains("\"length\":2"), "{state}");
        assert!(state.contains("\"index\":1"), "{state}");
        assert!(state.contains("\"canGoBack\":true"), "{state}");
        let entry = runtime
            .call_global("__jawn_history_go", &[(-1.0).into()])
            .unwrap();
        let entry = entry.as_str().unwrap();
        assert!(entry.contains("\"url\":\"https://example.com/start\""), "{entry}");
        assert!(runtime
            .call_global("__jawn_history_go", &[(-99.0).into()])
            .unwrap()
            .is_null());
        assert!(runtime
            .call_global(
                "__jawn_history_push",
                &["null".into(), "".into(), "https://evil.test/x".into()],
            )
            .is_err());
        assert!(runtime
            .call_global("__jawn_history_push", &[1.0.into(), "".into(), "".into()])
            .is_err());
    }

    #[test]
    fn page_history_wiring_exposes_the_history() {
        let page = Page::parse("<p>hi</p>");
        let mut runtime = RecordingRuntime::new();
        page.install_history_host_functions("https://example.com/app", &mut runtime)
            .unwrap();
        assert_eq!(page.history.length(), 1);
        runtime
            .call_global(
                "__jawn_history_push",
                &["null".into(), "Next".into(), "next".into()],
            )
            .unwrap();
        assert_eq!(page.history.length(), 2);
        assert_eq!(page.history.current().url, "https://example.com/next");
    }
}
