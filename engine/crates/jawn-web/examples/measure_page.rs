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

fn main() -> Result<(), Box<dyn std::error::Error>> {
    let mut runtime_name = if cfg!(feature = "jawnjs") {
        String::from("jawnjs")
    } else {
        String::from("none")
    };
    let mut frames: u64 = 30;
    let mut width: i32 = 480;
    let mut height: i32 = 160;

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
            "-h" | "--help" => {
                println!(
                    "usage: measure_page [--runtime NAME] [--frames N] [--width N] [--height N]"
                );
                return Ok(());
            }
            other => return Err(format!("unknown option: {other}").into()),
        }
    }

    let mut page = Page::parse(PAGE);
    let policy = PagePolicy::first_party();
    if runtime_name != "none" {
        let mut runtime = jawn_web::select_runtime(Some(&runtime_name))?;
        let report = page.run_page(
            "https://box.jawnos.test/manager/clock",
            &mut *runtime,
            &policy,
            100_000,
        )?;
        eprintln!(
            "measure_page: backend {} ran {} script(s), {} failure(s)",
            runtime.name(),
            report.executed,
            report.failures.len()
        );
        // Record the actual backend in the measurement line.
        std::env::set_var("JAWN_WEB_BACKEND", runtime.name());
    } else {
        page.apply_policy(&policy);
        std::env::set_var("JAWN_WEB_BACKEND", "none");
    }

    let measurement = measure_page(&page, width, height, frames);
    println!("{}", measurement.to_json());
    Ok(())
}
