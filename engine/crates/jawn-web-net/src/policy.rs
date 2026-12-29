//! House policy for `jawn-web` (A4.4).
//!
//! JawnOS is not building a standardized web experience. The engine decides
//! which cookies, storage, scripts and house capabilities a page gets, per
//! origin and per trust level, and enforces them at the host-function boundary
//! rather than in page-visible shim code. `PagePolicy` is the one place the
//! host shell sets those decisions.

use crate::storage::{parse_origin, CookiePolicy, StoragePolicy};
use jawn_web_core::watchdog::WatchdogLimits;

/// Whether a page is one of the house's own screens or arbitrary web content.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum PageTrust {
    /// Arbitrary web content: DOM, network and policy-bound storage only.
    Untrusted,
    /// A first-party Manager page: may install the typed route bridge and
    /// `jawnos.*` capabilities.
    FirstParty,
}

/// Script loading and execution policy (A4.1/A4.4).
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct ScriptPolicy {
    pub allow_inline: bool,
    pub allow_external: bool,
    pub allow_modules: bool,
    /// Whether modules may load from another origin; off keeps the graph
    /// same-origin and refuses remote module dependencies.
    pub allow_remote_modules: bool,
    /// Inline `on*` attributes are a separate, default-deny capability.
    pub allow_inline_handlers: bool,
    /// When true only URLs on the page's own origin may load.
    pub same_origin_only: bool,
    /// An explicit origin allowlist; empty means any `http(s)` origin when
    /// `same_origin_only` is false. `"*"` allows every `http(s)` origin.
    pub allowed_origins: Vec<String>,
    pub max_script_bytes: usize,
    pub max_scripts: usize,
    /// Per-script watchdog caps (0 = unlimited). The instruction budget is
    /// reported by interpreter backends; wall time is enforced by a backend
    /// that can interrupt a running script.
    pub max_script_steps: u64,
    pub max_script_time_ms: u64,
    /// Wall-clock cap for the whole document script turn (0 = unlimited).
    pub max_turn_time_ms: u64,
    /// Backend heap-object cap for the page (0 = backend default). The real
    /// Manager page keeps ~195k live objects after its bundle loads and the
    /// first timer turn peaks past the generic 500k cap, so first-party gets
    /// room; untrusted content stays on the backend default.
    pub max_heap_objects: usize,
}

impl Default for ScriptPolicy {
    fn default() -> ScriptPolicy {
        ScriptPolicy::house()
    }
}

impl ScriptPolicy {
    /// The house default for arbitrary web content: inline and external
    /// scripts run under size/count caps; inline handlers stay off.
    pub fn house() -> ScriptPolicy {
        ScriptPolicy {
            allow_inline: true,
            allow_external: true,
            allow_modules: true,
            allow_remote_modules: true,
            allow_inline_handlers: false,
            same_origin_only: false,
            allowed_origins: Vec::new(),
            max_script_bytes: 2 * 1024 * 1024,
            max_scripts: 64,
            max_script_steps: 5_000_000,
            max_script_time_ms: 1_000,
            max_turn_time_ms: 5_000,
            max_heap_objects: 0,
        }
    }

    /// The first-party Manager default: same-origin scripts only, including
    /// inline handlers.
    pub fn first_party() -> ScriptPolicy {
        ScriptPolicy {
            allow_inline: true,
            allow_external: true,
            allow_modules: true,
            allow_remote_modules: false,
            allow_inline_handlers: true,
            same_origin_only: true,
            allowed_origins: Vec::new(),
            max_script_bytes: 8 * 1024 * 1024,
            max_scripts: 256,
            // The Manager bundle is ~3.4 MB / ~1.01M tokens and evaluates
            // slowly under jawnjs (measured on the table 2026-12-25: the page
            // turn ~8 s, the bundle's share several seconds). Trusted
            // first-party content keeps room; untrusted stays at 5M steps /
            // 1 s per script.
            max_script_steps: 500_000_000,
            max_script_time_ms: 30_000,
            max_turn_time_ms: 120_000,
            max_heap_objects: 2_000_000,
        }
    }

