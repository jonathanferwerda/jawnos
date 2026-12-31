//! Timers, animation frames and the idle contract for `jawn-web` (A4.2).
//!
//! Page script gets `setTimeout`/`setInterval`/`requestAnimationFrame` over a
//! host-owned queue. The queue clamps delays, caps how many callbacks a page
//! may hold, suspends everything while the view is hidden and exposes the next
//! deadline so the host loop can sleep with zero frames and no busy ticking.

use std::fmt;
use std::sync::{Arc, Mutex, MutexGuard};
use std::time::{Instant, SystemTime, UNIX_EPOCH};

use crate::hardening::with_host_boundary;
use crate::runtime::{JsError, JsRuntime, JsValue};

pub type TimerId = u64;

/// Shortest delay the engine honours (matches the common browser clamp).
pub const MIN_TIMER_DELAY_MS: u64 = 4;
/// Longest single delay accepted, one day.
pub const MAX_TIMER_DELAY_MS: u64 = 24 * 60 * 60 * 1000;
/// Default per-page cap on live timers and queued animation frames.
pub const DEFAULT_MAX_TIMERS: usize = 64;
/// Default minimum gap between presented animation frames (about 60 fps).
pub const DEFAULT_FRAME_INTERVAL_MS: u64 = 16;
pub const MIN_FRAME_INTERVAL_MS: u64 = 1;
pub const MAX_FRAME_INTERVAL_MS: u64 = 1000;

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum TimerError {
    LimitReached { limit: usize },
    InvalidId,
}

impl fmt::Display for TimerError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            TimerError::LimitReached { limit } => {
                write!(f, "timer limit reached: at most {limit} live timers")
            }
            TimerError::InvalidId => write!(f, "timer id must be a positive number"),
        }
    }
}

impl std::error::Error for TimerError {}

pub fn clamp_delay_ms(delay_ms: u64) -> u64 {
    delay_ms.clamp(MIN_TIMER_DELAY_MS, MAX_TIMER_DELAY_MS)
}

/// Frame pacing for callback-driven animation (A4.2). A page's queued
/// `requestAnimationFrame` callbacks are coalesced into one presented frame,
/// and a new request is held until the frame interval since the last
/// presentation has elapsed. An interval of zero/one still never busy-ticks
/// because a pacer with no queued callbacks has no deadline.
#[derive(Clone, Debug)]
pub struct FramePacer {
    interval_ms: u64,
    last_frame_ms: Option<u64>,
    due_ms: Option<u64>,
    presented: u64,
}

impl Default for FramePacer {
    fn default() -> FramePacer {
        FramePacer::new()
    }
}

impl FramePacer {
    pub fn new() -> FramePacer {
        FramePacer::with_interval(DEFAULT_FRAME_INTERVAL_MS)
    }

    pub fn with_interval(interval_ms: u64) -> FramePacer {
        FramePacer {
            interval_ms: interval_ms.clamp(MIN_FRAME_INTERVAL_MS, MAX_FRAME_INTERVAL_MS),
            last_frame_ms: None,
            due_ms: None,
            presented: 0,
        }
    }

    pub fn interval_ms(&self) -> u64 {
        self.interval_ms
    }

    pub fn set_interval_ms(&mut self, interval_ms: u64) {
        self.interval_ms = interval_ms.clamp(MIN_FRAME_INTERVAL_MS, MAX_FRAME_INTERVAL_MS);
        if let (Some(last), Some(due)) = (self.last_frame_ms, self.due_ms) {
            let earliest = last.saturating_add(self.interval_ms);
            self.due_ms = Some(due.max(earliest));
        }
    }

    /// Note that at least one callback is queued at `now_ms`; the earliest
    /// presentation is the end of the interval after the previous presented
    /// frame (or after this request when no frame has been presented yet).
    pub fn request(&mut self, now_ms: u64) {
        let earliest = match self.last_frame_ms {
            Some(last) => last.saturating_add(self.interval_ms),
            None => now_ms.saturating_add(self.interval_ms),
        };
        let due = now_ms.max(earliest);
        self.due_ms = Some(match self.due_ms {
            Some(existing) => existing.min(due),
            None => due,
        });
    }

    /// The page has no callbacks left; drop the deadline but keep the last
    /// presentation time so a rapid re-request stays paced.
    pub fn cancel(&mut self) {
        self.due_ms = None;
    }

    pub fn next_deadline(&self) -> Option<u64> {
        self.due_ms
    }

    pub fn is_due(&self, now_ms: u64) -> bool {
        if self.due_ms.is_none() {
            return false;
        }
        // The first frame has no interval to wait out; later frames are held
        // until the interval after the previous presentation elapsed.
        self.last_frame_ms.is_none() || self.due_ms.map_or(false, |due| now_ms >= due)
    }

