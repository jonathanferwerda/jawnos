//! A4.7 real-page exit check: a first-party Manager page with trusted bindings
//! and an untrusted page with the default-deny policy, both run through the
//! `jawn-web` host pump on the `jawnjs` backend.
//!
//! Gated on the `jawnjs` Cargo feature (run with
//! `cargo test --features jawnjs -p jawn-web --test a47_real_page`). The
//! first-party page also records the A4.5 per-machine measurement shape
//! (`startup_ms`/`frame_ms`/`cpu_ms`/`rss_kb`) so a box/laptop/phone run has
//! one reproducible record.
#![cfg(feature = "jawnjs")]

use jawn_web::{
    host_page_policy, measure_page, select_runtime, JsError, JsValue, Page, PagePolicy, PageTrust,
    RouteCall, RouteTransport,
};

/// A deterministic route transport: answers every allowed call with its name.
struct EchoRoute;
impl RouteTransport for EchoRoute {
    fn call(&mut self, call: &RouteCall) -> Result<String, JsError> {
        Ok(format!("{{\"route\":\"{}\"}}", call.name()))
    }
}

/// A first-party Manager page: it mutates the DOM and uses the trusted route
/// bridge, and the page starts idle (no timers).
const FIRST_PARTY_PAGE: &str = r#"<html><head></head><body>
<div id="a">x</div>
<script>
  var el = document.getElementById('a');
  el.textContent = 'hello';
  globalThis.__text = document.getElementById('a').textContent;
  globalThis.__route = JSON.stringify(jawnos.route('box_office.requests'));
</script>
</body></html>"#;

/// An untrusted page: one script writes the DOM, a second tries the route
/// bridge that untrusted content is never granted.
const UNTRUSTED_PAGE: &str = r#"<html><head></head><body>
<div id="u">start</div>
<script>
  document.getElementById('u').textContent = 'changed';
  globalThis.__dom = document.getElementById('u').textContent;
</script>
<script>
  jawnos.route('box_office.requests');
</script>
</body></html>"#;

#[test]
fn first_party_page_has_trusted_bindings_and_measures() {
    let mut page = Page::parse(FIRST_PARTY_PAGE);
    let mut runtime = select_runtime(Some("jawnjs")).expect("jawnjs backend");
    let policy = host_page_policy(true);
    assert_eq!(policy.trust, PageTrust::FirstParty);
    assert!(policy.allows_route_bridge());

    page.install_route_bridge_with_policy(&mut *runtime, &policy, EchoRoute)
        .expect("a first-party page may install the typed route bridge");

    let report = page
        .run_page("https://box.jawnos.test/manager/clock", &mut *runtime, &policy, 100_000)
        .expect("first-party page runs");
    assert!(report.ok(), "script failures: {:?}", report.failures);
    assert_eq!(report.executed, 1);
    assert_eq!(report.skipped, 0);

    assert_eq!(
        runtime.eval("globalThis.__text").unwrap(),
        JsValue::String("hello".to_string()),
        "the DOM shim ran and wrote the element text"
    );
    let route = runtime.eval("globalThis.__route").unwrap();
    let JsValue::String(route) = route else {
        panic!("route result was not a string: {route:?}");
    };
    assert!(
        route.contains("box_office.requests"),
        "the trusted route bridge answered: {route}"
    );
    // No timers or animation frames were scheduled, so the page is idle.
    assert!(page.next_wakeup_ms().is_none(), "a static page schedules no wakeup");

    // A4.5 per-machine measurement record for the real page.
    let measurement = measure_page(&page, 480, 160, 5);
    assert_eq!(measurement.frames, 5);
    assert!(!measurement.machine.is_empty());
    assert!(measurement.startup_ms >= 0.0);
    assert!(measurement.frame_ms >= 0.0);
    assert!(measurement.rss_kb > 0, "RSS was sampled from /proc");
    let json = measurement.to_json();
    assert!(json.contains("\"frames\":5"), "{json}");
    assert!(json.contains("\"rss_kb\":"), "{json}");
    eprintln!("a47 real-page measurement: {json}");
}

#[test]
fn untrusted_page_default_denies_route_bridge_and_contains_failure() {
    let mut page = Page::parse(UNTRUSTED_PAGE);
    let mut runtime = select_runtime(Some("jawnjs")).expect("jawnjs backend");
    let policy = host_page_policy(false);
    assert_eq!(policy.trust, PageTrust::Untrusted);
    assert!(!policy.allows_route_bridge(), "untrusted content gets no route bridge");

    // The host boundary refuses the bridge for untrusted content before
    // anything is installed.
    let refused = page.install_route_bridge_with_policy(&mut *runtime, &policy, EchoRoute);
    assert!(refused.is_err(), "the route bridge install must be refused");
    let message = refused.unwrap_err().message;
    assert!(message.contains("untrusted"), "{message}");

    let report = page
        .run_page("https://outsider.test/page", &mut *runtime, &policy, 100_000)
        .expect("untrusted page still runs under the house policy");
    assert_untrusted_report(&report);
    assert_eq!(
        runtime.eval("globalThis.__dom").unwrap(),
        JsValue::String("changed".to_string()),
        "the DOM script ran before the refused route call"
    );
    // The failure is contained: the page still renders and schedules nothing.
    let frame = page.frame(80, 40);
    assert_eq!(frame.width(), 80);
    assert!(page.next_wakeup_ms().is_none());
    assert_eq!(page.crash_count(), 0, "a script failure is not a host crash");
}

