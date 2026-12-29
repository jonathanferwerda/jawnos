//! Script watchdog: per-script and per-turn budgets for `jawn-web` (A4.1).
//!
//! A page script that never returns must never freeze the host or the
//! compositor. The watchdog wraps one document's script turn: before each
//! script it hands the backend a `WatchdogBudget` through the `JsRuntime` seam
//! (`set_watchdog`), measures wall time around `eval`/`drain_jobs`, reports a
//! script that was interrupted or overran its per-script budget, and stops the
//! document's remaining scripts once the per-turn budget is spent. Control
//! always returns to the host event loop.

use std::time::{Duration, Instant};

use crate::runtime::JsError;

/// Backend-facing budget for the next script operation. `None` disables a cap.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct WatchdogBudget {
    /// Instruction/step cap for backends with an interpreter counter (`jawnjs`).
    pub max_steps: Option<u64>,
    /// Wall-clock cap in milliseconds for backends that can interrupt a running
    /// script.
    pub max_time_ms: Option<u64>,
}

impl WatchdogBudget {
    /// No cap: the host's normal script limits still apply.
    pub const UNLIMITED: WatchdogBudget = WatchdogBudget {
        max_steps: None,
        max_time_ms: None,
    };

    pub fn is_unlimited(&self) -> bool {
        self.max_steps.is_none() && self.max_time_ms.is_none()
    }
}

/// Per-script and per-turn limits, read from `ScriptPolicy` (0 = unlimited).
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct WatchdogLimits {
    pub max_script_steps: u64,
    pub max_script_time_ms: u64,
    pub max_turn_time_ms: u64,
}

impl WatchdogLimits {
    pub fn unlimited() -> WatchdogLimits {
        WatchdogLimits::default()
    }

    pub fn has_any(&self) -> bool {
        self.max_script_steps > 0 || self.max_script_time_ms > 0 || self.max_turn_time_ms > 0
    }
}

/// Why the watchdog stopped a script.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum WatchdogStop {
    /// The backend's instruction/step budget expired.
    ScriptSteps,
    /// The per-script wall-clock budget expired.
    ScriptTime,
    /// A backend reported an interruption without naming steps or time.
    Interrupted,
    /// The document's turn budget expired; remaining scripts were skipped.
    TurnBudget,
}

impl WatchdogStop {
    /// Report phase used for a stopped script in `ScriptReport`.
    pub fn phase(&self) -> &'static str {
        "watchdog"
    }

    /// Short label for diagnostics and the compatibility matrix.
    pub fn label(&self) -> &'static str {
        match self {
            WatchdogStop::ScriptSteps => "steps",
            WatchdogStop::ScriptTime => "time",
            WatchdogStop::Interrupted => "interrupted",
            WatchdogStop::TurnBudget => "turn",
        }
    }

    /// Human-readable report message.
    pub fn message(&self) -> &'static str {
        match self {
            WatchdogStop::ScriptSteps => "script instruction budget exceeded; script stopped",
            WatchdogStop::ScriptTime => "script time budget exceeded; script stopped",
            WatchdogStop::Interrupted => "script interrupted by the watchdog",
            WatchdogStop::TurnBudget => "turn time budget exceeded; remaining scripts skipped",
        }
    }
}

impl std::fmt::Display for WatchdogStop {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str(self.message())
    }
}

/// Tracks the wall clock for one document script turn and the script in it.
#[derive(Clone, Debug)]
pub struct ScriptWatchdog {
    limits: WatchdogLimits,
    turn_started: Instant,
    script_started: Option<Instant>,
    script_elapsed: Duration,
}

impl ScriptWatchdog {
    /// Start a watchdog for one document turn.
    pub fn with_limits(limits: WatchdogLimits) -> ScriptWatchdog {
        ScriptWatchdog {
            limits,
            turn_started: Instant::now(),
            script_started: None,
            script_elapsed: Duration::ZERO,
        }
    }