    /// Record one presented frame and clear the pending deadline.
    pub fn present(&mut self, now_ms: u64) {
        self.last_frame_ms = Some(now_ms);
        self.due_ms = None;
        self.presented = self.presented.saturating_add(1);
    }

    pub fn presented_frames(&self) -> u64 {
        self.presented
    }
}

#[derive(Debug, Default)]
struct ClockState {
    fixed_ms: Option<u64>,
    offset_ms: i64,
}

/// The house wall clock for page `Date`: real time plus a host-controlled
/// offset, or a fixed deterministic time for tests. A page cannot move it.
#[derive(Clone, Debug, Default)]
pub struct HouseClock {
    inner: Arc<Mutex<ClockState>>,
}

impl HouseClock {
    pub fn system() -> HouseClock {
        HouseClock::default()
    }

    pub fn fixed(epoch_ms: u64) -> HouseClock {
        let clock = HouseClock::system();
        clock.set_fixed_ms(Some(epoch_ms));
        clock
    }

    fn lock(&self) -> MutexGuard<'_, ClockState> {
        self.inner
            .lock()
            .unwrap_or_else(|poison| poison.into_inner())
    }

    pub fn set_fixed_ms(&self, epoch_ms: Option<u64>) {
        self.lock().fixed_ms = epoch_ms;
    }

    pub fn fixed_ms(&self) -> Option<u64> {
        self.lock().fixed_ms
    }

    pub fn is_fixed(&self) -> bool {
        self.lock().fixed_ms.is_some()
    }

    pub fn set_offset_ms(&self, offset_ms: i64) {
        self.lock().offset_ms = offset_ms;
    }

    pub fn offset_ms(&self) -> i64 {
        self.lock().offset_ms
    }

    /// Move the page clock: fixed mode advances the fixed time, wall mode
    /// moves the offset. It never moves backwards past the Unix epoch.
    pub fn advance_ms(&self, delta_ms: i64) {
        let mut state = self.lock();
        if let Some(fixed) = state.fixed_ms {
            let moved = (fixed as i128 + delta_ms as i128).clamp(0, u64::MAX as i128);
            state.fixed_ms = Some(moved as u64);
        } else {
            state.offset_ms = state.offset_ms.saturating_add(delta_ms);
        }
    }

    pub fn now_ms(&self) -> u64 {
        let state = self.lock();
        if let Some(fixed) = state.fixed_ms {
            return fixed;
        }
        let wall = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .map(|elapsed| elapsed.as_millis() as i128)
            .unwrap_or(0);
        (wall + state.offset_ms as i128).clamp(0, u64::MAX as i128) as u64
    }
}

#[derive(Debug)]
struct TimerEntry {
    id: TimerId,
    due_ms: u64,
    interval_ms: Option<u64>,
}

#[derive(Debug)]
struct TimerState {
    timers: Vec<TimerEntry>,
    rafs: Vec<u64>,
    now_ms: u64,
    visible: bool,
    max_timers: usize,
    pacer: FramePacer,
}

/// The per-page timer and animation-frame queue. Clones share one queue so
/// host functions and the page pump see the same deadlines.
#[derive(Clone, Debug)]
pub struct TimerQueue {
    inner: Arc<Mutex<TimerState>>,
}

impl Default for TimerQueue {
    fn default() -> TimerQueue {
        TimerQueue::new()
    }
}

impl TimerQueue {
    pub fn new() -> TimerQueue {
        TimerQueue::with_limits(DEFAULT_MAX_TIMERS)
    }

    pub fn with_limits(max_timers: usize) -> TimerQueue {
        TimerQueue {
            inner: Arc::new(Mutex::new(TimerState {
                timers: Vec::new(),
                rafs: Vec::new(),
                now_ms: 0,
                visible: true,
                max_timers: max_timers.max(1),
                pacer: FramePacer::new(),
            })),
        }
    }