#[track_caller]
fn assert_untrusted_report(report: &jawn_web::ScriptReport) {
    assert_eq!(report.executed, 1, "only the DOM script executed");
    assert_eq!(
        report.failures.len(),
        1,
        "the refused route call is reported: {:?}",
        report.failures
    );
    let message = report.failures[0].message.to_lowercase();
    assert!(
        message.contains("callable")
            || message.contains("route")
            || message.contains("jawnos")
            || message.contains("non-object"),
        "unexpected containment message: {}",
        report.failures[0].message
    );
}

#[test]
fn house_policy_and_untrusted_presets_differ_only_by_capability() {
    let trusted: PagePolicy = PagePolicy::first_party();
    let untrusted: PagePolicy = PagePolicy::untrusted();
    assert!(trusted.allows_route_bridge());
    assert!(!untrusted.allows_route_bridge());
    assert!(trusted.max_response_bytes > untrusted.max_response_bytes);
    assert!(trusted.max_timers > untrusted.max_timers);
}

// ---------------------------------------------------------------------------
// A4.7 live host-loop exit: pending XHR/WebSocket wake the loop and drain.
// ---------------------------------------------------------------------------

use std::io::{Read, Write};
use std::net::{TcpListener, TcpStream};
use std::thread;
use std::time::Duration;

use jawn_web::TcpTransport;

fn read_headers(stream: &mut TcpStream) -> String {
    let mut buf = Vec::new();
    let mut chunk = [0u8; 1024];
    loop {
        match stream.read(&mut chunk) {
            Ok(0) | Err(_) => break,
            Ok(n) => {
                buf.extend_from_slice(&chunk[..n]);
                if buf.windows(4).any(|window| window == b"\r\n\r\n") {
                    break;
                }
            }
        }
    }
    String::from_utf8_lossy(&buf).to_string()
}

/// A loopback server that answers an HTTP bridge POST and a WebSocket
/// handshake + text frame on one origin, so the live host loop can be driven
/// over the real transports with no external network.
fn start_async_server() -> u16 {
    let listener = TcpListener::bind("127.0.0.1:0").expect("bind test server");
    let port = listener.local_addr().unwrap().port();
    thread::spawn(move || {
        for stream in listener.incoming() {
            let Ok(mut stream) = stream else { break };
            thread::spawn(move || {
                let _ = stream.set_read_timeout(Some(Duration::from_secs(2)));
                let request = read_headers(&mut stream);
                let lower = request.to_ascii_lowercase();
                if lower.contains("upgrade: websocket") {
                    let key = request
                        .lines()
                        .find_map(|line| {
                            let (name, value) = line.split_once(':')?;
                            name.trim()
                                .eq_ignore_ascii_case("sec-websocket-key")
                                .then(|| value.trim().to_string())
                        })
                        .unwrap_or_default();
                    let accept = jawn_web::accept_key(&key);
                    let reply = format!(
                        "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: {accept}\r\n\r\n"
                    );
                    let _ = stream.write_all(reply.as_bytes());
                    let _ = stream.flush();
                    // Let the client finish its handshake before the frame so
                    // the two do not coalesce in one read.
                    thread::sleep(Duration::from_millis(20));
                    let payload = b"hello-ws";
                    let mut frame = vec![0x81u8, payload.len() as u8];
                    frame.extend_from_slice(payload);
                    let _ = stream.write_all(&frame);
                    let _ = stream.flush();
                } else {
                    let body = b"bridge-ok";
                    let reply = format!(
                        "HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
                        body.len()
                    );
                    let _ = stream.write_all(reply.as_bytes());
                    let _ = stream.write_all(body);
                    let _ = stream.flush();
                }
            });
        }
    });
    port
}

/// Drive the host loop exactly as the Wayland/Android hosts do: sleep to
/// `next_wakeup_ms()` and pump one turn, until the page is idle.
fn drive_live_loop(
    page: &mut Page,
    runtime: &mut dyn jawn_web::JsRuntime,
    start_ms: u64,
) -> usize {
    let mut now = start_ms;
    let mut turns = 0usize;
    while let Some(wake) = page.next_wakeup_ms() {
        turns += 1;
        assert!(turns < 500, "live host loop did not settle after {turns} turns");
        let future = wake > now;
        now = if future { wake } else { now + 1 };
        if future {
            // Real time for the loopback server thread to deliver the frame.
            thread::sleep(Duration::from_millis(2));
        }
        page.pump_async_at(runtime, 4096, now).expect("pump turn");
    }
    turns
}

fn live_page(port: u16, extra: &str) -> String {
    format!(
        r#"<html><body><div id="out">boot</div><script>
  var xhr = new XMLHttpRequest();
  xhr.open('POST', '/__jawn_bridge/token', true);
  xhr.onreadystatechange = function () {{
    if (xhr.readyState === 4) {{ globalThis.__bridge_reply = String(xhr.responseText); }}
  }};
  xhr.send('{{"id":"1"}}');
  var ws = new WebSocket('ws://127.0.0.1:{port}/ws');
  ws.onopen = function () {{ globalThis.__ws_open = String(true); }};
  ws.onmessage = function (event) {{ globalThis.__ws_msg = String(event.data); }};
  document.getElementById('out').textContent = 'ready';
  {extra}
</script></body></html>"#
    )
}

