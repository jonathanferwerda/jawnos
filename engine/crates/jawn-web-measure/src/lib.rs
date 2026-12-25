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
//!   JAWN_MEASURE_MODE             base | native | external | gated
//!   JAWN_WEB_MACHINE              machine label (default "android")
//!   JAWN_RUNTIME                  jawnjs (default)
//!   JAWN_MEASURE_FRAMES           frames (default 30)
//!   JAWN_MEASURE_WIDTH/HEIGHT     frame size (default 480x160)

use std::io::Write;

use jawn_web::{measure_page, select_runtime, JQueryPolicy, Page, PagePolicy};

const URL: &str = "https://box.jawnos.test/manager/clock";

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