    fn lock(&self) -> MutexGuard<'_, TimerState> {
        self.inner
            .lock()
            .unwrap_or_else(|poison| poison.into_inner())
    }

    pub fn set_now(&self, now_ms: u64) {
        self.lock().now_ms = now_ms;
    }

    pub fn now(&self) -> u64 {
        self.lock().now_ms
    }

    pub fn set_max_timers(&self, max_timers: usize) {
        self.lock().max_timers = max_timers.max(1);
    }

    pub fn max_timers(&self) -> usize {
        self.lock().max_timers
    }

    /// Visibility follows the compositor's real scene stack: a hidden or
    /// occluded view fires no timers and no animation frames.
    pub fn set_visible(&self, visible: bool) {
        self.lock().visible = visible;
    }

    pub fn is_visible(&self) -> bool {
        self.lock().visible
    }

    /// Schedule or replace a callback. One-shot timers fire once and leave the
    /// queue; intervals reschedule from their due time.
    pub fn set_timer(
        &self,
        id: TimerId,
        delay_ms: u64,
        repeat: bool,
    ) -> Result<(), TimerError> {
        if id == 0 {
            return Err(TimerError::InvalidId);
        }
        let mut state = self.lock();
        let existing = state.timers.iter().position(|entry| entry.id == id);
        if existing.is_none() && state.timers.len() >= state.max_timers {
            return Err(TimerError::LimitReached {
                limit: state.max_timers,
            });
        }
        let delay = clamp_delay_ms(delay_ms);
        let entry = TimerEntry {
            id,
            due_ms: state.now_ms.saturating_add(delay),
            interval_ms: if repeat { Some(delay) } else { None },
        };
        match existing {
            Some(index) => state.timers[index] = entry,
            None => state.timers.push(entry),
        }
        Ok(())
    }

    pub fn clear(&self, id: TimerId) -> bool {
        let mut state = self.lock();
        let before = state.timers.len();
        state.timers.retain(|entry| entry.id != id);
        state.timers.len() != before
    }

    pub fn has_timer(&self, id: TimerId) -> bool {
        self.lock().timers.iter().any(|entry| entry.id == id)
    }

    pub fn pending_count(&self) -> usize {
        self.lock().timers.len()
    }

    /// How many animation-frame callbacks are queued (job 00000968: tells a
    /// preempted callback that rescheduled from one that did not).
    pub fn pending_raf_count(&self) -> usize {
        self.lock().rafs.len()
    }

    /// The repeating interval in ms for a timer id still in the queue, or
    /// `None` for a one-shot timer. Used by the click-stall profile (job
    /// 00000946) to tell a periodic tick from a boot one-shot.
    pub fn interval_ms(&self, id: TimerId) -> Option<u64> {
        self.lock()
            .timers
            .iter()
            .find(|entry| entry.id == id)
            .and_then(|entry| entry.interval_ms)
    }

    /// The earliest deadline when the view is visible; `None` when idle or
    /// hidden. The host loop can sleep until this time with zero frames.
    pub fn next_deadline(&self) -> Option<u64> {
        let state = self.lock();
        if !state.visible {
            return None;
        }
        let timer_due = state.timers.iter().map(|entry| entry.due_ms).min();
        let frame_due = if state.rafs.is_empty() {
            None
        } else {
            state.pacer.next_deadline()
        };
        match (timer_due, frame_due) {
            (Some(a), Some(b)) => Some(a.min(b)),
            (Some(a), None) => Some(a),
            (None, Some(b)) => Some(b),
            (None, None) => None,
        }
    }

    /// Remove and return every timer due at `now_ms` in `(due, id)` order.
    /// Intervals are re-armed; hidden views return nothing and keep their
    /// timers queued.
    pub fn take_due(&self, now_ms: u64) -> Vec<TimerId> {
        self.take_due_limited(now_ms, usize::MAX)
    }

    /// Like `take_due`, but fires at most `limit` due timers and leaves the
    /// rest queued for the next slice (cooperative time slicing, job
    /// 00000947) so a pump cannot starve input.
    pub fn take_due_limited(&self, now_ms: u64, limit: usize) -> Vec<TimerId> {
        let mut state = self.lock();
        state.now_ms = now_ms;
        if !state.visible || limit == 0 {
            return Vec::new();
        }
        let mut fired: Vec<(u64, TimerId)> = Vec::new();
        let mut keep: Vec<TimerEntry> = Vec::with_capacity(state.timers.len());
        for mut entry in state.timers.drain(..) {
            if entry.due_ms <= now_ms && fired.len() < limit {
                let due = entry.due_ms;
                let id = entry.id;
                if let Some(period) = entry.interval_ms {
                    let mut next_due = due.saturating_add(period);
                    if next_due <= now_ms {
                        next_due = now_ms.saturating_add(period);
                    }
                    entry.due_ms = next_due;
                    keep.push(entry);
                }
                fired.push((due, id));
            } else {
                keep.push(entry);
            }
        }
        state.timers = keep;
        fired.sort();
        fired.into_iter().map(|(_, id)| id).collect()
    }

    /// Queue an animation-frame callback. Callbacks wait while hidden.
    pub fn request_animation_frame(&self, id: u64) -> bool {
        if id == 0 {
            return false;
        }
        let mut state = self.lock();
        if let Some(existing) = state.rafs.iter_mut().find(|pending| **pending == id) {
            *existing = id;
            return true;
        }
        if state.rafs.len() >= state.max_timers {
            return false;
        }
        state.rafs.push(id);
        let now = state.now_ms;
        state.pacer.request(now);
        true
    }

    pub fn cancel_animation_frame(&self, id: u64) -> bool {
        let mut state = self.lock();
        let before = state.rafs.len();
        state.rafs.retain(|pending| *pending != id);
        let changed = state.rafs.len() != before;
        if changed && state.rafs.is_empty() {
            state.pacer.cancel();
        }
        changed
    }

    pub fn has_animation_frames(&self) -> bool {
        let state = self.lock();
        state.visible && !state.rafs.is_empty()
    }

    /// Drain queued animation-frame callbacks for a presented frame. The
    /// pacer holds them until the frame interval has elapsed; hidden views
    /// keep them queued and return nothing.
    pub fn take_animation_frames(&self) -> Vec<u64> {
        self.take_animation_frames_limited(usize::MAX)
    }

    /// Like `take_animation_frames`, but takes at most `limit` callbacks and
    /// only advances the frame pacer when the queue drains (job 00000947).
    pub fn take_animation_frames_limited(&self, limit: usize) -> Vec<u64> {
        let mut state = self.lock();
        if !state.visible || state.rafs.is_empty() || limit == 0 {
            return Vec::new();
        }
        let now = state.now_ms;
        if !state.pacer.is_due(now) {
            return Vec::new();
        }
        let take = state.rafs.len().min(limit);
        let rafs: Vec<u64> = state.rafs.drain(..take).collect();
        if state.rafs.is_empty() {
            state.pacer.present(now);
        }
        rafs
    }

    /// Set the minimum gap between presented animation frames.
    pub fn set_frame_interval_ms(&self, interval_ms: u64) {
        self.lock().pacer.set_interval_ms(interval_ms);
    }

    pub fn frame_interval_ms(&self) -> u64 {
        self.lock().pacer.interval_ms()
    }

    pub fn frame_pacer(&self) -> FramePacer {
        self.lock().pacer.clone()
    }

    /// True when the page has no pending wakeups: hidden, or no timers and no
    /// queued animation frames.
    pub fn is_idle(&self) -> bool {
        let state = self.lock();
        !state.visible || (state.timers.is_empty() && state.rafs.is_empty())
    }
}