fn eval_string(runtime: &mut dyn jawn_web::JsRuntime, expr: &str) -> String {
    match runtime.eval(expr) {
        Ok(JsValue::String(text)) => text,
        Ok(other) => format!("{other:?}"),
        Err(error) => format!("error: {}", error.message),
    }
}

#[test]
fn pending_xhr_and_websocket_wake_the_live_host_loop() {
    let port = start_async_server();
    let mut page = Page::parse(&live_page(port, ""));
    page.network
        .set_transport(Box::new(TcpTransport::default()));
    let mut runtime = select_runtime(Some("jawnjs")).expect("jawnjs backend");
    let policy = PagePolicy::first_party();
    let start = 1_000_000_000_000u64;
    let url = format!("http://127.0.0.1:{port}/manager");
    let report = page
        .run_page(&url, &mut *runtime, &policy, start)
        .expect("first-party page runs");
    assert!(report.ok(), "script failures: {:?}", report.failures);

    // The page scheduled no timer, only the async bridge XHR and live socket;
    // both must keep the host loop awake rather than blocking forever.
    assert!(page.has_pending_async(), "the bridge XHR and live socket are active");
    assert!(page.next_wakeup_ms().is_some(), "async I/O wakes the loop with no timer");

    let turns = drive_live_loop(&mut page, &mut *runtime, start);
    assert!(turns >= 1, "the loop pumped the async work");
    assert!(!page.has_pending_async(), "the bridge and socket drained");
    assert!(page.next_wakeup_ms().is_none(), "the page is idle once the socket closes");

    assert_eq!(
        eval_string(&mut *runtime, "String(globalThis.__bridge_reply)"),
        "bridge-ok",
        "the async XHR delivered its response"
    );
    assert_eq!(
        eval_string(&mut *runtime, "String(globalThis.__ws_msg)"),
        "hello-ws",
        "the live WebSocket delivered a message"
    );
    assert_eq!(eval_string(&mut *runtime, "String(globalThis.__ws_open)"), "true");
    assert_eq!(page.crash_count(), 0, "no pump panic was contained");
}

#[test]
fn real_manager_live_host_loop_boots_with_route_bridge_socket_and_timer() {
    let port = start_async_server();
    let script = "globalThis.__route = JSON.stringify(jawnos.route('box_office.requests'));
  setTimeout(function () { globalThis.__timer_fired = 'yes'; }, 25);";
    let mut page = Page::parse(&live_page(port, script));
    page.network
        .set_transport(Box::new(TcpTransport::default()));
    let mut runtime = select_runtime(Some("jawnjs")).expect("jawnjs backend");
    let policy = PagePolicy::first_party();
    page.install_route_bridge_with_policy(&mut *runtime, &policy, EchoRoute)
        .expect("first-party page installs the typed route bridge");
    let start = 1_000_000_000_000u64;
    let url = format!("http://127.0.0.1:{port}/manager");
    let report = page
        .run_page(&url, &mut *runtime, &policy, start)
        .expect("Manager-shaped page boots");
    assert!(report.ok(), "boot script failures: {:?}", report.failures);

    let turns = drive_live_loop(&mut page, &mut *runtime, start);
    assert!(turns >= 1, "the live host loop pumped the page");
    assert!(page.next_wakeup_ms().is_none(), "the Manager page settles idle");
    assert!(!page.has_pending_async(), "no async work is left open");

    let route = eval_string(&mut *runtime, "String(globalThis.__route)");
    assert!(route.contains("box_office.requests"), "route bridge answered: {route}");
    assert_eq!(
        eval_string(&mut *runtime, "String(globalThis.__bridge_reply)"),
        "bridge-ok",
        "the async house bridge answered"
    );
    assert_eq!(
        eval_string(&mut *runtime, "String(globalThis.__ws_msg)"),
        "hello-ws",
        "the live socket delivered a message"
    );
    assert_eq!(
        eval_string(&mut *runtime, "String(globalThis.__timer_fired)"),
        "yes",
        "the page timer fired inside the loop"
    );
    assert_eq!(page.crash_count(), 0, "no pump panic was contained");
}

