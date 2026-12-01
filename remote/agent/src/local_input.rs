//! Local-input yield (protocol §7, SHOULD).
//!
//! While the person at this machine is using the pointer or keyboard, the agent
//! stops injecting. The policy is plain Rust — the timestamp of the last local
//! input and a threshold — so the boundary cases are testable on any host; the
//! Windows source is `GetLastInputInfo`, and off Windows there is nothing to
//! observe, so the stub never yields.

use std::time::{Duration, Instant};

/// Local input this recent means the person is using the machine: yield.
pub const YIELD_THRESHOLD: Duration = Duration::from_millis(500);

/// Polling `GetLastInputInfo` more often than this buys nothing.
pub const POLL_INTERVAL: Duration = Duration::from_millis(250);

/// The last local input and the yield decision. Pure: no OS call.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct LocalActivity {
    pub last: Instant,
}

impl LocalActivity {
    pub fn new(last: Instant) -> Self {
        Self { last }
    }

    /// True while the last local input is newer than `threshold`. Exactly at
    /// the threshold the machine counts as idle, so the agent may inject again.
    pub fn should_yield(self, now: Instant, threshold: Duration) -> bool {
        now.saturating_duration_since(self.last) < threshold
    }
}

/// The platform's last-input clock. A trait so a test can inject timestamps.
pub trait LocalInputSource {
    /// The instant of the most recent local pointer/keyboard input, if known.
    fn last_local_input(&mut self) -> Option<Instant>;
}

/// A throttled view of [`LocalInputSource`]. The run loop asks it at each input
/// batch; it polls the source at most once per [`POLL_INTERVAL`].
pub struct LocalInput<S: LocalInputSource> {
    source: S,
    polled_at: Option<Instant>,
    activity: Option<LocalActivity>,
}

impl<S: LocalInputSource> LocalInput<S> {
    pub fn new(source: S) -> Self {
        Self {
            source,
            polled_at: None,
            activity: None,
        }
    }

    /// Whether to yield at `now`. Cheap: the source is not asked again inside
    /// the poll interval, so a burst of input does not call Win32 per event.
    pub fn should_yield(&mut self, now: Instant, threshold: Duration) -> bool {
        let stale = self.polled_at.map_or(true, |at| {
            now.saturating_duration_since(at) >= POLL_INTERVAL
        });
        if stale {
            self.polled_at = Some(now);
            self.activity = self.source.last_local_input().map(LocalActivity::new);
        }
        self.activity
            .is_some_and(|activity| activity.should_yield(now, threshold))
    }
}

/// The Windows clock: `GetLastInputInfo` is the same millisecond tick as
/// `GetTickCount`, so the age can be subtracted from `Instant::now()` and the
/// pure policy sees a real timestamp.
#[cfg(windows)]
pub struct WindowsLocalInput;

#[cfg(windows)]
impl LocalInputSource for WindowsLocalInput {
    fn last_local_input(&mut self) -> Option<Instant> {
        use std::mem::size_of;

        use windows::Win32::System::SystemInformation::GetTickCount;
        use windows::Win32::UI::Input::KeyboardAndMouse::{GetLastInputInfo, LASTINPUTINFO};

        let mut info = LASTINPUTINFO {
            cbSize: size_of::<LASTINPUTINFO>() as u32,
            dwTime: 0,
        };
        // SAFETY: `info` is a correctly sized LASTINPUTINFO and the call is a
        // pure query.
        if !unsafe { GetLastInputInfo(&mut info) }.as_bool() {
            return None;
        }
        // SAFETY: GetTickCount is a pure query.
        let now_tick = unsafe { GetTickCount() };
        // Both are the same wrapping 32-bit millisecond clock. If the age is
        // larger than this process's Instant clock (a wrap between the calls),
        // clamp to now: yielding briefly is safer than injecting while the
        // person is active.
        let age = now_tick.wrapping_sub(info.dwTime);
        let now = Instant::now();
        Some(
            now.checked_sub(Duration::from_millis(u64::from(age)))
                .unwrap_or(now),
        )
    }
}

/// Off Windows there is no local-input clock to observe; the Linux harness must
/// not yield (it cannot inject either).
#[cfg(not(windows))]
pub struct NoLocalInput;

#[cfg(not(windows))]
impl LocalInputSource for NoLocalInput {
    fn last_local_input(&mut self) -> Option<Instant> {
        None
    }
}

#[cfg(windows)]
pub fn platform() -> WindowsLocalInput {
    WindowsLocalInput
}

#[cfg(not(windows))]
pub fn platform() -> NoLocalInput {
    NoLocalInput
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::cell::Cell;
    use std::rc::Rc;

    fn at(base: Instant, millis: u64) -> Instant {
        base + Duration::from_millis(millis)
    }

    #[test]
    fn recent_local_input_yields_and_idle_input_does_not() {
        let now = Instant::now();
        let activity = LocalActivity::new(now);
        assert!(activity.should_yield(now, YIELD_THRESHOLD));
        assert!(activity.should_yield(at(now, 499), YIELD_THRESHOLD));
        assert!(!activity.should_yield(at(now, 500), YIELD_THRESHOLD));
        assert!(!activity.should_yield(at(now, 5_000), YIELD_THRESHOLD));
    }

    #[test]
    fn the_threshold_covers_a_person_still_moving() {
        assert_eq!(YIELD_THRESHOLD, Duration::from_millis(500));
        assert_eq!(POLL_INTERVAL, Duration::from_millis(250));
        assert!(POLL_INTERVAL < YIELD_THRESHOLD);
    }

    struct FakeSource {
        last: Option<Instant>,
        calls: Rc<Cell<usize>>,
    }

    impl LocalInputSource for FakeSource {
        fn last_local_input(&mut self) -> Option<Instant> {
            self.calls.set(self.calls.get() + 1);
            self.last
        }
    }

    #[test]
    fn the_source_is_polled_at_most_once_per_interval() {
        let now = Instant::now();
        let calls = Rc::new(Cell::new(0));
        let mut local = LocalInput::new(FakeSource {
            last: Some(now),
            calls: calls.clone(),
        });

        assert!(local.should_yield(now, YIELD_THRESHOLD));
        assert_eq!(calls.get(), 1);
        // Inside the poll interval the cached activity is reused.
        assert!(local.should_yield(at(now, 100), YIELD_THRESHOLD));
        assert_eq!(calls.get(), 1);
        // Past it the source is asked again.
        assert!(local.should_yield(at(now, 250), YIELD_THRESHOLD));
        assert_eq!(calls.get(), 2);
    }

    #[test]
    fn an_unknown_last_input_never_yields() {
        let now = Instant::now();
        let calls = Rc::new(Cell::new(0));
        let mut local = LocalInput::new(FakeSource { last: None, calls });
        assert!(!local.should_yield(now, YIELD_THRESHOLD));
    }

    #[cfg(not(windows))]
    #[test]
    fn off_windows_nothing_yields() {
        let mut local = LocalInput::new(platform());
        assert!(!local.should_yield(Instant::now(), YIELD_THRESHOLD));
    }
}