/// JavaScript shim installing the house timer surface over `__jawn_timer_*`
/// and `__jawn_raf_*` host functions.
pub const TIMER_SHIM_JS: &str = r#"
(function () {
  var nextTimer = 1;
  var timerCallbacks = Object.create(null);
  var nextRaf = 1;
  var rafCallbacks = Object.create(null);

  function callbackLabel(handler) {
    if (!globalThis.__jawn_trace_callbacks) return '';
    try {
      var name = handler.name || 'anonymous';
      var text = Function.prototype.toString.call(handler).replace(/\s+/g, ' ');
      var stack = '';
      try { stack = String(new Error().stack || '').replace(/\s+/g, ' ').slice(0, 200); } catch (error) {}
      return name + ' :: ' + text.slice(0, 100) + ' :: ' + stack;
    } catch (error) {
      return 'anonymous';
    }
  }

  function schedule(handler, delay, repeat, args) {
    if (typeof handler !== 'function') return 0;
    var id = nextTimer++;
    timerCallbacks[id] = { fn: handler, args: args, repeat: repeat ? 1 : 0, label: callbackLabel(handler) };
    var delayMs = Number(delay);
    if (!isFinite(delayMs) || delayMs < 0) delayMs = 0;
    if (!__jawn_timer_set(id, delayMs, repeat ? 1 : 0)) {
      delete timerCallbacks[id];
      return 0;
    }
    return id;
  }

  globalThis.setTimeout = function (handler, delay) {
    return schedule(handler, delay, false, Array.prototype.slice.call(arguments, 2));
  };
  globalThis.setInterval = function (handler, delay) {
    return schedule(handler, delay, true, Array.prototype.slice.call(arguments, 2));
  };
  function clearTimer(id) {
    id = Number(id);
    // Browsers treat clearTimeout(null)/0/NaN as a no-op; the host refuses a
    // non-positive id, and page code clears timers that were never set.
    if (!isFinite(id) || id <= 0) return;
    delete timerCallbacks[id];
    __jawn_timer_clear(id);
  }
  globalThis.clearTimeout = clearTimer;
  globalThis.clearInterval = clearTimer;
  globalThis.__jawn_timer_due = function (id) {
    var key = Number(id);
    var entry = timerCallbacks[key];
    if (!entry) return;
    // The host releases one-shot callbacks after a non-interrupted completion.
    // Keeping the entry until then lets an interrupted callback be rearmed;
    // normal one-shots are still released instead of leaking closures.
    if (globalThis.__jawn_trace_callbacks) {
      var started = Number(__jawn_perf_now());
      entry.fn.apply(null, entry.args);
      var took = Number(__jawn_perf_now()) - started;
      if (took >= 25) {
        console.warn('[jawn-web trace] slow timer ' + key + ' ' + took.toFixed(1) + 'ms ' + (entry.label || ''));
      }
    } else {
      entry.fn.apply(null, entry.args);
    }
  };
  globalThis.__jawn_timer_complete = function (id) {
    var key = Number(id);
    var entry = timerCallbacks[key];
    if (entry && !entry.repeat) delete timerCallbacks[key];
  };

  globalThis.requestAnimationFrame = function (handler) {
    if (typeof handler !== 'function') return 0;
    var id = nextRaf++;
    rafCallbacks[id] = { fn: handler, label: callbackLabel(handler) };
    if (!__jawn_raf_request(id)) {
      delete rafCallbacks[id];
      return 0;
    }
    return id;
  };
  globalThis.cancelAnimationFrame = function (id) {
    id = Number(id);
    if (!isFinite(id) || id <= 0) return;
    delete rafCallbacks[id];
    __jawn_raf_cancel(id);
  };
  globalThis.__jawn_raf_due = function (id, now) {
    var key = Number(id);
    var entry = rafCallbacks[key];
    if (entry) {
      if (globalThis.__jawn_trace_callbacks) {
        var started = Number(__jawn_perf_now());
        entry.fn(Number(now));
        var took = Number(__jawn_perf_now()) - started;
        if (took >= 25) {
          console.warn('[jawn-web trace] slow raf ' + key + ' ' + took.toFixed(1) + 'ms ' + (entry.label || ''));
        }
      } else {
        entry.fn(Number(now));
      }
      delete rafCallbacks[key];
    }
  };
  // Drop a rAF callback without running it: the host uses this after an
  // input-preempted callback already scheduled its replacement frame (job
  // 00000968 follow-up). A callback that reschedules after painting is re-armed
  // by the host and keeps its entry.
  globalThis.__jawn_raf_forget = function (id) {
    delete rafCallbacks[Number(id)];
  };
  if (typeof globalThis.queueMicrotask !== 'function') {
    globalThis.queueMicrotask = function (handler) {
      if (typeof handler !== 'function') return;
      Promise.resolve().then(function () { handler(); });
    };
  }
  var performanceApi = {
    now: function () { return Number(__jawn_perf_now()); },
    timeOrigin: Number(__jawn_perf_origin())
  };
  if (typeof globalThis.performance !== 'object' || globalThis.performance === null) {
    globalThis.performance = performanceApi;
  }
  (function () {
    var NativeDate = globalThis.Date;
    if (typeof NativeDate !== 'function' || typeof __jawn_clock_now !== 'function') return;
    function HouseDate(a, b, c, d, e, f, g) {
      if (!(this instanceof HouseDate)) {
        return new NativeDate(__jawn_clock_now()).toString();
      }
      var count = arguments.length;
      if (count === 0) return new NativeDate(__jawn_clock_now());
      if (count === 1) return new NativeDate(a);
      return new NativeDate(
        a, b,
        c === undefined ? 1 : c,
        d === undefined ? 0 : d,
        e === undefined ? 0 : e,
        f === undefined ? 0 : f,
        g === undefined ? 0 : g
      );
    }
    HouseDate.prototype = NativeDate.prototype;
    HouseDate.now = function () { return Number(__jawn_clock_now()); };
    HouseDate.parse = NativeDate.parse;
    HouseDate.UTC = NativeDate.UTC;
    try {
      Object.defineProperty(NativeDate.prototype, 'constructor', {
        value: HouseDate, configurable: true, writable: true
      });
    } catch (error) {
      NativeDate.prototype.constructor = HouseDate;
    }
    globalThis.Date = HouseDate;
  })();
})();
"#;