#[test]
fn ready_exception_timer_throw_is_contained_and_does_not_starve_siblings() {
    // Job 00000294: the real Manager page logged two post-10s
    // `jawn-web: pump: TypeError: value is not a function` errors, traced to a
    // jQuery readyException re-throw timer and an XHR callback. A throwing
    // async callback must be labelled and contained per turn: it must not
    // abort the pump turn, drop sibling due timers, or count as a host crash.
    const PAGE: &str = r#"<html><body><div id="out">boot</div><script>
  // Mimic jQuery.readyException: a ready-handler TypeError is caught and
  // re-thrown on a timer so the initial synchronous script still reports zero
  // failures while the same error surfaces on a later pump turn.
  try {
    var notCallable = {};
    notCallable();
  } catch (readyError) {
    setTimeout(function () { throw readyError; }, 25);
  }
  // A sibling timer due in the same batch must still run after the throw.
  setTimeout(function () { globalThis.__sibling_fired = 'yes'; }, 25);
</script></body></html>"#;

    let mut page = Page::parse(PAGE);
    let mut runtime = select_runtime(Some("jawnjs")).expect("jawnjs backend");
    let policy = PagePolicy::first_party();
    let start = 1_000_000_000_000u64;
    let report = page
        .run_page(
            "https://box.jawnos.test/manager",
            &mut *runtime,
            &policy,
            start,
        )
        .expect("page runs");
    assert!(
        report.ok(),
        "the synchronous ready-handler error was caught: {:?}",
        report.failures
    );

    // Drive the host loop like `drive_live_loop`, but a contained callback
    // throw is returned as a labelled Err after the whole turn ran. Record it
    // and keep pumping until the timer queue settles.
    let mut now = start;
    let mut turns = 0usize;
    let mut pump_errors: Vec<String> = Vec::new();
    while let Some(wake) = page.next_wakeup_ms() {
        turns += 1;
        assert!(turns < 200, "timer loop did not settle after {turns} turns");
        let future = wake > now;
        now = if future { wake } else { now + 1 };
        if future {
            thread::sleep(Duration::from_millis(2));
        }
        if let Err(error) = page.pump_async_at(&mut *runtime, 4096, now) {
            pump_errors.push(error.message);
        }
    }

    let joined = pump_errors.join(" | ");
    assert!(
        joined.contains("notCallable is not a function"),
        "the readyException timer re-threw the original TypeError: {joined}"
    );
    assert!(
        joined.contains("[timer"),
        "the pump error is traced to its timer source: {joined}"
    );
    assert_eq!(
        eval_string(&mut *runtime, "String(globalThis.__sibling_fired)"),
        "yes",
        "a throwing timer must not drop sibling due callbacks"
    );
    assert_eq!(
        page.crash_count(),
        0,
        "a contained page callback throw is not a host panic/crash"
    );
}

#[test]
fn pump_profile_reports_timer_and_raf_phases_and_timer_interval() {
    const PAGE: &str = r#"<html><body><div id="p">x</div><script>
  globalThis.__ticks = 0;
  setInterval(function () { globalThis.__ticks += 1; }, 100);
  requestAnimationFrame(function () { globalThis.__raf = 1; });
</script></body></html>"#;
    let mut page = Page::parse(PAGE);
    let mut runtime = select_runtime(Some("jawnjs")).expect("jawnjs backend");
    let policy = PagePolicy::first_party();
    let start = 1_000_000_000_000u64;
    let url = "https://box.jawnos.test/manager/clock";
    let report = page
        .run_page(url, &mut *runtime, &policy, start)
        .expect("page runs");
    assert!(report.ok(), "script failures: {:?}", report.failures);

    // At start + 200 the 100ms interval and the paced animation frame are due.
    let (events, _assets, profile) = page
        .pump_page_timed(&mut *runtime, url, &policy.scripts, 1024, start + 200)
        .expect("pump turn");
    assert!(events >= 1, "timer/rAF events fired: {events}");
    assert!(profile.total_us > 0, "the turn was timed: {profile:?}");
    assert!(profile.timers_fired >= 1, "timer phase ran: {profile:?}");
    assert!(profile.raf_fired >= 1, "raf phase ran: {profile:?}");
    assert!(profile.dynamic_passes >= 1);
    // The timer shim's repeating interval is visible to the profile tooling.
    assert_eq!(
        page.timers.interval_ms(1),
        Some(100),
        "the repeating timer reports its interval"
    );
    assert_eq!(
        page.eval_with_dom(&mut *runtime, "document.getElementById('p').textContent")
            .unwrap(),
        JsValue::String("x".to_string()),
        "the DOM-linked eval reads the live DOM"
    );
}

#[test]
fn sliced_pump_yields_after_one_callback_and_keeps_the_rest_queued() {
    const PAGE: &str = r#"<html><body><script>
  globalThis.__fired = 0;
  setTimeout(function () { globalThis.__fired += 1; }, 10);
  setTimeout(function () { globalThis.__fired += 1; }, 10);
  setTimeout(function () { globalThis.__fired += 1; }, 10);
</script></body></html>"#;
    let mut page = Page::parse(PAGE);
    let mut runtime = select_runtime(Some("jawnjs")).expect("jawnjs backend");
    let policy = PagePolicy::first_party();
    let start = 1_000_000_000_000u64;
    let url = "https://box.jawnos.test/manager/clock";
    let report = page
        .run_page(url, &mut *runtime, &policy, start)
        .expect("page runs");
    assert!(report.ok(), "script failures: {:?}", report.failures);

    let first = page
        .pump_async_at_sliced(&mut *runtime, 1024, start + 50, 1)
        .expect("slice");
    assert_eq!(first, 1, "one callback per slice");
    assert_eq!(page.timers.pending_count(), 2, "the other two stay queued");
    let rest = page
        .pump_async_at_sliced(&mut *runtime, 1024, start + 50, 10)
        .expect("slice");
    assert_eq!(rest, 2, "the next slice drains the rest");
    assert_eq!(page.timers.pending_count(), 0);
    assert_eq!(
        eval_string(&mut *runtime, "String(globalThis.__fired)"),
        "3",
        "every timer callback ran"
    );
}

