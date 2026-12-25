//! A4.10.1 `jawnjs` REPL driver tests.

use jawnjs::repl::{Repl, ReplError};
use jawnjs::ConsoleLevel;

#[test]
fn repl_evaluates_lines_and_keeps_globals() {
    let mut repl = Repl::new();
    let first = repl.evaluate("var answer = 40;");
    assert!(!first.is_incomplete());
    assert!(!first.is_error());
    assert_eq!(first.value.as_deref(), Some("undefined"));
    let second = repl.evaluate("answer + 2");
    assert_eq!(second.value.as_deref(), Some("42"));
    let object = repl.evaluate("({ a: 1, list: [2, 'x'] })");
    assert_eq!(
        object.value.as_deref(),
        Some("{ a: 1, list: [2, \"x\"] }")
    );
    assert!(!repl.is_continuing());
}

#[test]
fn repl_continues_incomplete_input() {
    let mut repl = Repl::new();
    let open = repl.evaluate("function add(a, b) {");
    assert!(open.is_incomplete());
    assert!(open.value.is_none());
    assert!(open.error.is_none());
    assert!(repl.is_continuing());
    let body = repl.evaluate("  return a + b;");
    assert!(body.is_incomplete());
    let close = repl.evaluate("}");
    assert!(!close.is_incomplete());
    assert!(!close.is_error(), "close error: {:?}", close.error);
    assert_eq!(close.value.as_deref(), Some("undefined"));
    assert!(!repl.is_continuing());
    let call = repl.evaluate("add(2, 3)");
    assert_eq!(call.value.as_deref(), Some("5"));

    let quote = repl.evaluate("'abc");
    assert!(quote.is_incomplete());
    let rest = repl.evaluate("def'");
    assert_eq!(rest.value.as_deref(), Some("\"abc\\ndef\""));
}

#[test]
fn repl_drains_console_levels_and_reports_dropped() {
    let mut repl = Repl::new();
    repl.set_console_limits(2, 64);
    let turn = repl.evaluate("console.log('one'); console.info('two'); console.warn('three');");
    assert!(!turn.is_error(), "{:?}", turn.error);
    assert_eq!(turn.console.len(), 2);
    assert_eq!(turn.console[0].level, ConsoleLevel::Info);
    assert_eq!(turn.console[0].text, "two");
    assert_eq!(turn.console[1].level, ConsoleLevel::Warn);
    assert_eq!(turn.console[1].text, "three");
    assert_eq!(turn.dropped, 1);
    let quiet = repl.evaluate("1 + 1");
    assert!(quiet.console.is_empty());
    assert_eq!(quiet.dropped, 0);
    assert_eq!(quiet.value.as_deref(), Some("2"));
}

#[test]
fn repl_interrupt_stops_runaway_eval_and_keeps_globals() {
    let mut repl = Repl::new();
    repl.evaluate("var keep = 41;");
    let stop = std::sync::Arc::new(std::sync::atomic::AtomicBool::new(false));
    let stop_worker = stop.clone();
    let handle = repl.interrupt_handle();
    let worker = std::thread::spawn(move || {
        std::thread::sleep(std::time::Duration::from_millis(20));
        while !stop_worker.load(std::sync::atomic::Ordering::SeqCst) {
            handle.store(true, std::sync::atomic::Ordering::SeqCst);
            std::thread::sleep(std::time::Duration::from_millis(1));
        }
    });
    let turn = repl.evaluate("while (true) {}");
    stop.store(true, std::sync::atomic::Ordering::SeqCst);
    worker.join().unwrap();
    let error = turn.error.clone().expect("runaway eval fails");
    assert!(
        error.message.contains("script interrupted"),
        "got {}",
        error.message
    );
    assert!(!turn.is_incomplete());
    let next = repl.evaluate("keep + 1");
    assert_eq!(next.value.as_deref(), Some("42"));
}

#[test]
fn repl_reports_located_syntax_errors_and_keeps_running() {
    let mut repl = Repl::new();
    let turn = repl.evaluate("var a = 1;\nvar b = ;");
    assert!(!turn.is_incomplete());
    let error = turn.error.expect("syntax error");
    assert_eq!(error.line, Some(2));
    assert_eq!(error.column, Some(9));
    assert!(
        error.text().contains("line 2, column 9"),
        "got {}",
        error.text()
    );
    assert!(!repl.is_continuing());
    let glued = ReplError {
        name: "Error".to_string(),
        message: "boom".to_string(),
        line: Some(3),
        column: Some(7),
    };
    assert_eq!(glued.text(), "boom (line 3, column 7)");
    assert_eq!(repl.evaluate("1 + 1").value.as_deref(), Some("2"));
}

#[test]
fn repl_caps_input_and_clears_pending() {
    let mut repl = Repl::new();
    repl.set_input_limit(16);
    let long = repl.evaluate("var abcdefghijklmnopqrstuvwxyz = 1;");
    let error = long.error.expect("input cap");
    assert!(error.message.contains("16 bytes"), "got {}", error.message);
    let blank = repl.evaluate("   ");
    assert_eq!(blank.value, None);
    assert!(!blank.is_error());
    let open = repl.evaluate("function f() {");
    assert!(open.is_incomplete());
    repl.reset();
    assert!(!repl.is_continuing());
    assert_eq!(repl.evaluate("1 + 2").value.as_deref(), Some("3"));
}

#[test]
fn repl_inspect_limits_bound_output() {
    let mut repl = Repl::new();
    repl.set_inspect_limits(1, 10, 8192);
    let turn = repl.evaluate("({ a: { b: { c: 1 } } })");
    assert_eq!(turn.value.as_deref(), Some("{ a: [Object] }"));
}
