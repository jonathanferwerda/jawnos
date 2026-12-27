//! Real Manager page script tests for `jawnjs` (jobs 00000270 / 00000271).
//!
//! The vendored jQuery + jQuery UI pair is loaded through the own `jawnjs`
//! runtime and a live `Dom` (reproducing the laptop's real Manager page), and
//! the house parse budget is pinned against the real Manager bundle size
//! (~3.4 MB / ~1.01M tokens, measured on the laptop 2026-12-25).

#[cfg(feature = "jawnjs")]
mod jawnjs {
    use jawn_web::{select_runtime, JQueryPolicy, JsValue, Page, PagePolicy};

    fn run_html(html: &str, probes: &[&str]) -> (Vec<String>, usize, Vec<String>) {
        let mut page = Page::parse(html);
        let mut runtime = select_runtime(Some("jawnjs")).expect("jawnjs runtime");
        let mut policy = PagePolicy::first_party();
        policy.jquery = JQueryPolicy::disabled();
        let report = page
            .run_page("https://jawnos.test/manager", &mut *runtime, &policy, 100_000)
            .expect("page runs");
        let mut values = Vec::new();
        for probe in probes {
            let text = match runtime.eval(probe) {
                Ok(JsValue::String(text)) => text,
                Ok(value) => format!("{value:?}"),
                Err(error) => format!("error: {}", error.message),
            };
            values.push(text);
        }
        let failures = report
            .failures
            .iter()
            .map(|failure| format!("{} {} {}", failure.phase, failure.location(), failure.message))
            .collect();
        (values, report.executed, failures)
    }

    fn page_script(source: &str) -> String {
        source.replace("</script", "<\\/script")
    }

    #[test]
    fn jquery_ui_loads_under_jawnjs() {
        let jquery = page_script(include_str!("../../../../public/js/jquery.js"));
        let jquery_ui = page_script(include_str!("../../../../public/js/jquery-ui.js"));
        let html = format!(
            r#"<html><body><div id="box"></div><script>{jquery}</script><script>
try {{ {jquery_ui}
}} catch (e) {{ globalThis.__jq_ui_err = String((e && e.message) || e); }}
</script><script>
globalThis.__probe = [
  typeof Array.prototype.hasOwnProperty,
  typeof ({{}}).hasOwnProperty,
  typeof {{}}.hasOwnProperty,
  typeof navigator.userAgent,
  navigator.userAgent,
  (typeof jQuery.ui === 'object') ? String(jQuery.ui.version) : 'no-ui'
].join('|');
</script></body></html>"#
        );
        let (values, _executed, failures) =
            run_html(&html, &["String(globalThis.__jq_ui_err)", "globalThis.__probe"]);
        assert!(failures.is_empty(), "page script failures: {failures:?}");
        assert_eq!(values[0], "undefined", "jQuery UI threw: {}", values[0]);
        assert_eq!(
            values[1],
            "function|function|function|string|jawn-web/0.1|1.13.2",
            "Array.prototype inherits hasOwnProperty and navigator.userAgent is set"
        );
    }

    #[test]
    fn clearing_a_never_set_timer_is_a_noop() {
        // The Guide companion calls clearTimeout(null) for a timer it never
        // armed; browsers ignore it and the host must too (job 00000283).
        let html = r#"<html><body><script>
var err = 'none';
try {
  clearTimeout(null); clearTimeout(0); clearTimeout(undefined);
  clearInterval(NaN); cancelAnimationFrame(0); cancelAnimationFrame(null);
} catch (e) { err = String((e && e.message) || e); }
globalThis.__clear_probe = err;
</script></body></html>"#;
        let (values, _executed, failures) = run_html(html, &["globalThis.__clear_probe"]);
        assert!(failures.is_empty(), "page script failures: {failures:?}");
        assert_eq!(values[0], "none");
    }

    #[test]
    fn jquery_collection_double_wrap_and_prepend_work() {
        // jawnosShellHandleEnsure does el = $(el) on a collection the caller
        // passes as $(this) or $('<div ...>'); makeArray calls Object(e) to test
        // array-likeness, and a non-identity Object made $(collection) wrap the
        // jQuery object itself, so prepend threw "createDocumentFragment on a
        // non-object" (jobs 00000418/00000420, fixed in job 00000447).
        let jquery = page_script(include_str!("../../../../public/js/jquery.js"));
        let html = format!(
            r#"<html><body><div class="jawnos_bar" id="a"></div><script>{jquery}</script><script>
var res = [];
function t(name, fn) {{ try {{ fn(); res.push(name + ':ok'); }} catch (e) {{ res.push(name + ':' + String((e && e.message) || e)); }} }}
t('object_identity', function () {{ var o = {{a:1}}; if (Object(o) !== o) {{ throw new Error('Object is not identity'); }} }});
t('double_wrap', function () {{ var jq = $('.jawnos_bar'); var x = $(jq); if (x.length !== 1 || x[0] !== jq[0]) {{ throw new Error('wrapped ' + x.length + ' ' + (x[0] && x[0].tagName)); }} }});
t('ensure_double_prepend', function () {{ $('.jawnos_bar').each(function () {{ var el = $(this); el = $(el); el.prepend($('<span class="jawnos_bar_handle"></span>')); }}); }});
globalThis.__probe = res.join('|');
</script></body></html>"#
        );
        let (values, _executed, failures) = run_html(&html, &["globalThis.__probe"]);
        assert!(failures.is_empty(), "page script failures: {failures:?}");
        assert_eq!(values[0], "object_identity:ok|double_wrap:ok|ensure_double_prepend:ok");
    }

    #[test]
    fn jquery_callbacks_named_recursive_helper_works() {
        // S.Callbacks.add recurses through its named helper n(t); without the
        // self-binding n resolved to the Callbacks var n object and threw
        // "n is not a function" (job 00000458).
        let jquery = page_script(include_str!("../../../../public/js/jquery.js"));
        let html = format!(
            r#"<html><body><script>{jquery}</script><script>
var threw = 'none';
var ran = '';
try {{
  var cb = $.Callbacks('once memory');
  cb.add([[function () {{ ran = 'ran'; }}]]);
  cb.fire();
}} catch (e) {{ threw = String((e && e.message) || e); }}
globalThis.__probe = threw + '|' + ran;
</script></body></html>"#
        );
        let (values, _executed, failures) = run_html(&html, &["globalThis.__probe"]);
        assert!(failures.is_empty(), "page script failures: {failures:?}");
        assert_eq!(values[0], "none|ran");
    }

    #[test]
    fn house_parse_budget_covers_the_real_manager_bundle() {
        let house = jawnjs::ParseOptions::house();
        assert!(house.max_tokens >= 2_000_000, "house token cap {}", house.max_tokens);
        assert!(house.max_source_bytes >= 8_000_000);
        // The real Manager bundle is ~1.01M tokens; a 300k-token house script
        // (over the old 250k cap) must parse under the current budget.
        let script = "var x = 1;\n".repeat(60_000);
        assert!(
            jawnjs::parse_with_options(&script, &house).is_ok(),
            "a 300k-token house script must parse"
        );
    }
}