    pub fn limits(&self) -> WatchdogLimits {
        self.limits
    }

    /// Reset the turn clock (for a host that reuses one watchdog across turns).
    pub fn begin_turn(&mut self) {
        self.turn_started = Instant::now();
        self.script_started = None;
        self.script_elapsed = Duration::ZERO;
    }

    /// Mark the start of one script's evaluation.
    pub fn begin_script(&mut self) {
        self.script_started = Some(Instant::now());
        self.script_elapsed = Duration::ZERO;
    }

    /// Mark the end of one script's evaluation and return its elapsed millis.
    pub fn end_script(&mut self) -> u64 {
        if let Some(start) = self.script_started.take() {
            self.script_elapsed = start.elapsed();
        }
        self.script_elapsed
            .as_millis()
            .min(u64::MAX as u128) as u64
    }

    /// Wall time of the script in progress, or of the last script if none is.
    pub fn script_elapsed_ms(&self) -> u64 {
        let elapsed = match self.script_started {
            Some(start) => start.elapsed(),
            None => self.script_elapsed,
        };
        elapsed.as_millis().min(u64::MAX as u128) as u64
    }

    /// Wall time since the document script turn began.
    pub fn turn_elapsed_ms(&self) -> u64 {
        self.turn_started
            .elapsed()
            .as_millis()
            .min(u64::MAX as u128) as u64
    }

    /// Whether the last (or current) script overran its per-script time budget.
    pub fn script_exceeded(&self) -> bool {
        self.limits.max_script_time_ms > 0
            && self.script_elapsed_ms() >= self.limits.max_script_time_ms
    }

    /// Whether the document turn budget is spent.
    pub fn turn_exhausted(&self) -> bool {
        self.limits.max_turn_time_ms > 0
            && self.turn_elapsed_ms() >= self.limits.max_turn_time_ms
    }

    /// Remaining turn wall time in millis, or `None` when the turn has no cap.
    pub fn remaining_turn_ms(&self) -> Option<u64> {
        if self.limits.max_turn_time_ms == 0 {
            return None;
        }
        Some(
            self.limits
                .max_turn_time_ms
                .saturating_sub(self.turn_elapsed_ms()),
        )
    }

    /// The budget to hand the runtime before the next script, clamped to the
    /// remaining turn wall time.
    pub fn budget_for_script(&self) -> WatchdogBudget {
        let max_steps = (self.limits.max_script_steps > 0)
            .then_some(self.limits.max_script_steps);
        let script_ms =
            (self.limits.max_script_time_ms > 0).then_some(self.limits.max_script_time_ms);
        let turn_ms = self.remaining_turn_ms();
        let max_time_ms = match (script_ms, turn_ms) {
            (Some(script), Some(remaining)) => Some(script.min(remaining.max(1))),
            (Some(script), None) => Some(script),
            (None, Some(remaining)) => Some(remaining.max(1)),
            (None, None) => None,
        };
        WatchdogBudget {
            max_steps,
            max_time_ms,
        }
    }

    /// Classify a backend error/message as a watchdog stop, if it is one.
    pub fn classify_message(&self, message: &str) -> Option<WatchdogStop> {
        if self.script_exceeded() {
            return Some(WatchdogStop::ScriptTime);
        }
        let lower = message.to_ascii_lowercase();
        // A parser budget refusal names "budget" but is not a watchdog
        // stop: report the real parse error (its token/byte counts) as an
        // eval failure instead of "script interrupted by the watchdog".
        if lower.contains("parse error")
            || lower.contains("tokens, limit")
            || lower.contains("bytes, limit")
        {
            return None;
        }
        let looks_like_budget = lower.contains("budget")
            || lower.contains("interrupt")
            || lower.contains("watchdog")
            || lower.contains("script stopped")
            || lower.contains("time limit");
        if !looks_like_budget {
            return None;
        }
        if lower.contains("step") || lower.contains("instruction") {
            Some(WatchdogStop::ScriptSteps)
        } else if lower.contains("time") || lower.contains("timeout") {
            Some(WatchdogStop::ScriptTime)
        } else {
            Some(WatchdogStop::Interrupted)
        }
    }