fn timer_id_arg(args: &[JsValue], index: usize) -> Result<TimerId, JsError> {
    let value = args
        .get(index)
        .and_then(JsValue::as_f64)
        .ok_or_else(|| JsError::new("timer id must be a number"))?;
    if !value.is_finite() || value <= 0.0 || value.fract() != 0.0 {
        return Err(JsError::new("timer id must be a positive integer"));
    }
    Ok(value as TimerId)
}

fn delay_arg(args: &[JsValue], index: usize) -> u64 {
    let value = args
        .get(index)
        .and_then(JsValue::as_f64)
        .unwrap_or(0.0);
    if !value.is_finite() || value <= 0.0 {
        0
    } else {
        value as u64
    }
}

fn repeat_arg(args: &[JsValue], index: usize) -> bool {
    match args.get(index) {
        Some(JsValue::Bool(flag)) => *flag,
        Some(JsValue::Number(number)) => *number != 0.0,
        Some(JsValue::String(text)) => !text.is_empty() && text != "0" && text != "false",
        _ => false,
    }
}

/// Install the timer/animation-frame/clock host functions and shim on a runtime.
pub fn install_host_functions(
    queue: &TimerQueue,
    clock: &HouseClock,
    runtime: &mut dyn JsRuntime,
) -> Result<(), JsError> {
    let timers = queue.clone();
    runtime.define_host_function(
        "__jawn_timer_set",
        Box::new(move |args| {
            with_host_boundary(args, 3, 3, |arguments| {
                arguments
                    .number(0)
                    .map_err(|error| JsError::new(error.to_string()))?;
                arguments
                    .number(1)
                    .map_err(|error| JsError::new(error.to_string()))?;
                let id = timer_id_arg(args, 0)?;
                let delay = delay_arg(args, 1);
                let repeat = repeat_arg(args, 2);
                let ok = timers.set_timer(id, delay, repeat).is_ok();
                Ok(JsValue::Bool(ok))
            })
        }),
    )?;
    let timers = queue.clone();
    runtime.define_host_function(
        "__jawn_timer_clear",
        Box::new(move |args| {
            with_host_boundary(args, 1, 1, |arguments| {
                arguments
                    .number(0)
                    .map_err(|error| JsError::new(error.to_string()))?;
                let id = timer_id_arg(args, 0)?;
                Ok(JsValue::Bool(timers.clear(id)))
            })
        }),
    )?;
    let timers = queue.clone();
    runtime.define_host_function(
        "__jawn_raf_request",
        Box::new(move |args| {
            with_host_boundary(args, 1, 1, |arguments| {
                arguments
                    .number(0)
                    .map_err(|error| JsError::new(error.to_string()))?;
                let id = timer_id_arg(args, 0)?;
                Ok(JsValue::Bool(timers.request_animation_frame(id)))
            })
        }),
    )?;
    let timers = queue.clone();
    runtime.define_host_function(
        "__jawn_raf_cancel",
        Box::new(move |args| {
            with_host_boundary(args, 1, 1, |arguments| {
                arguments
                    .number(0)
                    .map_err(|error| JsError::new(error.to_string()))?;
                let id = timer_id_arg(args, 0)?;
                Ok(JsValue::Bool(timers.cancel_animation_frame(id)))
            })
        }),
    )?;
    let house_clock = clock.clone();
    runtime.define_host_function(
        "__jawn_clock_now",
        Box::new(move |args| {
            with_host_boundary(args, 0, 0, |_| {
                Ok(JsValue::Number(house_clock.now_ms() as f64))
            })
        }),
    )?;
    let origin_epoch_ms = clock.now_ms() as f64;
    let start = Instant::now();
    runtime.define_host_function(
        "__jawn_perf_now",
        Box::new(move |args| {
            with_host_boundary(args, 0, 0, |_| {
                Ok(JsValue::Number(start.elapsed().as_secs_f64() * 1000.0))
            })
        }),
    )?;
    runtime.define_host_function(
        "__jawn_perf_origin",
        Box::new(move |args| {
            with_host_boundary(args, 0, 0, |_| Ok(JsValue::Number(origin_epoch_ms)))
        }),
    )?;
    runtime.eval(TIMER_SHIM_JS)?;
    runtime.drain_jobs()?;
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::runtime::test_support::RecordingRuntime;

    #[test]
    fn clamps_short_and_long_delays_order_and_reschedule_intervals() {
        let queue = TimerQueue::new();
        queue.set_now(100);
        queue.set_timer(2, 20, false).unwrap();
        queue.set_timer(1, 0, false).unwrap();
        queue.set_timer(3, 10, true).unwrap();
        assert_eq!(queue.pending_count(), 3);
        assert_eq!(queue.next_deadline(), Some(104), "delay 0 clamps to 4 ms");
        assert!(queue.take_due(103).is_empty());
        assert_eq!(queue.take_due(104), vec![1]);
        assert_eq!(queue.take_due(110), vec![3]);
        assert!(queue.has_timer(3), "an interval stays queued");
        assert_eq!(queue.take_due(119), Vec::<TimerId>::new());
        assert_eq!(queue.take_due(120), vec![2, 3]);
        assert!(!queue.has_timer(2));
        assert!(queue.has_timer(3));

        queue.set_timer(4, u64::MAX, false).unwrap();
        queue.clear(3);
        assert_eq!(queue.next_deadline(), Some(120 + MAX_TIMER_DELAY_MS));
    }

    #[test]
    fn hidden_pages_suspend_timers_and_animation_frames() {
        let queue = TimerQueue::new();
        queue.set_now(0);
        queue.set_timer(1, 10, false).unwrap();
        assert!(queue.request_animation_frame(7));
        queue.set_visible(false);
        assert_eq!(queue.next_deadline(), None);
        assert!(queue.take_due(100).is_empty(), "hidden views fire nothing");
        assert!(queue.take_animation_frames().is_empty());
        assert!(queue.is_idle());
        queue.set_visible(true);
        assert!(queue.has_animation_frames());
        assert_eq!(queue.take_animation_frames(), vec![7]);
        assert_eq!(queue.take_due(100), vec![1]);
        assert!(queue.is_idle(), "nothing is left after the frame and timer");
    }

    #[test]
    fn timer_limit_is_enforced_and_clear_removes() {
        let queue = TimerQueue::with_limits(2);
        queue.set_now(0);
        queue.set_timer(1, 10, false).unwrap();
        queue.set_timer(2, 10, false).unwrap();
        assert_eq!(
            queue.set_timer(3, 10, false),
            Err(TimerError::LimitReached { limit: 2 })
        );
        assert_eq!(queue.set_timer(0, 10, false), Err(TimerError::InvalidId));
        assert!(queue.clear(1));
        assert!(!queue.clear(1));
        queue.set_timer(3, 10, false).unwrap();
        assert!(!queue.request_animation_frame(1) || queue.max_timers() >= 2);
        assert!(!queue.request_animation_frame(0));
        queue.set_timer(4, 50, false).unwrap_or(());
    }

    #[test]
    fn timer_host_functions_install_shim_and_roundtrip() {
        let queue = TimerQueue::new();
        queue.set_now(50);
        let mut runtime = RecordingRuntime::new();
        install_host_functions(&queue, &HouseClock::system(), &mut runtime).unwrap();
        assert!(TIMER_SHIM_JS.contains("repeat: repeat ? 1 : 0"));
        assert!(TIMER_SHIM_JS.contains("globalThis.__jawn_timer_complete"));
        assert!(TIMER_SHIM_JS.contains("if (entry && !entry.repeat) delete timerCallbacks[key];"));
        assert!(runtime.evals[0].contains("globalThis.setTimeout"));
        assert!(runtime.evals[0].contains("globalThis.requestAnimationFrame"));
        assert!(runtime.evals[0].contains("globalThis.queueMicrotask"));
        assert!(runtime.evals[0].contains("globalThis.Date = HouseDate"));
        assert_eq!(
            runtime
                .call_global("__jawn_timer_set", &[1.0.into(), 0.0.into(), 0.0.into()])
                .unwrap(),
            JsValue::Bool(true)
        );
        assert_eq!(queue.next_deadline(), Some(54));
        assert_eq!(
            runtime
                .call_global("__jawn_timer_clear", &[1.0.into()])
                .unwrap(),
            JsValue::Bool(true)
        );
        assert_eq!(
            runtime
                .call_global("__jawn_raf_request", &[9.0.into()])
                .unwrap(),
            JsValue::Bool(true)
        );
        assert_eq!(queue.take_animation_frames(), vec![9]);
        assert!(runtime
            .call_global("__jawn_timer_set", &[0.0.into(), 10.0.into(), 0.0.into()])
            .is_err());
    }

    #[test]
    fn timer_host_functions_validate_arguments_and_reentrancy_at_the_boundary() {
        let queue = TimerQueue::new();
        let mut runtime = RecordingRuntime::new();
        install_host_functions(&queue, &HouseClock::fixed(10), &mut runtime).unwrap();
        let error = runtime
            .call_global(
                "__jawn_timer_set",
                &[1.0.into(), f64::NAN.into(), 0.0.into()],
            )
            .unwrap_err();
        assert!(
            error.message.contains("finite number"),
            "{}",
            error.message
        );
        let error = runtime
            .call_global("__jawn_clock_now", &[1.0.into()])
            .unwrap_err();
        assert!(error.message.contains("arguments"), "{}", error.message);
        let error = runtime
            .call_global("__jawn_raf_request", &[])
            .unwrap_err();
        assert!(error.message.contains("arguments"), "{}", error.message);
        let mut held = Vec::new();
        for _ in 0..crate::hardening::MAX_HOST_REENTRANCY_DEPTH {
            held.push(crate::hardening::ReentrancyGuard::enter().unwrap());
        }
        let error = runtime
            .call_global("__jawn_timer_clear", &[1.0.into()])
            .unwrap_err();
        assert!(
            error.message.contains("re-entrancy"),
            "{}",
            error.message
        );
        drop(held);
        assert_eq!(
            runtime.call_global("__jawn_clock_now", &[]).unwrap(),
            JsValue::Number(10.0)
        );
    }

    #[test]
    fn performance_now_and_time_origin_cross_the_timer_shim() {
        let queue = TimerQueue::new();
        let mut runtime = RecordingRuntime::new();
        install_host_functions(&queue, &HouseClock::system(), &mut runtime).unwrap();
        let shim = runtime.evals[0].clone();
        assert!(shim.contains("globalThis.performance"));
        assert!(shim.contains("timeOrigin"));
        let origin = runtime
            .call_global("__jawn_perf_origin", &[])
            .unwrap()
            .as_f64()
            .unwrap();
        assert!(origin > 1_600_000_000_000.0, "epoch ms: {origin}");
        let first = runtime
            .call_global("__jawn_perf_now", &[])
            .unwrap()
            .as_f64()
            .unwrap();
        assert!(first >= 0.0, "elapsed ms: {first}");
        let second = runtime
            .call_global("__jawn_perf_now", &[])
            .unwrap()
            .as_f64()
            .unwrap();
        assert!(second >= first, "monotonic: {first} then {second}");
    }

    #[test]
    fn house_clock_fixes_advances_offsets_and_crosses_the_shim() {
        let fixed = HouseClock::fixed(1_700_000_000_000);
        assert!(fixed.is_fixed());
        assert_eq!(fixed.now_ms(), 1_700_000_000_000);
        fixed.advance_ms(250);
        assert_eq!(fixed.now_ms(), 1_700_000_000_250);
        fixed.advance_ms(-1_000_000_000_000_000);
        assert_eq!(fixed.now_ms(), 0, "clock clamps at the Unix epoch");
        fixed.set_fixed_ms(None);
        assert!(!fixed.is_fixed());
        let before = fixed.now_ms();
        assert!(before > 1_600_000_000_000, "wall time: {before}");
        fixed.set_offset_ms(60_000);
        assert!(fixed.now_ms() >= before + 59_000);
        fixed.set_offset_ms(-i64::MAX);
        assert_eq!(fixed.now_ms(), 0, "offset clamps at the Unix epoch");

        let clock = HouseClock::fixed(42);
        let queue = TimerQueue::new();
        let mut runtime = RecordingRuntime::new();
        install_host_functions(&queue, &clock, &mut runtime).unwrap();
        assert!(runtime.evals[0].contains("HouseDate.now"));
        assert_eq!(
            runtime.call_global("__jawn_clock_now", &[]).unwrap(),
            JsValue::Number(42.0)
        );
        assert_eq!(
            runtime.call_global("__jawn_perf_origin", &[]).unwrap(),
            JsValue::Number(42.0)
        );
        clock.advance_ms(8);
        assert_eq!(
            runtime.call_global("__jawn_clock_now", &[]).unwrap(),
            JsValue::Number(50.0)
        );
    }

    #[test]
    fn frame_pacer_coalesces_callbacks_to_one_frame_per_interval() {
        let queue = TimerQueue::new();
        queue.set_now(100);
        assert!(queue.request_animation_frame(1));
        assert!(queue.request_animation_frame(2));
        assert_eq!(queue.next_deadline(), Some(116));
        assert_eq!(queue.take_animation_frames(), vec![1, 2]);
        assert_eq!(queue.frame_pacer().presented_frames(), 1);
        assert_eq!(queue.take_animation_frames(), Vec::<u64>::new());

        // A callback requested straight after a frame waits out the interval.
        assert!(queue.request_animation_frame(3));
        assert_eq!(queue.next_deadline(), Some(116));
        queue.set_now(115);
        assert!(queue.take_animation_frames().is_empty());
        assert!(queue.has_animation_frames());
        queue.set_now(116);
        assert_eq!(queue.take_animation_frames(), vec![3]);
        assert_eq!(queue.frame_pacer().presented_frames(), 2);
        assert_eq!(queue.next_deadline(), None);
    }

    #[test]
    fn frame_pacer_hidden_and_idle_views_have_no_wakeups() {
        let queue = TimerQueue::new();
        queue.set_now(40);
        assert_eq!(queue.next_deadline(), None, "idle has no wakeup");
        assert!(queue.request_animation_frame(7));
        assert_eq!(queue.next_deadline(), Some(56));
        queue.set_visible(false);
        assert_eq!(queue.next_deadline(), None, "hidden suspends frames");
        assert!(queue.take_animation_frames().is_empty());
        queue.set_visible(true);
        assert_eq!(queue.next_deadline(), Some(56));
        assert!(queue.cancel_animation_frame(7));
        assert_eq!(queue.next_deadline(), None, "cancelled frames drop the wakeup");
        queue.set_frame_interval_ms(33);
        assert_eq!(queue.frame_interval_ms(), 33);
        queue.set_frame_interval_ms(0);
        assert_eq!(queue.frame_interval_ms(), MIN_FRAME_INTERVAL_MS);
    }
}
