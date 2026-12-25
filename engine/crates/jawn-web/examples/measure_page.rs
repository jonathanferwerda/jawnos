//! A4.5 per-machine measurement: render a representative first-party page
//! (scripts on the selected backend when available) and print one JSON record
//! with startup/frame/active CPU time and RSS.
//!
//!   cargo run --offline -p jawn-web --example measure_page -- [--runtime NAME]
//!       [--frames N] [--width N] [--height N]
//!
//! The machine label comes from `JAWN_WEB_MACHINE` (else `/etc/hostname`), and
//! `JAWN_WEB_BACKEND` overrides the recorded backend name. Run the same
//! command on the box, laptop and phone (or through
//! `scripts/jawn_web_measure.pl --peer <machine>`) and bank the JSON lines
//! together.

use jawn_web::{measure_page, Page, PagePolicy};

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

const PAGE: &str = r#"<html><head><style>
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

// A first-party page that spawns two callbacks off the page turn (A4.9.5): the
// shared-heap sum and a synthetic Office-style parse, both over shared globals.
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

fn main() -> Result<(), Box<dyn std::error::Error>> {
    let mut runtime_name = if cfg!(feature = "jawnjs") {
        String::from("jawnjs")
    } else {
        String::from("none")
    };
    let mut frames: u64 = 30;
    let mut width: i32 = 480;
    let mut height: i32 = 160;
    let mut mode = String::from("base");

    let mut args = std::env::args().skip(1);
    while let Some(arg) = args.next() {
        match arg.as_str() {
            "--runtime" => {
                runtime_name = args.next().ok_or("--runtime wants a name")?;
            }
            "--frames" => {
                frames = args.next().ok_or("--frames wants a number")?.parse()?;
            }
            "--width" => {
                width = args.next().ok_or("--width wants a number")?.parse()?;
            }
            "--height" => {
                height = args.next().ok_or("--height wants a number")?.parse()?;
            }
            "--mode" => {
                mode = args.next().ok_or("--mode wants a name")?;
            }
            "-h" | "--help" => {
                println!(
                    "usage: measure_page [--runtime NAME] [--frames N] [--width N] [--height N] [--mode base|threads]"
                );
                return Ok(());
            }
            other => return Err(format!("unknown option: {other}").into()),
        }
    }

    let threads = mode == "threads";
    let mut page = Page::parse(if threads { THREADS_PAGE } else { PAGE });
    let policy = PagePolicy::first_party();
    let url = if threads {
        "https://box.jawnos.test/manager/office"
    } else {
        "https://box.jawnos.test/manager/clock"
    };
    let mut executed = 0usize;
    let mut failure_count = 0usize;
    let mut failure_sample = String::new();
    let mut threads_done = 0.0f64;
    let mut threads_ok = false;
    let mut threads_wait_ms = 0.0f64;
    if runtime_name != "none" {
        let mut runtime = jawn_web::select_runtime(Some(&runtime_name))?;
        let threads_started = std::time::Instant::now();
        let report = page.run_page(url, &mut *runtime, &policy, 100_000)?;
        executed = report.executed;
        failure_count = report.failures.len();
        failure_sample = report
            .failures
            .first()
            .map(|failure| failure.summary())
            .unwrap_or_default();
        if threads {
            let deadline = threads_started + std::time::Duration::from_secs(10);
            loop {
                runtime.drain_jobs()?;
                if let jawn_web::JsValue::Number(done) = runtime.eval("__threads.done")? {
                    threads_done = done;
                }
                if threads_done >= 2.0 {
                    threads_ok = matches!(
                        runtime.eval(
                            "__threads.values.indexOf('a:199990000') !== -1 && __threads.values.indexOf('office:20000') !== -1"
                        )?,
                        jawn_web::JsValue::Bool(true)
                    );
                    break;
                }
                if std::time::Instant::now() >= deadline {
                    break;
                }
                std::thread::sleep(std::time::Duration::from_millis(5));
            }
            threads_wait_ms = threads_started.elapsed().as_secs_f64() * 1000.0;
        }
        eprintln!(
            "measure_page: backend {} ran {} script(s), {} failure(s)",
            runtime.name(),
            report.executed,
            report.failures.len()
        );
        std::env::set_var("JAWN_WEB_BACKEND", runtime.name());
    } else {
        page.apply_policy(&policy);
        std::env::set_var("JAWN_WEB_BACKEND", "none");
    }

    let idle_wakeup_ms = page.next_wakeup_ms();
    let animation_frames = page.has_animation_frames();
    let measurement = measure_page(&page, width, height, frames);
    let idle_before = process_cpu_ms();
    std::thread::sleep(std::time::Duration::from_millis(100));
    let idle_after = process_cpu_ms();
    let idle_cpu_ms = (idle_after - idle_before).max(0.0);
    let fps = if measurement.active_ms > 0.0 {
        measurement.frames as f64 * 1000.0 / measurement.active_ms
    } else {
        0.0
    };
    let idle = match idle_wakeup_ms {
        Some(ms) => ms.to_string(),
        None => "null".to_string(),
    };
    let threads_fields = if threads {
        format!(
            ",\"threads_done\":{:.0},\"threads_ok\":{},\"threads_wait_ms\":{:.3}",
            threads_done, threads_ok, threads_wait_ms
        )
    } else {
        String::new()
    };
    println!(
        "{{\"machine\":\"{}\",\"mode\":\"{}\",\"runtime\":\"{}\",\"backend\":\"{}\",\"startup_ms\":{:.3},\"frame_ms\":{:.3},\"active_ms\":{:.3},\"fps\":{:.3},\"frames\":{},\"cpu_ms\":{:.3},\"idle_cpu_ms\":{:.3},\"rss_kb\":{},\"pss_kb\":{},\"idle_wakeup_ms\":{},\"animation_frames\":{},\"scripts_run\":{},\"script_failures\":{},\"failure_sample\":\"{}\"{}}}",
        escape(&measurement.machine),
        if threads { "threads" } else { "base" },
        escape(&runtime_name),
        escape(&measurement.backend),
        measurement.startup_ms,
        measurement.frame_ms,
        measurement.active_ms,
        fps,
        measurement.frames,
        measurement.cpu_ms,
        idle_cpu_ms,
        measurement.rss_kb,
        pss_kb(),
        idle,
        animation_frames,
        executed,
        failure_count,
        escape(&failure_sample),
        threads_fields,
    );
    Ok(())
}