    /// No page script may run.
    pub fn strict() -> ScriptPolicy {
        ScriptPolicy {
            allow_inline: false,
            allow_external: false,
            allow_modules: false,
            allow_remote_modules: false,
            allow_inline_handlers: false,
            same_origin_only: true,
            allowed_origins: Vec::new(),
            max_script_bytes: 0,
            max_scripts: 0,
            max_script_steps: 0,
            max_script_time_ms: 0,
            max_turn_time_ms: 0,
            max_heap_objects: 0,
        }
    }

    pub fn allow_origin(mut self, origin: &str) -> ScriptPolicy {
        self.allowed_origins.push(origin.to_string());
        self
    }

    /// Deny module dependencies from another origin (a house module graph).
    pub fn deny_remote_modules(mut self) -> ScriptPolicy {
        self.allow_remote_modules = false;
        self
    }

    /// The watchdog limits this policy hands to the script runner.
    pub fn watchdog_limits(&self) -> WatchdogLimits {
        WatchdogLimits {
            max_script_steps: self.max_script_steps,
            max_script_time_ms: self.max_script_time_ms,
            max_turn_time_ms: self.max_turn_time_ms,
        }
    }

    /// Whether a runtime-added asset (script or stylesheet) may load for
    /// `page_url`. Dynamic assets come from the page's own origin (JawnOS's own
    /// scripts and CSS) or an explicitly allowed origin; an empty allowlist
    /// does not admit arbitrary http(s) origins, so outsider websites stay
    /// refused even where static page scripts are permissive.
    pub fn allows_dynamic_asset(&self, page_url: &str, target_url: &str) -> bool {
        if let Some(colon) = target_url.find(':') {
            let before = &target_url[..colon];
            let is_scheme = before
                .chars()
                .next()
                .map_or(false, |ch| ch.is_ascii_alphabetic())
                && before
                    .chars()
                    .all(|ch| ch.is_ascii_alphanumeric() || matches!(ch, '+' | '-' | '.'));
            if is_scheme {
                let scheme = before.to_ascii_lowercase();
                if scheme != "http" && scheme != "https" {
                    return false;
                }
            }
        }
        let resolved = crate::net::resolve_url(page_url, target_url)
            .unwrap_or_else(|| target_url.to_string());
        let Some(target) = parse_origin(&resolved) else {
            return false;
        };
        if target.scheme != "http" && target.scheme != "https" {
            return false;
        }
        if let Some(page) = parse_origin(page_url) {
            if page == target {
                return true;
            }
        }
        let origin = target.as_string();
        self.allowed_origins
            .iter()
            .any(|allowed| allowed == "*" || allowed == &origin)
    }

    /// Whether a script URL may be fetched for `page_url`.
    pub fn allows_origin(&self, page_url: &str, target_url: &str) -> bool {
        let resolved = crate::net::resolve_url(page_url, target_url)
            .unwrap_or_else(|| target_url.to_string());
        let Some(target) = parse_origin(&resolved) else {
            return false;
        };
        if target.scheme != "http" && target.scheme != "https" {
            return false;
        }
        let origin = target.as_string();
        if self
            .allowed_origins
            .iter()
            .any(|allowed| allowed == "*" || allowed == &origin)
        {
            return true;
        }
        if self.same_origin_only {
            return parse_origin(page_url).map(|page| page == target).unwrap_or(false);
        }
        // An explicit allowlist that did not match refuses the script.
        self.allowed_origins.is_empty()
    }

    /// Whether a module URL may be part of the graph for `page_url`.
    pub fn allows_module(&self, page_url: &str, target_url: &str) -> bool {
        if !self.allow_modules || !self.allows_origin(page_url, target_url) {
            return false;
        }
        if self.allow_remote_modules {
            return true;
        }
        let resolved = crate::net::resolve_url(page_url, target_url)
            .unwrap_or_else(|| target_url.to_string());
        let Some(target) = parse_origin(&resolved) else {
            return false;
        };
        parse_origin(page_url).map(|page| page == target).unwrap_or(false)
    }
}

