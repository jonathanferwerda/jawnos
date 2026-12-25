//! A4.6/A4.7 house WebUI parse/run smoke harness (job 00000077).
//!
//! Pins the house-JavaScript compatibility assessment to the tree: the
//! representative manager boot, Clock and form helper scripts parse on `jawnjs`
//! and load under the `jawn-web` DOM/jQuery shims without a script failure. Any
//! failure here is a recorded slice, never a silent regression.

#![cfg(feature = "jawnjs")]

use std::fs;
use std::path::PathBuf;

use jawn_web::{host_page_policy, select_runtime, JsValue, Page};

fn house(rel: &str) -> String {
    let path = PathBuf::from(env!("CARGO_MANIFEST_DIR"))
        .join("../../..")
        .join(rel);
    fs::read_to_string(&path).unwrap_or_else(|error| panic!("read {}: {error}", path.display()))
}

const HOUSE_SCRIPTS: &[&str] = &[
    "public/js/manager/clock.js",
    "public/js/manager/clock/01_alarms_timers.js",
    "public/js/manager/clock/02_stopwatch_world_ring.js",
    "public/js/manager/manager.js",
    "public/js/manager/controllers.js",
    "public/js/manager/desk.js",
    "public/js/manager/windows.js",
    "public/js/manager/handlers.js",
    "public/js/manager/attributes.js",
    "public/js/manager/soft_keyboard.js",
    "public/js/manager/remote_input.js",
    "public/js/manager/taskbar/01_inputs.js",
    "public/js/manager/editor.js",
    "public/js/manager/notifications.js",
    "public/js/universal.js",
    "public/js/universal/01_inventory_time_readings.js",
    "public/js/universal/02_settings_ajax_hidden.js",
    "public/js/universal/03_unlock_requests_media_locks.js",
    "public/js/universal/05_theme_ink_icon_swap.js",
    "public/js/universal/06_biometric_unlock.js",
    "public/js/universal/07_hints_long_press_multiselect.js",
    "public/js/universal/08_device_shares_shadow_mode.js",
    "public/js/universal/09_webui_diag.js",
    "public/js/universal/10_webui_dom.js",
    "public/js/homepage.js",
    "public/js/device.js",
];

/// Runtime failures recorded as follow-up slices from job 00000239; each
/// entry names the script and the accompanying claim-board job.
const EXPECTED_SMOKE_FAILURES: &[(&str, &str)] = &[];

#[test]
fn representative_house_scripts_parse_on_jawnjs() {
    let mut failures = Vec::new();
    for rel in HOUSE_SCRIPTS {
        let source = house(rel);
        if let Err(error) = jawnjs::parse(&source) {
            failures.push(format!("{rel}: {}", error.message));
        }
    }
    assert!(failures.is_empty(), "house scripts that failed to parse: {failures:#?}");
}

#[test]
fn representative_house_scripts_load_under_the_jawn_web_shims() {
    let clock = format!(
        "{}\n{}\n{}",
        house("public/js/manager/clock.js"),
        house("public/js/manager/clock/01_alarms_timers.js"),
        house("public/js/manager/clock/02_stopwatch_world_ring.js")
    );
    let html = format!(
        "<html><body><div class=\"wind\" app=\"clock\"></div><script>{clock}</script>\
         <script>globalThis.__clock_smoke = typeof jawnosClockWind + ':' + typeof jawnosClockRefresh + ':' + typeof jawnosClockApplyState;</script>\
         </body></html>"
    );
    let mut page = Page::parse(&html);
    let mut runtime = select_runtime(Some("jawnjs")).expect("jawnjs backend");
    let policy = host_page_policy(true);
    let report = page
        .run_page("https://box.jawnos.test/manager/clock", &mut *runtime, &policy, 100_000)
        .expect("clock helpers load under the page shims");
    assert!(
        report.ok(),
        "clock helper script failures: {:?}",
        report.failures
    );
    assert_eq!(
        runtime.eval("globalThis.__clock_smoke").unwrap(),
        JsValue::String("function:function:function".to_string()),
        "the Clock helper surface is installed"
    );

    // The manager boot index loads under the same DOM/jQuery shims. Its
    // top-level registrations must not fail in the smoke turn; later runtime
    // gaps are recorded as slices in docs/engine-a-compatibility.md.
    let boot = house("public/js/manager/manager.js");
    let boot_html = format!(
        "<html><body><div class=\"wind\" app=\"clock\"></div><script>{boot}</script>\
         <script>globalThis.__boot_smoke = typeof nfc + ':' + typeof jawnosPanelPosSave;</script>\
         </body></html>"
    );
    let mut boot_page = Page::parse(&boot_html);
    let mut boot_runtime = select_runtime(Some("jawnjs")).expect("jawnjs backend");
    let boot_policy = host_page_policy(true);
    let boot_report = boot_page
        .run_page("https://box.jawnos.test/manager/clock", &mut *boot_runtime, &boot_policy, 100_000)
        .expect("manager boot index loads under the page shims");
    assert!(
        boot_report.ok(),
        "manager boot script failures: {:?}",
        boot_report.failures
    );
    assert_eq!(
        boot_runtime.eval("globalThis.__boot_smoke").unwrap(),
        JsValue::String("object:function".to_string()),
        "the boot index installed its global state"
    );
}

#[test]
fn representative_form_and_universal_pages_load_under_the_shims() {
    let mut unexpected = Vec::new();
    for rel in HOUSE_SCRIPTS {
        let source = house(rel);
        let html = format!(
            "<html><head></head><body><div class=\"wind\" app=\"clock\"></div><script>{source}</script></body></html>"
        );
        let mut page = Page::parse(&html);
        let mut runtime = select_runtime(Some("jawnjs")).expect("jawnjs backend");
        let policy = host_page_policy(true);
        let report = page
            .run_page("https://box.jawnos.test/manager/clock", &mut *runtime, &policy, 100_000)
            .expect("page shims install");
        if report.ok() {
            continue;
        }
        let expected = EXPECTED_SMOKE_FAILURES
            .iter()
            .find(|(script, _)| script == rel)
            .is_some();
        if !expected {
            unexpected.push(format!(
                "{rel}: {}",
                report
                    .failures
                    .iter()
                    .map(|failure| failure.summary())
                    .collect::<Vec<_>>()
                    .join("; ")
            ));
        }
    }
    assert!(
        unexpected.is_empty(),
        "unexplained house-page smoke failures (record slices or fix): {unexpected:#?}"
    );
}