#[test]
fn page_worker_runs_js_on_its_own_thread_and_prioritizes_input() {
    use jawn_web::{PageWorker, PageWorkerConfig};
    use std::time::Instant;

    const PAGE: &str = r#"<html><body><div id="hit" style="width:200px;height:200px">x</div>
<script>
  globalThis.__order = [];
  globalThis.__clicked = 'no';
  function busy(ms) { var end = Date.now() + ms; while (Date.now() < end) {} }
  for (var i = 0; i < 12; i++) {
    setTimeout(function () { busy(40); globalThis.__order.push('t'); }, 0);
  }
  document.getElementById('hit').addEventListener('click', function () {
    globalThis.__clicked = 'yes';
    globalThis.__order.push('click');
  });
</script></body></html>"#;
    let mut config = PageWorkerConfig::new(
        PAGE.to_string(),
        "https://box.jawnos.test/manager".to_string(),
        "jawnjs".to_string(),
        true,
        false,
        320,
        240,
    );
    config.max_callbacks_per_slice = 1;
    let mut worker = PageWorker::spawn(config);
    worker.wait_ready(Duration::from_secs(20)).expect("worker ready");
    assert_ne!(
        worker.thread_id(),
        Some(std::thread::current().id()),
        "page JS runs on the worker thread, not the calling host thread"
    );

    // The host/input thread returns at once even with 12 long timers queued.
    let start = Instant::now();
    for pressed in [true, false] {
        worker.send_input(jawn_ui::InputEvent::PointerButton {
            x: 10,
            y: 10,
            button: jawn_ui::PointerButton::Left,
            pressed,
        });
    }
    assert!(
        start.elapsed() < Duration::from_millis(50),
        "send_input never waits for the page thread"
    );

    let deadline = Instant::now() + Duration::from_secs(30);
    loop {
        let clicked = worker
            .eval("String(globalThis.__clicked)", Duration::from_secs(2))
            .unwrap_or_default();
        if clicked == "yes" {
            break;
        }
        assert!(
            Instant::now() < deadline,
            "click handler never ran: {clicked}"
        );
        std::thread::sleep(Duration::from_millis(5));
    }
    let timer_deadline = Instant::now() + Duration::from_secs(5);
    let order = loop {
        let order = worker
            .eval("globalThis.__order.join(',')", Duration::from_secs(2))
            .unwrap();
        if order.split(',').filter(|item| *item == "t").count() >= 1 {
            break order;
        }
        assert!(
            Instant::now() < timer_deadline,
            "no timer ran after input: {order}"
        );
        std::thread::sleep(Duration::from_millis(5));
    };
    let click_pos = order
        .split(',')
        .position(|item| item == "click")
        .expect("click recorded");
    let timer_count = order.split(',').filter(|item| *item == "t").count();
    assert!(
        click_pos <= 1,
        "input took priority ahead of the queued timers: {order}"
    );
    assert!(timer_count >= 1, "the pump still made progress: {order}");
    assert!(
        worker.take_frame().is_some(),
        "the worker painted a frame off the input thread"
    );
    worker.shutdown();
}

#[cfg(target_os = "linux")]
fn thread_cpu_ticks(tid: i64) -> Option<u64> {
    let data = std::fs::read_to_string(format!("/proc/self/task/{tid}/stat")).ok()?;
    let tail = data.rsplit(')').next()?;
    let fields: Vec<&str> = tail.split_whitespace().collect();
    let utime: u64 = fields.get(11)?.parse().ok()?;
    let stime: u64 = fields.get(12)?.parse().ok()?;
    Some(utime + stime)
}