/// Stylesheet size/rule caps for one page (A4.4).
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct StylePolicy {
    pub max_stylesheet_bytes: usize,
    pub max_rules: usize,
    pub max_declarations: usize,
}

impl StylePolicy {
    /// No limits (the parser's historical default).
    pub fn unlimited() -> StylePolicy {
        StylePolicy {
            max_stylesheet_bytes: usize::MAX,
            max_rules: usize::MAX,
            max_declarations: usize::MAX,
        }
    }

    /// Arbitrary web content: bounded stylesheet bytes, rules and declarations.
    pub fn house() -> StylePolicy {
        StylePolicy {
            max_stylesheet_bytes: 512 * 1024,
            max_rules: 2_048,
            max_declarations: 16_384,
        }
    }

    /// First-party Manager pages get more room but still bounded.
    pub fn permissive() -> StylePolicy {
        StylePolicy {
            max_stylesheet_bytes: 4 * 1024 * 1024,
            max_rules: 16_384,
            max_declarations: 65_536,
        }
    }

    pub fn has_caps(&self) -> bool {
        self.max_stylesheet_bytes != usize::MAX
            || self.max_rules != usize::MAX
            || self.max_declarations != usize::MAX
    }
}

/// Native jQuery-compatible core policy (A4.8.4). `$`/`jQuery` is installed
/// only for allowed origins; an empty allowlist admits the page's own policy
/// default (first-party and untrusted both allow it), while an explicit list
/// admits only those origins (or `"*"`). The caps keep animation timers and
/// element queues bounded so a page cannot defeat the idle budget.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct JQueryPolicy {
    pub enabled: bool,
    pub allowed_origins: Vec<String>,
    /// Maximum concurrent native animations; 0 makes animations immediate.
    pub max_animations: usize,
    /// Maximum queued functions per element; extra entries are ignored.
    pub max_queue: usize,
}

impl JQueryPolicy {
    /// Arbitrary web content: bounded animation/queue caps.
    pub fn house() -> JQueryPolicy {
        JQueryPolicy {
            enabled: true,
            allowed_origins: Vec::new(),
            max_animations: 32,
            max_queue: 16,
        }
    }

    /// First-party Manager pages: a slightly larger budget.
    pub fn first_party() -> JQueryPolicy {
        JQueryPolicy {
            enabled: true,
            allowed_origins: Vec::new(),
            max_animations: 64,
            max_queue: 32,
        }
    }

    /// No jQuery surface at all for this page.
    pub fn disabled() -> JQueryPolicy {
        JQueryPolicy {
            enabled: false,
            allowed_origins: Vec::new(),
            max_animations: 0,
            max_queue: 0,
        }
    }

    pub fn allow_origin(mut self, origin: &str) -> JQueryPolicy {
        self.allowed_origins.push(origin.to_string());
        self
    }

    pub fn with_caps(mut self, max_animations: usize, max_queue: usize) -> JQueryPolicy {
        self.max_animations = max_animations;
        self.max_queue = max_queue;
        self
    }

    /// Whether `$`/`jQuery` installs for a page at `url`.
    pub fn allows_origin(&self, url: &str) -> bool {
        if !self.enabled {
            return false;
        }
        if self.allowed_origins.is_empty() {
            return true;
        }
        let Some(origin) = parse_origin(url) else {
            return false;
        };
        let page_origin = origin.as_string();
        self.allowed_origins.iter().any(|allowed| {
            let allowed = allowed.trim();
            allowed == "*" || allowed.eq_ignore_ascii_case(&page_origin)
        })
    }
}