    /// Classify a backend error as a watchdog stop, if it is one.
    pub fn classify_error(&self, error: &JsError) -> Option<WatchdogStop> {
        self.classify_message(&error.message)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn limits(steps: u64, script_ms: u64, turn_ms: u64) -> WatchdogLimits {
        WatchdogLimits {
            max_script_steps: steps,
            max_script_time_ms: script_ms,
            max_turn_time_ms: turn_ms,
        }
    }

    #[test]
    fn budget_maps_limits_and_clamps_to_the_remaining_turn() {
        let mut watchdog = ScriptWatchdog::with_limits(limits(1_000, 200, 500));
        assert_eq!(
            watchdog.budget_for_script(),
            WatchdogBudget {
                max_steps: Some(1_000),
                max_time_ms: Some(200),
            }
        );
        // Pretend the turn started 450 ms ago: only 50 ms remain.
        watchdog.turn_started = Instant::now() - Duration::from_millis(450);
        let budget = watchdog.budget_for_script();
        assert_eq!(budget.max_steps, Some(1_000));
        assert!(budget.max_time_ms.unwrap() <= 50, "{budget:?}");
        assert!(budget.max_time_ms.unwrap() >= 1);

        let unlimited = ScriptWatchdog::with_limits(WatchdogLimits::unlimited());
        assert!(unlimited.budget_for_script().is_unlimited());
        assert_eq!(unlimited.remaining_turn_ms(), None);
    }

    #[test]
    fn script_and_turn_overruns_are_detected() {
        let mut watchdog = ScriptWatchdog::with_limits(limits(0, 5, 50));
        watchdog.begin_script();
        watchdog.script_started = Some(Instant::now() - Duration::from_millis(10));
        assert!(watchdog.script_exceeded());
        assert!(watchdog.end_script() >= 10);

        let mut turn = ScriptWatchdog::with_limits(limits(0, 0, 5));
        turn.turn_started = Instant::now() - Duration::from_millis(10);
        assert!(turn.turn_exhausted());
        assert_eq!(turn.remaining_turn_ms(), Some(0));
    }

    #[test]
    fn backend_budget_errors_are_classified_as_watchdog_stops() {
        let watchdog = ScriptWatchdog::with_limits(limits(10, 1_000, 5_000));
        assert_eq!(
            watchdog.classify_message("instruction budget exceeded; script stopped"),
            Some(WatchdogStop::ScriptSteps)
        );
        assert_eq!(
            watchdog.classify_message("script time budget exceeded; script stopped"),
            Some(WatchdogStop::ScriptTime)
        );
        assert_eq!(
            watchdog.classify_message("script interrupted by the watchdog"),
            Some(WatchdogStop::Interrupted)
        );
        assert_eq!(watchdog.classify_message("ReferenceError: x is not defined"), None);
        assert_eq!(WatchdogStop::TurnBudget.label(), "turn");
        assert_eq!(WatchdogStop::ScriptTime.phase(), "watchdog");
        assert_eq!(WatchdogStop::ScriptSteps.to_string(), WatchdogStop::ScriptSteps.message());
    }

    #[test]
    fn parse_budget_errors_are_not_watchdog_stops() {
        let watchdog = ScriptWatchdog::with_limits(limits(10, 1_000, 5_000));
        assert_eq!(
            watchdog.classify_message(
                "parse error: 1010000 tokens, limit 250000 tokens (raise the script budget or split the bundle)"
            ),
            None
        );
        assert_eq!(
            watchdog.classify_message(
                "parse error: source is 9000000 bytes, limit 8000000 bytes (raise the script budget or split the bundle)"
            ),
            None
        );
        assert_eq!(
            watchdog.classify_message("parse error at token 483903 (Punct(\"/\")): unexpected token"),
            None
        );
    }
}