#[test]
fn raster_worker_moves_paint_off_the_page_thread_and_keeps_click_latency_bounded() {
    use jawn_web::{PageWorker, PageWorkerConfig};
    use std::time::Instant;

    const PAGE: &str = r#"<html><body style="margin:0">
<div id="big" style="width:640px;height:480px;background:#112233"></div>
<div id="hit" style="position:fixed;left:0;top:0;width:80px;height:80px;background:#ff0000"></div>
<script>
  globalThis.__clicked = 0;
  var n = 0;
  function frame() {
    n = n + 1;
    var el = document.getElementById('big');
    el.style.background = (n % 2) ? '#113355' : '#553311';
    requestAnimationFrame(frame);
  }
  requestAnimationFrame(frame);
  document.getElementById('hit').addEventListener('click', function () { globalThis.__clicked = 1; });
</script></body></html>"#;
    let mut config = PageWorkerConfig::new(
        PAGE.to_string(),
        "https://box.jawnos.test/manager".to_string(),
        "jawnjs".to_string(),
        true,
        false,
        640,
        480,
    );
    config.max_callbacks_per_slice = 1;
    let mut worker = PageWorker::spawn(config);
    worker.wait_ready(Duration::from_secs(20)).expect("worker ready");
    std::thread::sleep(Duration::from_millis(120));
    let page_tid = worker.page_os_tid();
    let raster_tid = worker.raster_os_tid();
    assert_ne!(page_tid, raster_tid, "paint runs on its own raster thread");
    #[cfg(target_os = "linux")]
    let before = (
        page_tid.and_then(thread_cpu_ticks).unwrap_or(0),
        raster_tid.and_then(thread_cpu_ticks).unwrap_or(0),
    );

    // Click-to-paint budget under the synthetic animation load: the click is
    // serviced between pump slices and the raster thread paints the frame.
    let started = Instant::now();
    for pressed in [true, false] {
        worker.send_input(jawn_ui::InputEvent::PointerButton {
            x: 10,
            y: 10,
            button: jawn_ui::PointerButton::Left,
            pressed,
        });
    }
    let deadline = Instant::now() + Duration::from_secs(5);
    let mut clicked = false;
    let mut painted = false;
    while Instant::now() < deadline {
        if !clicked {
            clicked = worker
                .eval("String(globalThis.__clicked)", Duration::from_millis(800))
                .unwrap_or_default()
                == "1";
        }
        if clicked && worker.take_frame().is_some() {
            painted = true;
            break;
        }
        std::thread::sleep(Duration::from_millis(1));
    }
    let click_to_paint_ms = started.elapsed().as_millis();
    assert!(clicked, "the click handler did not run under load");
    assert!(painted, "no frame was painted after the click");
    assert!(
        click_to_paint_ms <= 500,
        "click-to-paint {click_to_paint_ms} ms over the 500 ms budget"
    );
    eprintln!("p2 click-to-paint budget: {click_to_paint_ms} ms");

    #[cfg(target_os = "linux")]
    {
        std::thread::sleep(Duration::from_millis(400));
        let after = (
            page_tid.and_then(thread_cpu_ticks).unwrap_or(0),
            raster_tid.and_then(thread_cpu_ticks).unwrap_or(0),
        );
        let page_ticks = after.0.saturating_sub(before.0);
        let raster_ticks = after.1.saturating_sub(before.1);
        eprintln!("p2 per-thread CPU ticks: page={page_ticks} raster={raster_ticks}");
        assert!(
            page_tid.is_some() && raster_tid.is_some(),
            "OS tids are reported on Linux"
        );
        assert!(page_ticks > 0, "the page thread did the DOM/JS work");
        assert!(
            raster_ticks > 0,
            "the raster thread did the paint work off the page thread"
        );
    }
    worker.shutdown();
}

#[test]
fn input_layout_cache_reuses_the_snapshot_until_dom_or_viewport_change() {
    use std::sync::Arc;
    let mut page = Page::parse(
        "<html><body><div id='a' style='width:100px;height:100px'>x</div></body></html>",
    );
    let mut runtime = select_runtime(Some("jawnjs")).expect("jawnjs backend");
    let policy = PagePolicy::first_party();
    let start = 1_000_000_000_000u64;
    page.run_page("https://box.jawnos.test/manager", &mut *runtime, &policy, start)
        .expect("page runs");
    let (doc1, boxes1) = page.input_snapshot(320, 240);
    let recomputes = page.input_layout_recomputes();
    let (doc2, boxes2) = page.input_snapshot(320, 240);
    assert!(Arc::ptr_eq(&doc1, &doc2), "the DOM snapshot is reused");
    assert!(Arc::ptr_eq(&boxes1, &boxes2), "the hit-test boxes are reused");
    assert_eq!(
        page.input_layout_recomputes(),
        recomputes,
        "a cache hit does not recompute"
    );
    let (_doc3, boxes3) = page.input_snapshot(400, 300);
    assert!(
        !Arc::ptr_eq(&boxes1, &boxes3),
        "a viewport change recomputes"
    );
    let _ = page.eval_with_dom(
        &mut *runtime,
        "document.getElementById('a').style.width = '200px'; 'ok'",
    );
    let (_doc4, boxes4) = page.input_snapshot(400, 300);
    assert!(
        !Arc::ptr_eq(&boxes3, &boxes4),
        "a DOM/style change recomputes"
    );
    assert!(page.input_layout_recomputes() >= recomputes + 2);
    // A scene rebuild adopts its DOM snapshot and boxes for pointer input, so
    // the next input query does not run a second layout pass.
    let mut cache = jawn_web::SceneCache::new();
    let mut frame = jawn_ui::FrameBuffer::new(400, 300);
    let _ = cache.paint_frame(&mut page, 400, 300, &mut frame);
    let before = page.input_layout_recomputes();
    let (_doc5, _boxes5) = page.input_snapshot(400, 300);
    assert_eq!(
        page.input_layout_recomputes(),
        before,
        "input reuses the scene rebuild's boxes"
    );
}