/// The complete house policy for one page.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct PagePolicy {
    pub trust: PageTrust,
    pub cookies: CookiePolicy,
    pub storage: StoragePolicy,
    pub scripts: ScriptPolicy,
    /// Native `$`/`jQuery` surface policy (A4.8.4).
    pub jquery: JQueryPolicy,
    /// Worker-thread origins admitted for a first-party page (A4.9.5). Empty
    /// means the page's own origin; a non-empty list admits only those origins
    /// (or `"*"`).
    pub thread_origins: Vec<String>,
    /// Console origins admitted for a first-party page (A4.10.4). Empty means
    /// the page's own http(s) origin; a non-empty list admits only those
    /// origins (or `"*"`).
    pub console_origins: Vec<String>,
    /// Separate from `trust` so a first-party page can decline the bridge.
    pub allow_route_bridge: bool,
    /// Apply the house user stylesheet after site CSS.
    pub house_stylesheet: bool,
    /// Maximum live timers/rAF callbacks the page may hold.
    pub max_timers: usize,
    /// Maximum response body bytes a page fetch/XHR/download may accept.
    pub max_response_bytes: usize,
    /// Maximum live DOM nodes a page may hold (elements, text and comments).
    pub max_dom_nodes: usize,
    /// Stylesheet size/rule/declaration caps.
    pub styles: StylePolicy,
    /// Console log caps: distinct entries, bytes per message, messages per drain.
    pub console_entries: usize,
    pub console_message_bytes: usize,
    pub console_messages: usize,
}

impl PagePolicy {
    /// A first-party Manager page: own scripts, own storage/cookies and the
    /// trusted bridge unless the caller turns it off.
    pub fn first_party() -> PagePolicy {
        PagePolicy {
            trust: PageTrust::FirstParty,
            cookies: CookiePolicy::permissive(),
            storage: StoragePolicy::permissive(),
            scripts: ScriptPolicy::first_party(),
            jquery: JQueryPolicy::first_party(),
            thread_origins: Vec::new(),
            console_origins: Vec::new(),
            allow_route_bridge: true,
            house_stylesheet: false,
            max_timers: 512,
            max_response_bytes: 16 * 1024 * 1024,
            max_dom_nodes: 200_000,
            styles: StylePolicy::permissive(),
            console_entries: 128,
            console_message_bytes: 2048,
            console_messages: 2048,
        }
    }

    /// Arbitrary web content: small cookie/storage budgets, script caps, house
    /// CSS overrides and no route bridge.
    pub fn untrusted() -> PagePolicy {
        PagePolicy {
            trust: PageTrust::Untrusted,
            cookies: CookiePolicy::house(),
            storage: StoragePolicy::house(),
            scripts: ScriptPolicy::house(),
            jquery: JQueryPolicy::house(),
            thread_origins: Vec::new(),
            console_origins: Vec::new(),
            allow_route_bridge: false,
            house_stylesheet: true,
            max_timers: 64,
            max_response_bytes: 2 * 1024 * 1024,
            max_dom_nodes: 20_000,
            styles: StylePolicy::house(),
            console_entries: 64,
            console_message_bytes: 1024,
            console_messages: 512,
        }
    }

    /// The house default is the untrusted page policy.
    pub fn house() -> PagePolicy {
        PagePolicy::untrusted()
    }

    /// The route bridge is a first-party capability only.
    pub fn allows_route_bridge(&self) -> bool {
        self.trust == PageTrust::FirstParty && self.allow_route_bridge
    }

    /// The trust-level check: worker threads are a first-party capability
    /// only (A4.9). URL-aware callers use [`PagePolicy::allows_threads_for`].
    pub fn allows_threads(&self) -> bool {
        self.trust == PageTrust::FirstParty
    }

