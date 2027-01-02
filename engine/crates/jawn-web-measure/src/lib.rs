//! Android preload runner for the `jawn-web` per-machine measurements
//! (A4.5/A4.8.5, job slice 00000078).
//!
//! Android blocks executing binaries from app data and the phone has no
//! cargo, so `scripts/jawn_web_measure.pl --peer phone` cross-builds this
//! crate as a stripped aarch64-linux-android shared library, copies it to the
//! peer and runs it with `LD_PRELOAD`. The library's `.init_array` constructor
//! runs only when `JAWN_MEASURE_PRELOAD=1` is set, prints the same one-line
//! JSON record as `examples/measure_page.rs` / `examples/measure_jquery.rs`,
//! and exits the process before the shell runs.
//!
//! Environment:
//!   JAWN_MEASURE_PRELOAD=1        enable the constructor
//!   JAWN_MEASURE_MODE             base | threads | native | external | gated | ime | a11y
//!   JAWN_WEB_MACHINE              machine label (default "android")
//!   JAWN_RUNTIME                  jawnjs (default)
//!   JAWN_MEASURE_FRAMES           frames (default 30)
//!   JAWN_MEASURE_WIDTH/HEIGHT     frame size (default 480x160)

use std::io::Write;

use jawn_web::{measure_page, select_runtime, JQueryPolicy, JsValue, Page, PagePolicy};
use jawn_web_android::{dump_text, AndroidImeEvent, AndroidPageHost};

const URL: &str = "https://box.jawnos.test/manager/clock";
const THREADS_URL: &str = "https://box.jawnos.test/manager/office";

const JQUERY_SCRIPT: &str = r#"
<script>
  var out = [];
  var items = $('#list .item');
  out.push(items.length);
  items.first().attr('data-measured', 'yes').addClass('on');
  out.push(items.first().text());
  out.push(items.is('.item'));
  var clicked = 0;
  $('#list').on('click', '.item', function () { clicked++; });
  document.querySelector('.item').dispatchEvent(new Event('click', { bubbles: true }));
  out.push(clicked);
  globalThis.__jquery_measured = out.join(',');
</script>
"#;

