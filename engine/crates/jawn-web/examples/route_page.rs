//! Run a real page with the typed route bridge installed on SpiderMonkey.
//!
//! Build/run:
//!   cargo run --offline -p jawn-web --features spidermonkey --example route_page
//!   cargo run --offline -p jawn-web --features spidermonkey --example route_page -- --page page.html
//!   cargo run --offline -p jawn-web --features spidermonkey --example route_page -- --resolve
//!
//! The page script calls `jawnos.route('clock.timers')` and renders the answer
//! into the page with the DOM/window bindings (`document.getElementById` and
//! `textContent`); the host prints the rendered `--print` expression after the
//! scripts run. `--resolve` uses `scripts/engine_route_bridge.pl --resolve`, so
//! the example can be smoke-tested without a live Manager DB; the default path
//! uses `SpiderMonkeyRuntime::with_default_route_bridge()`.

use std::env;

use jawn_web::{JsError, JsRuntime, JsValue, LineRouteTransport, Page, SpiderMonkeyRuntime};

const DEMO_PAGE: &str = r#"
<style>
  body { background: #101820; color: #f5f5f5; padding: 12px; }
  .card { background: #1b2735; padding: 12px; }
  .title { color: #58a6ff; font-size: 21px; }
  .muted { color: #9fb3c8; }
</style>
<body>
  <div class="card">
    <div class="title">Typed route bridge</div>
    <div id="answer" class="muted">pending</div>
  </div>
  <script>
    var answer = jawnos.route('clock.timers');
    var el = document.getElementById('answer');
    el.textContent = 'clock.timers ' + (answer.path || '/manager/clock/state')
      + ' alarms=' + (answer.alarms || []).length
      + ' timers=' + (answer.timers || []).length
      + ' now=' + (answer.now !== undefined);
    globalThis.rendered = el.textContent;
    globalThis.routeJson = JSON.stringify({
      route: 'clock.timers',
      path: answer.path || '',
      alarms: (answer.alarms || []).length,
      timers: (answer.timers || []).length,
      hasNow: answer.now !== undefined
    });
  </script>
</body>
"#;

struct Options {
    url: String,
    page: Option<String>,
    print: String,
    resolve: bool,
    help: bool,
}

fn parse_args() -> Result<Options, String> {
    let mut options = Options {
        url: "https://jawnos.local/manager".to_string(),
        page: None,
        print: "globalThis.rendered".to_string(),
        resolve: false,
        help: false,
    };
    let mut args = env::args().skip(1);
    while let Some(arg) = args.next() {
        match arg.as_str() {
            "--url" => options.url = args.next().ok_or("--url needs a URL")?,
            "--page" => options.page = Some(args.next().ok_or("--page needs a file path")?),
            "--print" => options.print = args.next().ok_or("--print needs an expression")?,
            "--resolve" => options.resolve = true,
            "--help" | "-h" => options.help = true,
            other => return Err(format!("unknown argument: {other}")),
        }
    }
    Ok(options)
}

fn usage() {
    println!("usage: route_page [--url URL] [--page FILE] [--print EXPR] [--resolve]");
}

fn build_runtime(resolve: bool) -> Result<SpiderMonkeyRuntime, JsError> {
    if !resolve {
        return SpiderMonkeyRuntime::with_default_route_bridge();
    }
    let root = env::var("JAWNOS_ROOT").unwrap_or_else(|_| ".".to_string());
    let script = format!("{root}/scripts/engine_route_bridge.pl");
    let transport = LineRouteTransport::spawn("perl", &[script.as_str(), "--resolve"])?;
    SpiderMonkeyRuntime::with_route_bridge(transport)
}

fn main() -> Result<(), Box<dyn std::error::Error>> {
    let options = match parse_args() {
        Ok(options) => options,
        Err(error) => {
            eprintln!("route_page: {error}");
            usage();
            std::process::exit(2);
        }
    };
    if options.help {
        usage();
        return Ok(());
    }
    let html = match &options.page {
        Some(path) => std::fs::read_to_string(path)?,
        None => DEMO_PAGE.to_string(),
    };
    let mut page = Page::parse(&html);
    let mut runtime = build_runtime(options.resolve)?;
    page.run_scripts_for_url_with_dom(&options.url, &mut runtime)?;
    let value = runtime.eval(&options.print)?;
    match value {
        JsValue::String(text) => println!("{text}"),
        JsValue::Number(number) => println!("{number}"),
        JsValue::Bool(flag) => println!("{flag}"),
        JsValue::Null | JsValue::Undefined => println!("null"),
        other => println!("{other:?}"),
    }
    Ok(())
}