#[test]
fn raf_preemption_serves_input_during_a_long_frame_and_rearms_a_loop_that_reschedules_after_painting() {
    use jawn_web::{PageWorker, PageWorkerConfig};
    use std::time::Instant;

    const PAGE: &str = r#"<html><body><div id="hit" style="width:200px;height:200px">x</div>
<script>
  globalThis.__clicked = 0;
  globalThis.__frames = 0;
  function busy(ms) { var end = Date.now() + ms; while (Date.now() < end) {} }
  function animation() {
    busy(1200);
    globalThis.__frames += 1;
    requestAnimationFrame(animation);
  }
  requestAnimationFrame(animation);
  document.getElementById('hit').addEventListener('click', function () { globalThis.__clicked = 1; });
</script></body></html>"#;
    let mut config = PageWorkerConfig::new(
        PAGE.to_string(),
        "https://box.jawnos.test/manager".to_string(),
        "jawnjs".to_string(),
        true,
        false,
        320,
        240,
    );
    config.max_callbacks_per_slice = 1;
    let mut worker = PageWorker::spawn(config);
    worker.wait_ready(Duration::from_secs(20)).expect("worker ready");
    assert!(worker.interrupt_ready(), "runtime exposes an interrupt handle");
    let waiting = Instant::now();
    while !worker.raf_active() {
        assert!(
            waiting.elapsed() < Duration::from_secs(2),
            "the long rAF callback never started"
        );
        std::thread::sleep(Duration::from_millis(2));
    }
    let started = Instant::now();
    for pressed in [true, false] {
        worker.send_input(jawn_ui::InputEvent::PointerButton {
            x: 10,
            y: 10,
            button: jawn_ui::PointerButton::Left,
            pressed,
        });
    }
    let deadline = Instant::now() + Duration::from_millis(600);
    let mut clicked = false;
    while Instant::now() < deadline {
        if worker
            .eval("String(globalThis.__clicked)", Duration::from_millis(800))
            .unwrap_or_default()
            == "1"
        {
            clicked = true;
            break;
        }
        std::thread::sleep(Duration::from_millis(2));
    }
    let latency = started.elapsed().as_millis();
    assert!(clicked, "the click did not preempt the 1200 ms rAF callback");
    assert!(
        latency < 600,
        "click waited {latency} ms behind the rAF callback"
    );
    // The callback reschedules after painting: re-arming must keep it alive.
    let deadline = Instant::now() + Duration::from_secs(3);
    let mut frames = 0u32;
    while Instant::now() < deadline {
        frames = worker
            .eval("String(globalThis.__frames)", Duration::from_millis(1500))
            .unwrap_or_default()
            .parse()
            .unwrap_or(0);
        if frames >= 1 {
            break;
        }
        std::thread::sleep(Duration::from_millis(10));
    }
    assert!(
        frames >= 1,
        "the preempted animation was not re-armed (frames={frames})"
    );
    worker.shutdown();
}

#[test]
fn timer_preemption_serves_input_and_rearms_a_one_shot() {
    use jawn_web::{PageWorker, PageWorkerConfig};
    use std::time::Instant;

    const PAGE: &str = r#"<html><body><div id="hit" style="width:200px;height:200px">x</div>
<script>
  globalThis.__clicked = 0;
  globalThis.__timers = 0;
  function busy(ms) { var end = Date.now() + ms; while (Date.now() < end) {} }
  setTimeout(function () { busy(1200); globalThis.__timers += 1; }, 0);
  document.getElementById('hit').addEventListener('click', function () { globalThis.__clicked = 1; });
</script></body></html>"#;
    let mut config = PageWorkerConfig::new(
        PAGE.to_string(),
        "https://box.jawnos.test/manager".to_string(),
        "jawnjs".to_string(),
        true,
        false,
        320,
        240,
    );
    config.max_callbacks_per_slice = 1;
    let mut worker = PageWorker::spawn(config);
    worker.wait_ready(Duration::from_secs(20)).expect("worker ready");
    assert!(worker.interrupt_ready(), "runtime exposes an interrupt handle");
    let waiting = Instant::now();
    while !worker.raf_active() {
        assert!(
            waiting.elapsed() < Duration::from_secs(2),
            "the long timer callback never started"
        );
        std::thread::sleep(Duration::from_millis(2));
    }
    let started = Instant::now();
    for pressed in [true, false] {
        worker.send_input(jawn_ui::InputEvent::PointerButton {
            x: 10,
            y: 10,
            button: jawn_ui::PointerButton::Left,
            pressed,
        });
    }
    let deadline = Instant::now() + Duration::from_millis(600);
    let mut clicked = false;
    while Instant::now() < deadline {
        if worker
            .eval("String(globalThis.__clicked)", Duration::from_millis(800))
            .unwrap_or_default()
            == "1"
        {
            clicked = true;
            break;
        }
        std::thread::sleep(Duration::from_millis(2));
    }
    let latency = started.elapsed().as_millis();
    assert!(clicked, "the click did not preempt the 1200 ms timer");
    assert!(
        latency < 600,
        "click waited {latency} ms behind the timer callback"
    );
    let deadline = Instant::now() + Duration::from_secs(4);
    let mut timers = 0u32;
    while Instant::now() < deadline {
        timers = worker
            .eval("String(globalThis.__timers)", Duration::from_millis(1500))
            .unwrap_or_default()
            .parse()
            .unwrap_or(0);
        if timers >= 1 {
            break;
        }
        std::thread::sleep(Duration::from_millis(10));
    }
    assert!(
        timers >= 1,
        "the preempted one-shot timer was not re-armed (timers={timers})"
    );
    worker.shutdown();
}

