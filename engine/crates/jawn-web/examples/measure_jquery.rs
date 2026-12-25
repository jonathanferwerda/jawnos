//! A4.8.5 native vs external jQuery measurement page.
//!
//! Measures a jQuery-loaded page (selection, traversal, events, DOM write) on
//! the selected runtime in one of three modes:
//!
//!   native    the built-in `$`/`jQuery` surface under `JQueryPolicy::house()`
//!   external  the vendored jQuery 3.6.1 (`public/js/jquery.js`) inlined as a
//!             script, with the native surface disabled
//!   gated     native disabled and no external script (confirms `$` is gated)
//!
//! Prints one JSON line with the shared `Measurement` fields plus idle
//! timers/frames, PSS, the jQuery policy decision and script failures.
//!
//!   cargo run --offline -p jawn-web --features jawnjs --example measure_jquery -- \
//!       [--mode native|external|gated] [--runtime jawnjs] [--jquery-file PATH] \
//!       [--frames N] [--width N] [--height N]

use jawn_web::{measure_page, select_runtime, JQueryPolicy, JsValue, Page, PagePolicy};

const URL: &str = "https://box.jawnos.test/manager/clock";

fn machine_label() -> String {
    if let Ok(label) = std::env::var("JAWN_WEB_MACHINE") {
        if !label.is_empty() {
            return label;
        }
    }
    std::fs::read_to_string("/etc/hostname")
        .map(|name| name.trim().to_string())
        .ok()
        .filter(|name| !name.is_empty())
        .unwrap_or_else(|| "unknown".to_string())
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

const PAGE_SCRIPT: &str = r#"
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

fn page_html(mode: &str, jquery_file: &str) -> Result<String, Box<dyn std::error::Error>> {
    let mut html = String::from(r#"<html><body><div id="list"><p class="item">one</p><p class="item">two</p><p class="item">three</p></div>"#);
    if mode == "external" {
        let source = std::fs::read_to_string(jquery_file)
            .map_err(|e| format!("cannot read {jquery_file}: {e}"))?;
        let safe = source.replace("</script", "<\\/script");
        html.push_str("<script>");
        html.push_str(&safe);
        html.push_str("</script>");
    }
    html.push_str(PAGE_SCRIPT);
    html.push_str("</body></html>");
    Ok(html)
}

fn main() -> Result<(), Box<dyn std::error::Error>> {
    let mut mode = String::from("native");
    let mut runtime_name = if cfg!(feature = "jawnjs") {
        String::from("jawnjs")
    } else {
        String::from("none")
    };
    let mut jquery_file = String::from("public/js/jquery.js");
    let mut frames: u64 = 30;
    let mut width: i32 = 480;
    let mut height: i32 = 160;
    let mut args = std::env::args().skip(1);
    while let Some(arg) = args.next() {
        match arg.as_str() {
            "--mode" => mode = args.next().ok_or("--mode wants native|external|gated")?,
            "--runtime" => {
                runtime_name = args.next().ok_or("--runtime wants a name")?;
            }
            "--jquery-file" => {
                jquery_file = args.next().ok_or("--jquery-file wants a path")?;
            }
            "--frames" => {
                frames = args
                    .next()
                    .ok_or("--frames wants a number")?
                    .parse()
                    .unwrap_or(30);
            }
            "--width" => {
                width = args
                    .next()
                    .ok_or("--width wants a number")?
                    .parse()
                    .unwrap_or(480);
            }
            "--height" => {
                height = args
                    .next()
                    .ok_or("--height wants a number")?
                    .parse()
                    .unwrap_or(160);
            }
            "-h" | "--help" => {
                println!("usage: measure_jquery [--mode native|external|gated] [--runtime NAME] [--jquery-file PATH] [--frames N] [--width N] [--height N]");
                return Ok(());
            }
            other => return Err(format!("unknown option: {other}").into()),
        }
    }

    let html = page_html(&mode, &jquery_file)?;
    let mut page = Page::parse(&html);
    let mut policy = PagePolicy::first_party();
    policy.jquery = if mode == "native" {
        JQueryPolicy::house()
    } else {
        JQueryPolicy::disabled()
    };

    let mut runtime = select_runtime(Some(&runtime_name))?;
    let report = page.run_page(URL, &mut *runtime, &policy, 100_000)?;
    let jquery_enabled = page.jquery_enabled(URL);
    let capabilities = page.jquery_capability_report(URL);
    let idle_wakeup_ms = page.next_wakeup_ms();
    let animation_frames = page.has_animation_frames();
    let failure_sample = report
        .failures
        .first()
        .map(|failure| failure.summary())
        .unwrap_or_default();
    let measured = match runtime.eval("String(globalThis.__jquery_measured || '')") {
        Ok(JsValue::String(text)) => text,
        _ => String::new(),
    };

    let measurement = measure_page(&page, width, height, frames);
    let idle = match idle_wakeup_ms {
        Some(ms) => ms.to_string(),
        None => "null".to_string(),
    };
    println!(
        "{{\"machine\":\"{}\",\"mode\":\"{}\",\"runtime\":\"{}\",\"backend\":\"{}\",\"startup_ms\":{:.3},\"frame_ms\":{:.3},\"active_ms\":{:.3},\"frames\":{},\"cpu_ms\":{:.3},\"rss_kb\":{},\"pss_kb\":{},\"idle_wakeup_ms\":{},\"animation_frames\":{},\"jquery_enabled\":{},\"scripts_run\":{},\"script_failures\":{},\"failure_sample\":\"{}\",\"measured\":\"{}\",\"capabilities\":\"{}\"}}",
        escape(&measurement.machine),
        escape(&mode),
        escape(&runtime_name),
        escape(&measurement.backend),
        measurement.startup_ms,
        measurement.frame_ms,
        measurement.active_ms,
        measurement.frames,
        measurement.cpu_ms,
        measurement.rss_kb,
        pss_kb(),
        idle,
        animation_frames,
        jquery_enabled,
        report.executed,
        report.failures.len(),
        escape(&failure_sample),
        escape(&measured),
        escape(&capabilities),
    );
    Ok(())
}
