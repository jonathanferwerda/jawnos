//! JavaScript backend selection and capability reporting for `jawn-web`
//! (A4.7).
//!
//! The engine embeds the own `jawnjs` runtime behind the `JsRuntime` seam. This module
//! is the single place that maps a requested backend name to a constructed
//! runtime, reports what the host binary was compiled with, and degrades
//! honestly: an unavailable explicit backend returns a clean
//! [`JsError::unavailable`] instead of panicking, and the dependency-free
//! `none` ([`NullRuntime`]) always exists so an offline build still reports a
//! deliberate "no JavaScript backend" answer rather than a missing symbol.
//!
//! `v8` is a reserved name: it is not built, so requesting it degrades to
//! `none` with a reason (see `desktop/jawnos_desktop/engine.py`
//! `js_runtime_status` for the same rule on the Python seam).

use crate::runtime::{JsError, JsRuntime, NullRuntime};

/// Every JS backend name the seam knows, in reporting order. `v8` is reserved.
pub const RUNTIME_BACKENDS: &[&str] = &["jawnjs", "v8", "none"];

/// Backends actually compiled into this host. `none` is always present because
/// [`NullRuntime`] is dependency-free. Feature flags decide the rest.
pub fn available_runtime_names() -> Vec<&'static str> {
    let mut names = vec!["none"];
    if cfg!(feature = "jawnjs") {
        names.push("jawnjs");
    }
    names
}

/// The backend `auto` selects: the own `jawnjs` runtime when that feature is
/// on, else the unavailable null backend. This never constructs a runtime, so
/// it is safe for capability reporting.
pub fn auto_runtime_name() -> &'static str {
    if cfg!(feature = "jawnjs") {
        "jawnjs"
    } else {
        "none"
    }
}

/// Canonicalize a requested spelling. `None`/empty/`auto` means the build's
/// default; aliases cover the house and shell vocabulary.
pub fn normalize_runtime_name(name: &str) -> String {
    let n = name.trim().to_ascii_lowercase();
    match n.as_str() {
        "" | "default" | "auto" => "auto".to_string(),
        "null" | "off" | "disabled" => "none".to_string(),
        "jawn" | "own" | "js" | "jawnjs" => "jawnjs".to_string(),
        "v8" | "chromium" => "v8".to_string(),
        other => other.to_string(),
    }
}

/// Construct a runtime by canonical name. `None` or `"auto"` selects the
/// build default. An unavailable or unknown name is a clean error, never a
/// panic; the caller (host binary, `engine.py` seam, tests) reports the
/// degradation and may continue without script execution.
pub fn select_runtime(requested: Option<&str>) -> Result<Box<dyn JsRuntime>, JsError> {
    let name = match requested {
        Some(value) => normalize_runtime_name(value),
        None => "auto".to_string(),
    };
    match name.as_str() {
        "auto" => build_named(auto_runtime_name()),
        "none" => Ok(Box::new(NullRuntime)),
        "jawnjs" => {
            if cfg!(feature = "jawnjs") {
                build_named("jawnjs")
            } else {
                Err(JsError::unavailable(
                    "jawnjs backend not compiled; rebuild jawn-web with --features jawnjs, or select --runtime none",
                ))
            }
        }
        "v8" => Err(JsError::unavailable(
            "v8 backend is not built; use jawnjs or none",
        )),
        other => Err(JsError::new(format!(
            "unknown JS runtime {other:?}; expected one of jawnjs, v8, none, auto"
        ))),
    }
}

/// Actually allocate a named backend. Feature-gated arms are compiled only
/// when their crate/link dependencies are present; the `_` arm keeps an
/// off-feature build honest if a guarded caller ever asks for a missing name.
fn build_named(name: &str) -> Result<Box<dyn JsRuntime>, JsError> {
    match name {
        #[cfg(feature = "jawnjs")]
        "jawnjs" => Ok(Box::new(
            crate::jawnjs_backend::JawnJsRuntime::new()?,
        )),
        "none" => Ok(Box::new(NullRuntime)),
        _ => Err(JsError::unavailable(name)),
    }
}

