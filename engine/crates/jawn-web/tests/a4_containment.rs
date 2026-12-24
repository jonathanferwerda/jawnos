//! A4.5 crash-containment and measurement integration test.
//!
//! A panicking runtime (script eval, job drain, timer callback and DOM event
//! dispatch) is contained and recorded; the next script still runs, the page
//! reports `needs_reload()` with crash reports pending, and the measurement
//! helper returns the shared startup/frame/CPU/RSS shape.

use jawn_web::{
    measure_page, Event, HostFunction, JsError, JsRuntime, JsValue, Page, PagePolicy,
};

struct PanicRuntime {
    evals: Vec<String>,
    panic_eval: bool,
    panic_jobs: bool,
    panic_timer: bool,
    panic_dispatch: bool,
}

impl PanicRuntime {
    fn new() -> PanicRuntime {
        PanicRuntime {
            evals: Vec::new(),
            panic_eval: false,
            panic_jobs: false,
            panic_timer: false,
            panic_dispatch: false,
        }
    }
}

impl JsRuntime for PanicRuntime {
    fn name(&self) -> &str {
        "panic-test"
    }

    fn eval(&mut self, source: &str) -> Result<JsValue, JsError> {
        self.evals.push(source.to_string());
        if self.panic_eval && source.contains("explode") {
            panic!("backend eval exploded");
        }
        Ok(JsValue::Undefined)
    }

    fn define_host_function(
        &mut self,
        _name: &str,
        _func: HostFunction,
    ) -> Result<(), JsError> {
        Ok(())
    }

    fn call_global(&mut self, name: &str, _args: &[JsValue]) -> Result<JsValue, JsError> {
        if self.panic_timer && name == "__jawn_timer_due" {
            panic!("timer callback exploded");
        }
        if self.panic_dispatch && name == "__jawn_dom_dispatch_js" {
            panic!("dispatch exploded");
        }
        Ok(JsValue::Undefined)
    }

    fn drain_jobs(&mut self) -> Result<(), JsError> {
        if self.panic_jobs {
            panic!("job drain exploded");
        }
        Ok(())
    }
}

#[test]
fn panicking_script_is_contained_and_the_next_script_runs() {
    let mut page = Page::parse("<script>explode()</script><script>ok()</script>");
    let mut runtime = PanicRuntime::new();
    runtime.panic_eval = true;
    let policy = PagePolicy::first_party();
    let report = page
        .run_page("https://jawnos.test/manager", &mut runtime, &policy, 0)
        .unwrap();
    assert_eq!(report.crashes(), 1, "{report:?}");
    assert_eq!(report.executed, 1, "{report:?}");
    assert!(report
        .failures
        .iter()
        .any(|failure| failure.phase == "crash"));
    assert!(
        runtime.evals.iter().any(|script| script == "ok()"),
        "the second script still ran: {:?}",
        runtime.evals
    );
    assert!(page.needs_reload());
    assert_eq!(page.crash_count(), 1);
    let crashes = page.take_crashes();
    assert_eq!(crashes.len(), 1);
    assert_eq!(crashes[0].phase, "script");
    assert!(crashes[0].message.contains("exploded"));
    assert!(!page.needs_reload());
    page.clear_crashes();
}

#[test]
fn panicking_timer_job_drain_and_dispatch_are_contained() {
    let mut page = Page::parse("<body><button id=\"b\">Go</button></body>");
    let mut runtime = PanicRuntime::new();
    runtime.panic_timer = true;
    runtime.panic_jobs = true;
    page.timers.set_timer(7, 4, false).unwrap();
    let events = page.pump_async_at(&mut runtime, 1024, 100).unwrap();
    assert_eq!(events, 0, "a panicking timer callback is not counted");
    assert!(page.needs_reload());
    let reports = page.take_crashes();
    assert!(reports.iter().any(|report| report.phase == "timer"), "{reports:?}");
    assert!(reports.iter().any(|report| report.phase == "jobs"), "{reports:?}");

    let button = page.dom.get_element_by_id("b").unwrap();
    let mut runtime = PanicRuntime::new();
    runtime.panic_dispatch = true;
    page.dispatch_event_to_js(&mut runtime, button, Event::new("click"));
    let reports = page.take_crashes();
    assert!(reports.iter().any(|report| report.phase == "dispatch"), "{reports:?}");
    page.clear_crashes();
    assert!(!page.needs_reload());
}

#[test]
fn measurement_helper_reports_the_shared_shape() {
    let page = Page::parse("<style>p{color:red}</style><body><p>measure</p></body>");
    let measurement = measure_page(&page, 80, 40, 4);
    assert_eq!(measurement.frames, 4);
    assert!(measurement.startup_ms >= 0.0);
    assert!(measurement.frame_ms >= 0.0);
    let json = measurement.to_json();
    assert!(json.contains("\"frames\":4"), "{json}");
    assert!(json.contains("\"machine\":"), "{json}");
    assert!(json.contains("\"rss_kb\":"), "{json}");
}
