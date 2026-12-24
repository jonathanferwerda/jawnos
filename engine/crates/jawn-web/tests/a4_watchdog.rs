//! A4.1 script watchdog integration test.
//!
//! Drives the public watchdog API and the script runner with a runtime that
//! simulates a backend interrupting an over-running script, and checks that a
//! killed script is reported and the next script still runs.

use jawn_web::{
    run_document_scripts, HostFunction, JsError, JsRuntime, JsValue, NullRuntime, Page,
    ScriptPolicy, ScriptWatchdog, WatchdogBudget, WatchdogLimits, WatchdogStop,
};

struct StuckRuntime {
    evals: Vec<String>,
    interrupted: bool,
    watchdogs: Vec<WatchdogBudget>,
}

impl StuckRuntime {
    fn new() -> StuckRuntime {
        StuckRuntime {
            evals: Vec::new(),
            interrupted: false,
            watchdogs: Vec::new(),
        }
    }
}

impl JsRuntime for StuckRuntime {
    fn name(&self) -> &str {
        "stuck-test"
    }

    fn eval(&mut self, source: &str) -> Result<JsValue, JsError> {
        self.evals.push(source.to_string());
        if self.interrupted && source.contains("stuck") {
            Err(JsError::new("script time budget exceeded; script stopped"))
        } else {
            Ok(JsValue::Undefined)
        }
    }

    fn define_host_function(
        &mut self,
        _name: &str,
        _func: HostFunction,
    ) -> Result<(), JsError> {
        Ok(())
    }

    fn call_global(&mut self, _name: &str, _args: &[JsValue]) -> Result<JsValue, JsError> {
        Ok(JsValue::Undefined)
    }

    fn set_watchdog(&mut self, budget: WatchdogBudget) -> Result<(), JsError> {
        // Treat a wall-clock budget as "the backend will interrupt".
        self.interrupted = budget.max_time_ms.is_some();
        self.watchdogs.push(budget);
        Ok(())
    }
}

#[test]
fn policy_limits_feed_the_watchdog_budget() {
    let mut policy = ScriptPolicy::house();
    assert!(policy.watchdog_limits().has_any());
    let budget = ScriptWatchdog::with_limits(policy.watchdog_limits()).budget_for_script();
    assert_eq!(budget.max_steps, Some(policy.max_script_steps));
    assert_eq!(budget.max_time_ms, Some(policy.max_script_time_ms));

    // With no per-script time cap the turn cap is the budget.
    policy.max_script_time_ms = 0;
    policy.max_turn_time_ms = 10;
    let budget = ScriptWatchdog::with_limits(policy.watchdog_limits()).budget_for_script();
    assert_eq!(budget.max_time_ms, Some(10));
    assert_eq!(budget.max_steps, Some(policy.max_script_steps));

    let unlimited = WatchdogLimits::unlimited();
    assert!(!unlimited.has_any());
    assert!(ScriptWatchdog::with_limits(unlimited)
        .budget_for_script()
        .is_unlimited());
}

#[test]
fn killed_script_is_contained_and_the_next_script_still_runs() {
    let page = Page::parse("<script>stuck()</script><script>next()</script>");
    let mut runtime = StuckRuntime::new();
    let mut policy = ScriptPolicy::house();
    policy.max_script_time_ms = 20;
    let report = run_document_scripts(
        &page,
        "https://example.test/",
        &mut runtime,
        &policy,
        0,
    );
    assert_eq!(report.executed, 1, "{report:?}");
    assert_eq!(report.killed(), 1, "{report:?}");
    assert!(report
        .failures
        .iter()
        .any(|failure| failure.phase == "watchdog"
            && failure.message.contains("time budget")));
    assert!(
        runtime.evals.iter().any(|script| script == "next()"),
        "the second script ran: {:?}",
        runtime.evals
    );
    assert!(
        runtime.watchdogs.iter().any(WatchdogBudget::is_unlimited),
        "the budget was cleared after the killed script: {:?}",
        runtime.watchdogs
    );
}

#[test]
fn null_runtime_accepts_the_watchdog_budget_as_a_no_op() {
    let mut runtime = NullRuntime;
    assert!(runtime.set_watchdog(WatchdogBudget::UNLIMITED).is_ok());
    assert!(runtime
        .set_watchdog(WatchdogBudget {
            max_steps: Some(10),
            max_time_ms: Some(5),
        })
        .is_ok());
}

#[test]
fn watchdog_stop_labels_phases_and_messages_are_stable() {
    assert_eq!(WatchdogStop::ScriptSteps.phase(), "watchdog");
    assert_eq!(WatchdogStop::ScriptSteps.label(), "steps");
    assert_eq!(WatchdogStop::ScriptTime.label(), "time");
    assert_eq!(WatchdogStop::Interrupted.label(), "interrupted");
    assert_eq!(WatchdogStop::TurnBudget.label(), "turn");
    assert!(WatchdogStop::ScriptTime
        .message()
        .contains("script stopped"));
    assert_eq!(
        format!("{}", WatchdogStop::TurnBudget),
        WatchdogStop::TurnBudget.message()
    );
}

#[cfg(feature = "jawnjs")]
#[test]
fn jawnjs_adapter_forwards_the_step_budget_and_interrupts_an_endless_script() {
    let mut runtime = jawn_web::JawnJsRuntime::new().unwrap();
    runtime
        .set_watchdog(WatchdogBudget {
            max_steps: Some(1_000),
            max_time_ms: None,
        })
        .unwrap();
    let error = runtime.eval("while (true) {}").unwrap_err();
    assert!(error.message.contains("budget"), "{}", error.message);
    // Clearing the budget restores the backend default for later turns.
    runtime.set_watchdog(WatchdogBudget::UNLIMITED).unwrap();
    assert_eq!(runtime.eval("1 + 1").unwrap(), JsValue::Number(2.0));
}