    /// Worker threads and `jawnos.spawn` are admitted only for a first-party
    /// page on its own origin (A4.9.5): the page URL must parse to an http(s)
    /// origin, and an explicit `thread_origins` allowlist (when set) must admit
    /// it. Untrusted content and non-origin URLs never get threads.
    pub fn allows_threads_for(&self, page_url: &str) -> bool {
        if self.trust != PageTrust::FirstParty {
            return false;
        }
        let Some(origin) = parse_origin(page_url) else {
            return false;
        };
        if origin.scheme != "http" && origin.scheme != "https" {
            return false;
        }
        if self.thread_origins.is_empty() {
            return true;
        }
        let page = origin.as_string();
        self.thread_origins.iter().any(|allowed| {
            let allowed = allowed.trim();
            allowed == "*" || allowed.eq_ignore_ascii_case(&page)
        })
    }

    /// Pin the house origin(s) on which a first-party page may spawn threads.
    pub fn allow_thread_origin(mut self, origin: &str) -> PagePolicy {
        self.thread_origins.push(origin.to_string());
        self
    }

    /// The JS console is a first-party capability only (A4.10).
    pub fn allows_console(&self) -> bool {
        self.trust == PageTrust::FirstParty
    }

    /// The JS console is admitted only for a first-party page on an http(s)
    /// origin (A4.10): untrusted content and non-origin URLs have no console,
    /// and an explicit `console_origins` allowlist (when set) must admit it.
    pub fn allows_console_for(&self, page_url: &str) -> bool {
        if self.trust != PageTrust::FirstParty {
            return false;
        }
        let Some(origin) = parse_origin(page_url) else {
            return false;
        };
        if origin.scheme != "http" && origin.scheme != "https" {
            return false;
        }
        if self.console_origins.is_empty() {
            return true;
        }
        let page = origin.as_string();
        self.console_origins.iter().any(|allowed| {
            let allowed = allowed.trim();
            allowed == "*" || allowed.eq_ignore_ascii_case(&page)
        })
    }

    /// Pin the house origin(s) on which a first-party page may open the JS
    /// console (A4.10.4).
    pub fn allow_console_origin(mut self, origin: &str) -> PagePolicy {
        self.console_origins.push(origin.to_string());
        self
    }