#[test]
fn raf_preemption_keeps_a_loop_that_reschedules_before_painting_running() {
    use jawn_web::{PageWorker, PageWorkerConfig};
    use std::time::Instant;

    const PAGE: &str = r#"<html><body><div id="hit" style="width:200px;height:200px">x</div>
<script>
  globalThis.__clicked = 0;
  globalThis.__frames = 0;
  function busy(ms) { var end = Date.now() + ms; while (Date.now() < end) {} }
  function animation() {
    requestAnimationFrame(animation);
    busy(900);
    globalThis.__frames += 1;
  }
  requestAnimationFrame(animation);
  document.getElementById('hit').addEventListener('click', function () { globalThis.__clicked = 1; });
</script></body></html>"#;
    let mut config = PageWorkerConfig::new(
        PAGE.to_string(),
        "https://box.jawnos.test/manager".to_string(),
        "jawnjs".to_string(),
        true,
        false,
        320,
        240,
    );
    config.max_callbacks_per_slice = 1;
    let mut worker = PageWorker::spawn(config);
    worker.wait_ready(Duration::from_secs(20)).expect("worker ready");
    assert!(worker.interrupt_ready(), "runtime exposes an interrupt handle");
    let waiting = Instant::now();
    while !worker.raf_active() {
        assert!(
            waiting.elapsed() < Duration::from_secs(2),
            "the long rAF callback never started"
        );
        std::thread::sleep(Duration::from_millis(2));
    }
    let started = Instant::now();
    for pressed in [true, false] {
        worker.send_input(jawn_ui::InputEvent::PointerButton {
            x: 10,
            y: 10,
            button: jawn_ui::PointerButton::Left,
            pressed,
        });
    }
    let deadline = Instant::now() + Duration::from_millis(600);
    let mut clicked = false;
    while Instant::now() < deadline {
        if worker
            .eval("String(globalThis.__clicked)", Duration::from_millis(800))
            .unwrap_or_default()
            == "1"
        {
            clicked = true;
            break;
        }
        std::thread::sleep(Duration::from_millis(2));
    }
    let latency = started.elapsed().as_millis();
    assert!(clicked, "the click did not preempt the 1200 ms rAF callback");
    assert!(latency < 500, "click waited {latency} ms");
    let deadline = Instant::now() + Duration::from_secs(3);
    let mut frames = 0u32;
    while Instant::now() < deadline {
        frames = worker
            .eval("String(globalThis.__frames)", Duration::from_millis(1500))
            .unwrap_or_default()
            .parse()
            .unwrap_or(0);
        if frames >= 1 {
            break;
        }
        std::thread::sleep(Duration::from_millis(10));
    }
    assert!(
        frames >= 1,
        "the loop that reschedules before painting stopped (frames={frames})"
    );
    worker.shutdown();
}


/// Job 00000981: a DOM-only scene rebuild after an inline `display` change
/// (the screensaver hide) reports its phase breakdown so the hot phase is
/// named instead of guessed (run with `--nocapture` to see the numbers).
#[test]
fn scene_rebuild_breakdown_names_the_hot_phase_after_a_display_toggle() {
    use std::time::Instant;

    let mut css = String::from("<style>body{margin:0} div{display:block;height:20px}");
    for i in 0..400 {
        css.push_str(&format!(
            ".card-{i}{{color:#{0:02x}{1:02x}{2:02x};padding:{3}px}} #row-{i}{{margin-top:{4}px}}",
            i % 255,
            (i * 7) % 255,
            (i * 13) % 255,
            i % 5,
            i % 3
        ));
    }
    css.push_str("</style>");
    let mut html = String::from("<html><head>");
    html.push_str(&css);
    html.push_str("</head><body>");
    for i in 0..400 {
        html.push_str(&format!(
            "<div id=\"row-{i}\" class=\"card-{c}\">row {i} text here</div>",
            c = i % 50
        ));
    }
    html.push_str(
        "<div id=\"layer\" style=\"position:fixed;left:0;top:0;width:1366px;height:738px;display:block\">screensaver</div>",
    );
    html.push_str("</body></html>");
    let mut page = Page::parse(&html);
    let mut cache = jawn_web::SceneCache::new();
    let mut frame = jawn_ui::FrameBuffer::new(1366, 738);
    cache.paint_frame(&mut page, 1366, 738, &mut frame);
    let layer = page.dom.get_element_by_id("layer").expect("layer");
    page.dom
        .set_attribute(layer, "style", "display:none")
        .expect("hide layer");
    let style_before = page.style_cache_stats();
    let style_us_before = page.style_cache_miss_us();
    let start = Instant::now();
    cache.paint_frame(&mut page, 1366, 738, &mut frame);
    let total_us = start.elapsed().as_micros() as u64;
    let (preload_us, doc_us, layout_us) = page.scene_build_breakdown();
    let style_after = page.style_cache_stats();
    let style_us = page.style_cache_miss_us() - style_us_before;
    eprintln!(
        "p4 scene rebuild after display toggle: total_us={total_us} preload_us={preload_us} doc_us={doc_us} layout_us={layout_us} cascade_us={style_us} style_hits={} style_misses={}",
        style_after.0 - style_before.0,
        style_after.1 - style_before.1
    );
    assert!(cache.is_cached());
    assert!(
        style_after.1 > style_before.1,
        "the display change invalidated the style cache"
    );
}