/// Whether this host can admit a page's JS console host (A4.10.4).
///
/// The console host lives in the own `jawnjs` runtime, so it is reported
/// only on a build with the `jawnjs` feature.
pub fn console_capable() -> bool {
    cfg!(feature = "jawnjs")
}

/// The host capability record `jawn-web --capabilities-json` prints and
/// `desktop/jawnos_desktop/engine.py` `jawn_web_capabilities` parses. It names
/// the compiled backends and the auto default; it does not link or construct
/// a VM, so it works on an offline/default build.
pub fn runtime_capabilities_json() -> String {
    let backends = available_runtime_names();
    let auto = auto_runtime_name();
    let mut out = String::from("{\"jsBackends\":[");
    for (index, backend) in backends.iter().enumerate() {
        if index > 0 {
            out.push(',');
        }
        out.push('"');
        out.push_str(backend);
        out.push('"');
    }
    out.push_str("],\"auto\":\"");
    out.push_str(auto);
    if cfg!(feature = "jawnjs") {
        out.push_str("\",\"reserved\":[\"v8\"],\"capabilities\":[\"threads\"],\"console\":");
    } else {
        out.push_str("\",\"reserved\":[\"v8\"],\"capabilities\":[],\"console\":");
    }
    out.push_str(if console_capable() { "true" } else { "false" });
    out.push('}');
    out
}

/// The host viewer's trust choice for a loaded page. The standalone
/// `jawn-web` host defaults to arbitrary web content; a first-party Manager
/// page opts into the trusted storage/cookie/DOM/timer policy and may
/// additionally install the typed route bridge.
pub fn host_page_policy(first_party: bool) -> crate::PagePolicy {
    if first_party {
        crate::PagePolicy::first_party()
    } else {
        crate::PagePolicy::untrusted()
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn auto_and_available_report_the_compiled_features() {
        let names = available_runtime_names();
        assert!(names.contains(&"none"));
        // The default test build has jawnjs only when the feature is on; auto
        // must always name something selectable.
        let auto = auto_runtime_name();
        assert!(RUNTIME_BACKENDS.contains(&auto));
        assert!(names.contains(&auto) || auto == "jawnjs");
    }

    #[test]
    fn none_and_unknown_degrade_without_panicking() {
        assert_eq!(normalize_runtime_name(" v8 "), "v8");
        assert_eq!(normalize_runtime_name("jawn"), "jawnjs");
        assert_eq!(normalize_runtime_name(""), "auto");
        assert_eq!(normalize_runtime_name("off"), "none");

        let mut none = select_runtime(Some("none")).expect("none runtime constructs");
        assert_eq!(none.name(), "none");
        assert!(none.eval("1").is_err(), "NullRuntime reports unavailable");

        let v8 = select_runtime(Some("v8"))
            .err()
            .expect("v8 is a reserved, unavailable backend");
        assert!(v8.message.contains("v8"), "{}", v8.message);

        assert!(select_runtime(Some("not-a-runtime")).is_err());
    }

    #[test]
    fn capabilities_json_names_backends_and_auto() {
        let json = runtime_capabilities_json();
        assert!(json.contains("\"jsBackends\""));
        assert!(json.contains("\"auto\""));
        assert!(json.contains("\"none\""));
        assert!(json.contains("v8"));
        assert!(json.contains(&format!(
            "\"console\":{}",
            if console_capable() { "true" } else { "false" }
        )));
    }

    #[test]
    fn capabilities_json_reports_threads_only_on_a_jawnjs_build() {
        let json = runtime_capabilities_json();
        if cfg!(feature = "jawnjs") {
            assert!(json.contains("\"capabilities\":[\"threads\"]"), "{json}");
        } else {
            assert!(!json.contains("threads"), "{json}");
        }
    }

    #[test]
    fn host_policy_defaults_to_untrusted_and_opts_into_first_party() {
        let untrusted = host_page_policy(false);
        assert_eq!(untrusted.trust, crate::PageTrust::Untrusted);
        assert!(!untrusted.allow_route_bridge);
        assert!(untrusted.house_stylesheet);

        let trusted = host_page_policy(true);
        assert_eq!(trusted.trust, crate::PageTrust::FirstParty);
        assert!(trusted.allow_route_bridge);
        assert!(!trusted.house_stylesheet);
    }
}