    /// Whether the native jQuery surface installs for a page at `url`.
    pub fn allows_jquery(&self, url: &str) -> bool {
        self.jquery.allows_origin(url)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn dynamic_assets_are_same_origin_or_explicitly_allowed() {
        let house = ScriptPolicy::house();
        assert!(house.allows_dynamic_asset(
            "https://jawnos.test/manager",
            "/js/manager/app.js"
        ));
        assert!(!house.allows_dynamic_asset(
            "https://jawnos.test/manager",
            "https://outsider.test/app.js"
        ));
        assert!(!house.allows_dynamic_asset(
            "https://jawnos.test/manager",
            "https://cdn.outsider.test/style.css?v=1"
        ));
        let allowed = ScriptPolicy::house().allow_origin("https://cdn.example.test");
        assert!(allowed.allows_dynamic_asset(
            "https://jawnos.test/manager",
            "https://cdn.example.test/lib.js"
        ));
        assert!(ScriptPolicy::strict().allows_dynamic_asset(
            "https://jawnos.test/manager",
            "/js/manager/app.js"
        ));
        assert!(!house.allows_dynamic_asset("https://jawnos.test/", "file:///etc/passwd"));
        assert!(!house.allows_dynamic_asset("https://jawnos.test/", "data:text/css,p{}"));
    }

    #[test]
    fn script_policy_checks_origin_allowlists_and_caps() {
        let house = ScriptPolicy::house();
        assert!(house.allows_origin(
            "https://example.com/index.html",
            "https://cdn.example.test/app.js"
        ));
        assert!(!house.allows_origin("https://example.com/", "file:///app.js"));
        assert!(!house.allows_origin("https://example.com/", "ftp://example.com/app.js"));
        let same = ScriptPolicy::first_party();
        assert!(same.allows_origin("https://example.com/a", "/script.js"));
        assert!(!same.allows_origin(
            "https://example.com/",
            "https://cdn.example.test/app.js"
        ));
        let listed = ScriptPolicy::house().allow_origin("https://cdn.example.test");
        assert!(listed.allows_origin(
            "https://example.com/",
            "https://cdn.example.test/app.js"
        ));
        assert!(!listed.allows_origin(
            "https://example.com/",
            "https://other.example.test/app.js"
        ));
        let wildcard = ScriptPolicy::house().allow_origin("*");
        assert!(wildcard.allows_origin(
            "https://example.com/",
            "https://other.example.test/app.js"
        ));
    }

    #[test]
    fn module_policy_can_deny_remote_graphs() {
        let denied = ScriptPolicy::house().deny_remote_modules();
        assert!(denied.allows_module(
            "https://example.test/index.html",
            "/app.js"
        ));
        assert!(!denied.allows_module(
            "https://example.test/index.html",
            "https://cdn.example.test/lib.js"
        ));
        let allowed = ScriptPolicy::house().allow_origin("https://cdn.example.test");
        assert!(allowed.allows_module(
            "https://example.test/index.html",
            "https://cdn.example.test/lib.js"
        ));
        assert!(!ScriptPolicy::strict().allows_module(
            "https://example.test/index.html",
            "/app.js"
        ));
    }

    #[test]
    fn threads_are_admitted_only_for_first_party_on_an_allowed_origin() {
        let first = PagePolicy::first_party();
        assert!(first.allows_threads_for("https://jawnos.test/manager"));
        assert!(!first.allows_threads_for("file:///tmp/page.html"));
        assert!(!first.allows_threads_for("not a url"));
        assert!(!PagePolicy::untrusted().allows_threads_for("https://jawnos.test/manager"));
        let pinned = PagePolicy::first_party().allow_thread_origin("https://jawnos.test");
        assert!(pinned.allows_threads_for("https://jawnos.test/manager"));
        assert!(!pinned.allows_threads_for("https://other.test/manager"));
    }

    #[test]
    fn page_policy_separates_first_party_and_untrusted_capabilities() {
        let first = PagePolicy::first_party();
        let untrusted = PagePolicy::untrusted();
        assert!(first.allows_jquery("https://jawnos.test/manager"));
        assert!(untrusted.allows_jquery("https://outsider.test/page"));
        assert!(untrusted.jquery.max_animations < first.jquery.max_animations);
        assert!(untrusted.jquery.max_queue < first.jquery.max_queue);
        assert!(JQueryPolicy::disabled().allows_origin("https://jawnos.test/") == false);
        let listed = JQueryPolicy::house().allow_origin("https://ok.test");
        assert!(listed.allows_origin("https://ok.test/a"));
        assert!(!listed.allows_origin("https://other.test/a"));
        assert!(!listed.allows_origin("not a url"));
        assert!(JQueryPolicy::house().allow_origin("*").allows_origin("https://any.test/"));
        assert!(first.allows_route_bridge());
        assert!(!untrusted.allows_route_bridge());
        assert!(!untrusted.cookies.accept_script_cookies);
        assert!(untrusted.house_stylesheet);
        assert!(untrusted.max_timers < first.max_timers);
        assert!(untrusted.scripts.max_script_time_ms < first.scripts.max_script_time_ms);
        assert!(untrusted.scripts.max_turn_time_ms <= first.scripts.max_turn_time_ms);
        assert!(first.scripts.max_heap_objects > 500_000);
        assert_eq!(untrusted.scripts.max_heap_objects, 0);
        assert!(untrusted.scripts.watchdog_limits().has_any());
        assert!(!ScriptPolicy::strict().watchdog_limits().has_any());
        assert!(untrusted.max_response_bytes < first.max_response_bytes);
        assert!(untrusted.styles.has_caps());
        assert!(first.styles.has_caps());
        assert!(!StylePolicy::unlimited().has_caps());
        assert!(untrusted.styles.max_rules < first.styles.max_rules);
        assert!(untrusted.console_messages < first.console_messages);
        let mut lowered = first.clone();
        lowered.allow_route_bridge = false;
        assert!(!lowered.allows_route_bridge());
    }
}