const BASE_PAGE: &str = r#"<html><head><style>
body { font-size: 14px; }
.box { padding: 8px; border: 1px solid #333; }
</style></head><body>
<div class="box" id="box"><p>JawnOS A4.5 measurement page</p><span>idle</span></div>
<script>
  var box = document.getElementById('box');
  box.setAttribute('data-measured', 'yes');
  globalThis.__measured = box.textContent.length;
</script>
</body></html>"#;

// A first-party page that spawns two callbacks off the page turn (A4.9.5).
const THREADS_PAGE: &str = r#"<html><head><style>
body { font-size: 14px; }
.box { padding: 8px; border: 1px solid #333; }
</style></head><body>
<div class="box" id="box"><p>JawnOS A4.9.5 threads measurement page</p><span>threads</span></div>
<script>
  var box = document.getElementById('box');
  box.setAttribute('data-measured', 'yes');
  globalThis.__threads = { done: 0, values: [] };
  globalThis.__threadsSum = function (tag, n) {
    var sum = 0;
    for (var i = 0; i < n; i++) { sum += i; }
    return tag + ':' + sum;
  };
  globalThis.__threadsParse = function (tag, n) {
    var model = { blocks: [] };
    for (var i = 0; i < n; i++) { model.blocks.push('p' + i); }
    return tag + ':' + model.blocks.length;
  };
  globalThis.__th1 = jawnos.spawn(__threadsSum, 'a', 20000);
  globalThis.__th2 = jawnos.spawn(__threadsParse, 'office', 20000);
  __th1.join().then(function (v) { __threads.values.push(v); __threads.done += 1; });
  __th2.join().then(function (v) { __threads.values.push(v); __threads.done += 1; });
</script>
</body></html>"#;

fn escape(text: &str) -> String {
    let mut out = String::with_capacity(text.len());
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
    out
}

fn pss_kb() -> u64 {
    let Ok(text) = std::fs::read_to_string("/proc/self/smaps_rollup") else {
        return 0;
    };
    for line in text.lines() {
        if let Some(rest) = line.strip_prefix("Pss:") {
            let number: String = rest
                .trim()
                .chars()
                .take_while(|c| c.is_ascii_digit())
                .collect();
            return number.parse().unwrap_or(0);
        }
    }
    0
}

fn machine_label() -> String {
    std::env::var("JAWN_WEB_MACHINE")
        .ok()
        .filter(|v| !v.is_empty())
        .unwrap_or_else(|| "android".to_string())
}

fn process_cpu_ms() -> f64 {
    let Ok(text) = std::fs::read_to_string("/proc/self/stat") else {
        return 0.0;
    };
    let Some(close) = text.rfind(')') else {
        return 0.0;
    };
    let rest: Vec<&str> = text[close + 1..].split_whitespace().collect();
    let utime: u64 = rest.get(11).and_then(|v| v.parse().ok()).unwrap_or(0);
    let stime: u64 = rest.get(12).and_then(|v| v.parse().ok()).unwrap_or(0);
    ((utime + stime) as f64) * 10.0
}

fn env_u64(name: &str, default: u64) -> u64 {
    std::env::var(name)
        .ok()
        .and_then(|v| v.parse().ok())
        .unwrap_or(default)
}

fn jquery_html(mode: &str) -> String {
    let mut html = String::from(
        r#"<html><body><div id="list"><p class="item">one</p><p class="item">two</p><p class="item">three</p></div>"#,
    );
    if mode == "external" {
        if let Ok(source) = std::fs::read_to_string("public/js/jquery.js") {
            html.push_str("<script>");
            html.push_str(&source.replace("</script", "<\\/script"));
            html.push_str("</script>");
        }
    }
    html.push_str(JQUERY_SCRIPT);
    html.push_str("</body></html>");
    html
}

fn measure_threads(runtime_name: &str, frames: u64, width: i32, height: i32) -> String {
    let machine = machine_label();
    let mut page = Page::parse(THREADS_PAGE);
    let policy = PagePolicy::first_party();
    let mut runtime = match select_runtime(Some(runtime_name)) {
        Ok(runtime) => runtime,
        Err(error) => return error_json(&machine, "threads", &error.to_string()),
    };
    let started = std::time::Instant::now();
    let report = match page.run_page(THREADS_URL, &mut *runtime, &policy, 100_000) {
        Ok(report) => report,
        Err(error) => return error_json(&machine, "threads", &error.to_string()),
    };
    let backend = runtime.name().to_string();
    let deadline = started + std::time::Duration::from_secs(10);
    let mut threads_done = 0.0f64;
    let mut threads_ok = false;
    loop {
        if let Err(error) = runtime.drain_jobs() {
            return error_json(&machine, "threads", &error.to_string());
        }
        if let Ok(JsValue::Number(done)) = runtime.eval("__threads.done") {
            threads_done = done;
        }
        if threads_done >= 2.0 {
            threads_ok = matches!(
                runtime.eval(
                    "__threads.values.indexOf('a:199990000') !== -1 && __threads.values.indexOf('office:20000') !== -1"
                ),
                Ok(JsValue::Bool(true))
            );
            break;
        }
        if std::time::Instant::now() >= deadline {
            break;
        }
        std::thread::sleep(std::time::Duration::from_millis(5));
    }
    let threads_wait_ms = started.elapsed().as_secs_f64() * 1000.0;
    let idle = page.next_wakeup_ms();
    let anim = page.has_animation_frames();
    let sample = report
        .failures
        .first()
        .map(|failure| failure.summary())
        .unwrap_or_default();
    let measurement = measure_page(&page, width, height, frames);
    let idle_before = process_cpu_ms();
    std::thread::sleep(std::time::Duration::from_millis(100));
    let idle_cpu_ms = (process_cpu_ms() - idle_before).max(0.0);
    let fps = if measurement.active_ms > 0.0 {
        measurement.frames as f64 * 1000.0 / measurement.active_ms
    } else {
        0.0
    };
    format!(
        "{{\"machine\":\"{}\",\"mode\":\"threads\",\"runtime\":\"{}\",\"backend\":\"{}\",\"startup_ms\":{:.3},\"frame_ms\":{:.3},\"active_ms\":{:.3},\"fps\":{:.3},\"frames\":{},\"cpu_ms\":{:.3},\"idle_cpu_ms\":{:.3},\"rss_kb\":{},\"pss_kb\":{},\"idle_wakeup_ms\":{},\"animation_frames\":{},\"scripts_run\":{},\"script_failures\":{},\"failure_sample\":\"{}\",\"threads_done\":{:.0},\"threads_ok\":{},\"threads_wait_ms\":{:.3},\"runner\":\"android-preload\"}}",
        escape(&machine),
        escape(runtime_name),
        escape(&backend),
        measurement.startup_ms,
        measurement.frame_ms,
        measurement.active_ms,
        fps,
        measurement.frames,
        measurement.cpu_ms,
        idle_cpu_ms,
        measurement.rss_kb,
        pss_kb(),
        idle.map(|v| v.to_string()).unwrap_or_else(|| "null".to_string()),
        anim,
        report.executed,
        report.failures.len(),
        escape(&sample),
        threads_done,
        threads_ok,
        threads_wait_ms,
    )
}

fn measure_base(runtime_name: &str, frames: u64, width: i32, height: i32) -> String {
    let machine = machine_label();
    let mut page = Page::parse(BASE_PAGE);
    let policy = PagePolicy::first_party();
    let mut executed = 0usize;
    let mut failure_count = 0usize;
    let mut sample = String::new();
    let mut backend = "none".to_string();
    if runtime_name == "none" {
        page.apply_policy(&policy);
    } else {
        let mut runtime = match select_runtime(Some(runtime_name)) {
            Ok(runtime) => runtime,
            Err(error) => return error_json(&machine, "base", &error.to_string()),
        };
        let report = match page.run_page(URL, &mut *runtime, &policy, 100_000) {
            Ok(report) => report,
            Err(error) => return error_json(&machine, "base", &error.to_string()),
        };
        executed = report.executed;
        failure_count = report.failures.len();
        sample = report
            .failures
            .first()
            .map(|failure| failure.summary())
            .unwrap_or_default();
        backend = runtime.name().to_string();
    }
    let idle = page.next_wakeup_ms();
    let anim = page.has_animation_frames();
    let measurement = measure_page(&page, width, height, frames);
    let idle_before = process_cpu_ms();
    std::thread::sleep(std::time::Duration::from_millis(100));
    let idle_cpu_ms = (process_cpu_ms() - idle_before).max(0.0);
    let fps = if measurement.active_ms > 0.0 {
        measurement.frames as f64 * 1000.0 / measurement.active_ms
    } else {
        0.0
    };
    format!(
        "{{\"machine\":\"{}\",\"mode\":\"base\",\"runtime\":\"{}\",\"backend\":\"{}\",\"startup_ms\":{:.3},\"frame_ms\":{:.3},\"active_ms\":{:.3},\"fps\":{:.3},\"frames\":{},\"cpu_ms\":{:.3},\"idle_cpu_ms\":{:.3},\"rss_kb\":{},\"pss_kb\":{},\"idle_wakeup_ms\":{},\"animation_frames\":{},\"jquery_enabled\":{},\"scripts_run\":{},\"script_failures\":{},\"failure_sample\":\"{}\",\"runner\":\"android-preload\"}}",
        escape(&machine),
        escape(runtime_name),
        escape(&backend),
        measurement.startup_ms,
        measurement.frame_ms,
        measurement.active_ms,
        fps,
        measurement.frames,
        measurement.cpu_ms,
        idle_cpu_ms,
        measurement.rss_kb,
        pss_kb(),
        idle.map(|v| v.to_string()).unwrap_or_else(|| "null".to_string()),
        anim,
        page.jquery_enabled(URL),
        executed,
        failure_count,
        escape(&sample),
    )
}

fn measure_jquery(mode: &str, runtime_name: &str, frames: u64, width: i32, height: i32) -> String {
    let machine = machine_label();
    let mut page = Page::parse(&jquery_html(mode));
    let mut policy = PagePolicy::first_party();
    policy.jquery = if mode == "native" {
        JQueryPolicy::house()
    } else {
        JQueryPolicy::disabled()
    };
    let mut runtime = match select_runtime(Some(runtime_name)) {
        Ok(runtime) => runtime,
        Err(error) => return error_json(&machine, mode, &error.to_string()),
    };
    let report = match page.run_page(URL, &mut *runtime, &policy, 100_000) {
        Ok(report) => report,
        Err(error) => return error_json(&machine, mode, &error.to_string()),
    };
    let idle = page.next_wakeup_ms();
    let anim = page.has_animation_frames();
    let enabled = page.jquery_enabled(URL);
    let capabilities = page.jquery_capability_report(URL);
    let sample = report
        .failures
        .first()
        .map(|failure| failure.summary())
        .unwrap_or_default();
    let measurement = measure_page(&page, width, height, frames);
    format!(
        "{{\"machine\":\"{}\",\"mode\":\"{}\",\"runtime\":\"{}\",\"backend\":\"{}\",\"startup_ms\":{:.3},\"frame_ms\":{:.3},\"active_ms\":{:.3},\"frames\":{},\"cpu_ms\":{:.3},\"rss_kb\":{},\"pss_kb\":{},\"idle_wakeup_ms\":{},\"animation_frames\":{},\"jquery_enabled\":{},\"scripts_run\":{},\"script_failures\":{},\"failure_sample\":\"{}\",\"capabilities\":\"{}\",\"runner\":\"android-preload\"}}",
        escape(&machine),
        escape(mode),
        escape(runtime_name),
        escape(&measurement.backend),
        measurement.startup_ms,
        measurement.frame_ms,
        measurement.active_ms,
        measurement.frames,
        measurement.cpu_ms,
        measurement.rss_kb,
        pss_kb(),
        idle.map(|v| v.to_string()).unwrap_or_else(|| "null".to_string()),
        anim,
        enabled,
        report.executed,
        report.failures.len(),
        escape(&sample),
        escape(&capabilities),
    )
}

const IME_PAGE: &str = r#"<form id="f"><input id="q" value=""><button type="submit" id="go">Go</button></form>
<script>
globalThis.__ime = { start: 0, update: 0, end: 0, input: 0, types: [] };
var q = document.getElementById('q');
q.addEventListener('compositionstart', function () { __ime.start += 1; });
q.addEventListener('compositionupdate', function () { __ime.update += 1; });
q.addEventListener('compositionend', function () { __ime.end += 1; });
q.addEventListener('input', function (e) { __ime.input += 1; __ime.types.push((e && e.inputType) || ''); });
</script>"#;

fn measure_ime(runtime_name: &str) -> String {
    let machine = machine_label();
    let mut host = match AndroidPageHost::new(IME_PAGE, "https://jawnos.test", 320, 160, true) {
        Ok(host) => host,
        Err(error) => return error_json(&machine, "ime", &error),
    };
    let input = match host.page().dom.get_element_by_id("q") {
        Some(id) => id,
        None => return error_json(&machine, "ime", "missing input"),
    };
    if !host.page_mut().dom.focus(input) {
        return error_json(&machine, "ime", "input not focusable");
    }
    let begin = host.ime(AndroidImeEvent::BeginComposing);
    let update = host.ime(AndroidImeEvent::UpdateComposing("ka".to_string()));
    let preedit = host.page().dom.composition_text(input).unwrap_or_default();
    let commit = host.ime(AndroidImeEvent::Commit("か".to_string()));
    let value = host.page().dom.value(input).unwrap_or_default();
    let after = host.page().dom.composition_text(input).unwrap_or_default();
    let events = host
        .runtime_mut()
        .eval("__ime.start + ',' + __ime.update + ',' + __ime.end + ',' + __ime.input + ',' + __ime.types.join('|')")
        .ok()
        .and_then(|value| value.as_str().map(|text| text.to_string()))
        .unwrap_or_default();
    let js_events_ok = events.starts_with("1,1,1,1,");
    let ok = begin.editable
        && begin.composing
        && update.handled
        && preedit == "ka"
        && commit.changed
        && value == "か"
        && !commit.composing
        && after.is_empty()
        && js_events_ok;
    format!(
        "{{\"machine\":\"{}\",\"mode\":\"ime\",\"runtime\":\"{}\",\"runner\":\"android-preload\",\"ok\":{},\"begin_editable\":{},\"begin_composing\":{},\"preedit\":\"{}\",\"commit_changed\":{},\"value\":\"{}\",\"composing_after_commit\":{},\"events\":\"{}\"}}",
        escape(&machine),
        escape(runtime_name),
        ok,
        begin.editable,
        begin.composing,
        escape(&preedit),
        commit.changed,
        escape(&value),
        commit.composing,
        escape(&events),
    )
}

const A11Y_PAGE: &str = r#"<html><head><style>
#list { height: 20px; width: 160px; overflow-y: auto; }
#list div { height: 16px; }
</style></head><body>
<h1>Accessibility bridge</h1>
<button id="go" aria-expanded="false">Go</button>
<input id="q" type="text" placeholder="Find">
<input id="cb" type="checkbox" checked>
<div id="list"><div>One</div><div>Two</div><div>Three</div></div>
<button id="off" disabled>Off</button>
<script>
globalThis.__a11y = { clicks: 0, input: 0 };
var go = document.getElementById('go');
go.addEventListener('click', function () { __a11y.clicks += 1; go.setAttribute('aria-expanded', 'true'); });
var q = document.getElementById('q');
q.addEventListener('input', function () { __a11y.input += 1; });
</script>
</body></html>"#;

// A9.2: dump the accessibility tree the way uiautomator sees it and drive the
// TalkBack actions (Focus/SetText/Click/ScrollForward/ClearFocus) through the
// Android bridge, so the same record can be printed on the host and on the
// phone (LD_PRELOAD runner).
fn measure_a11y(runtime_name: &str) -> String {
    let machine = machine_label();
    let mut host = match AndroidPageHost::new(A11Y_PAGE, "https://jawnos.test", 320, 200, true) {
        Ok(host) => host,
        Err(error) => return error_json(&machine, "a11y", &error),
    };
    let snapshot = host.accessibility_snapshot();
    let dump = dump_text(&snapshot);
    let button = snapshot.iter().find(|node| node.name == "Go").cloned();
    let input = snapshot.iter().find(|node| node.editable).cloned();
    let scrollable = snapshot.iter().find(|node| node.scrollable).cloned();
    let (Some(button), Some(input), Some(scrollable)) = (button, input, scrollable) else {
        return error_json(
            &machine,
            "a11y",
            "missing the Go button, an editable input or a scrollable list",
        );
    };
    let focus = host.accessibility_action(input.id, 1, None, None);
    let set_text = host.accessibility_action(input.id, 32, Some("typed"), None);
    let click = host.accessibility_action(button.id, 16, None, None);
    let scroll = host.accessibility_action(scrollable.id, 4096, None, None);
    let clear = host.accessibility_action(input.id, 2, None, None);
    let after = host.accessibility_snapshot();
    let expanded = after
        .iter()
        .find(|node| node.id == button.id)
        .and_then(|node| node.expanded)
        == Some(true);
    let js = host
        .runtime_mut()
        .eval("__a11y.clicks + ',' + __a11y.input")
        .ok()
        .and_then(|value| value.as_str().map(|text| text.to_string()))
        .unwrap_or_default();
    let focus_ok = focus.as_ref().map(|outcome| outcome.handled).unwrap_or(false);
    let set_value = set_text
        .as_ref()
        .ok()
        .and_then(|outcome| outcome.value.clone())
        .unwrap_or_default();
    let set_ok = set_value == "typed";
    let click_ok = click.as_ref().map(|outcome| outcome.handled).unwrap_or(false);
    let scroll_offset = scroll.as_ref().ok().and_then(|outcome| outcome.scroll);
    let clear_ok = clear.as_ref().map(|outcome| outcome.handled).unwrap_or(false);
    let ok = focus_ok
        && set_ok
        && click_ok
        && scroll_offset.is_some()
        && clear_ok
        && expanded
        && js == "1,1";
    format!(
        "{{\"machine\":\"{}\",\"mode\":\"a11y\",\"runtime\":\"{}\",\"runner\":\"android-preload\",\"ok\":{},\"nodes\":{},\"focusable\":{},\"clickable\":{},\"editable\":{},\"scrollable\":{},\"focus_handled\":{},\"set_text\":\"{}\",\"click_handled\":{},\"scroll_handled\":{},\"scroll_top\":{},\"expanded_true\":{},\"js\":\"{}\",\"dump\":\"{}\"}}",
        escape(&machine),
        escape(runtime_name),
        ok,
        snapshot.len(),
        snapshot.iter().filter(|node| node.focusable).count(),
        snapshot.iter().filter(|node| node.clickable).count(),
        snapshot.iter().filter(|node| node.editable).count(),
        snapshot.iter().filter(|node| node.scrollable).count(),
        focus_ok,
        escape(&set_value),
        click_ok,
        scroll_offset.is_some(),
        scroll_offset.map(|(_, top)| top).unwrap_or(0),
        expanded,
        escape(&js),
        escape(&dump),
    )
}

fn error_json(machine: &str, mode: &str, error: &str) -> String {
    format!(
        "{{\"machine\":\"{}\",\"mode\":\"{}\",\"error\":\"{}\",\"runner\":\"android-preload\"}}",
        escape(machine),
        escape(mode),
        escape(error)
    )
}

/// Run one measurement from the environment and print its JSON record.
pub fn run_from_env() {
    let mode = std::env::var("JAWN_MEASURE_MODE").unwrap_or_else(|_| "native".to_string());
    let runtime_name = std::env::var("JAWN_RUNTIME").unwrap_or_else(|_| "jawnjs".to_string());
    let frames = env_u64("JAWN_MEASURE_FRAMES", 30);
    let width = env_u64("JAWN_MEASURE_WIDTH", 480) as i32;
    let height = env_u64("JAWN_MEASURE_HEIGHT", 160) as i32;
    let line = if mode == "base" {
        measure_base(&runtime_name, frames, width, height)
    } else if mode == "ime" {
        measure_ime(&runtime_name)
    } else if mode == "a11y" {
        measure_a11y(&runtime_name)
    } else if mode == "threads" {
        measure_threads(&runtime_name, frames, width, height)
    } else {
        measure_jquery(&mode, &runtime_name, frames, width, height)
    };
    println!("{line}");
    let _ = std::io::stdout().flush();
}

extern "C" fn init() {
    let enabled = std::env::var("JAWN_MEASURE_PRELOAD")
        .map(|v| v == "1" || v.eq_ignore_ascii_case("true"))
        .unwrap_or(false);
    if !enabled {
        return;
    }
    run_from_env();
    let _ = std::io::stdout().flush();
    std::process::exit(0);
}

#[used]
#[link_section = ".init_array"]
static INIT: extern "C" fn() = init;

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn ime_probe_passes_on_the_host() {
        let line = measure_ime("jawnjs");
        assert!(line.contains("\"ok\":true"), "{line}");
        assert!(line.contains("\"value\":\"か\""), "{line}");
    }

    #[test]
    fn a11y_probe_passes_on_the_host() {
        let line = measure_a11y("jawnjs");
        assert!(line.contains("\"ok\":true"), "{line}");
        assert!(line.contains("\"mode\":\"a11y\""), "{line}");
        assert!(line.contains("android.widget.Button"), "{line}");
        assert!(line.contains("text=\\\"Accessibility bridge\\\""), "{line}");
    }

}
