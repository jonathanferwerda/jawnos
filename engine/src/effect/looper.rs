//! The `loop` pedal: a native performance looper.
//!
//! ```text
//! in ──► dry ───────────────────────────────► out
//!   │                                          ▲
//!   └─► record buffer ──► loop × level ────────┘
//! ```
//!
//! The buffer is mono, like every insert in the engine's chain, and holds up to
//! three minutes at the engine's own rate. It is allocated in
//! [`prepare`](Effect::prepare), never in [`process`](Effect::process), because
//! the audio thread has one block between deadlines.
//!
//! The Record / Play / Stop transport is not a knob: the socket's `loop`
//! command turns a word into a [`command`](Loop::set) code, and the page sends
//! the next loop's `length` and `delay` in seconds with it. The length is the
//! bar count the page resolved against the song's tempo; the delay is the wait
//! for the next bar line. The engine converts both at its own sample rate, so
//! the page and the engine agree on the musical length without sharing a clock.
//!
//! # The honest approximation
//!
//! * Starting on the page's bar line and starting on the engine's are two
//!   different clocks: the delay is measured when the command is applied, so a
//!   loop can sit a few milliseconds behind the click. The loop's length is
//!   exact, so the offset does not grow.
//! * A bar count longer than three minutes stops at the buffer's end, exactly
//!   as the browser's pedal does.
//! * An overdub adds the input at 0.75 and hard-clamps the stored sample to
//!   -1..1. Repeated layers therefore pack rather than wrap.
//! * The loop's audio lives in this process, not in the song. A new take, a
//!   seek or a reset leaves an empty buffer; the pedal's `length` and `level`
//!   are the only parts the plan restores.
//! * The engine's insert chain is mono, so a native loop is one channel where
//!   the browser can keep a stereo one.

use super::{one_pole, Effect, SMOOTH_SECONDS};

/// The longest loop the buffer holds, in seconds.
pub const MAX_SECONDS: f32 = 180.0;
/// The longest wait for a bar line the socket will pass on, in seconds. Twelve
/// is a bar at 20 BPM in 4/4; a minute is generous and still bounded.
pub const MAX_DELAY_SECONDS: f32 = 60.0;

/// Added input level for one overdub layer.
const DUB_GAIN: f32 = 0.75;

/// The codes the socket sends as `loop.command`. They are wire codes, not a
/// control travel: the page's pedal chooses one per footswitch press.
pub const CMD_RECORD: f32 = 1.0;
pub const CMD_FINISH: f32 = 2.0;
pub const CMD_STOP: f32 = 3.0;
pub const CMD_PLAY: f32 = 4.0;
pub const CMD_DUB: f32 = 5.0;
pub const CMD_CLEAR: f32 = 6.0;
pub const CMD_CANCEL: f32 = 7.0;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum State {
    Empty,
    Armed,
    Recording,
    Playing,
    Overdubbing,
    Stopped,
}

#[derive(Debug)]
pub struct Loop {
    rate: u32,
    buffer: Vec<f32>,
    max_frames: usize,
    frames: usize,
    pos: usize,
    write: usize,
    state: State,
    level: f32,
    level_target: f32,
    smooth: f32,
    length_seconds: f32,
    delay_seconds: f32,
    record_frames: usize,
    arm_remaining: usize,
}

impl Loop {
    pub const MAX_SECONDS: f32 = MAX_SECONDS;
    pub const MAX_DELAY_SECONDS: f32 = MAX_DELAY_SECONDS;

    pub fn new(level: f32) -> Self {
        let level = level.clamp(0.0, 1.5);
        Loop {
            rate: 48_000,
            buffer: Vec::new(),
            max_frames: 0,
            frames: 0,
            pos: 0,
            write: 0,
            state: State::Empty,
            level,
            level_target: level,
            smooth: 0.0,
            length_seconds: 0.0,
            delay_seconds: 0.0,
            record_frames: 0,
            arm_remaining: 0,
        }
    }

    /// The command word's action. A value the socket did not send is ignored;
    /// the [`set`](Effect::set) return value already told the caller the name
    /// was recognised.
    fn command(&mut self, code: f32) {
        let code = code.round();
        if code == CMD_RECORD {
            self.record();
        } else if code == CMD_FINISH {
            self.finish();
        } else if code == CMD_STOP {
            self.stop();
        } else if code == CMD_PLAY {
            self.play();
        } else if code == CMD_DUB {
            self.dub();
        } else if code == CMD_CLEAR {
            self.clear();
        } else if code == CMD_CANCEL {
            self.cancel();
        }
    }

    fn record(&mut self) {
        self.frames = 0;
        self.pos = 0;
        self.write = 0;
        self.record_frames = if self.length_seconds > 0.0 {
            ((self.length_seconds * self.rate as f32).round() as usize).min(self.max_frames)
        } else {
            0
        };
        let delay = (self.delay_seconds.max(0.0) * self.rate as f32).round() as usize;
        if delay > 0 {
            self.arm_remaining = delay;
            self.state = State::Armed;
        } else {
            self.arm_remaining = 0;
            self.begin();
        }
    }

    fn begin(&mut self) {
        self.state = State::Recording;
        self.write = 0;
        self.frames = 0;
        self.pos = 0;
    }

    fn finish(&mut self) {
        self.arm_remaining = 0;
        match self.state {
            State::Recording if self.write > 0 => {
                self.frames = self.write;
                self.pos = 0;
                self.state = State::Playing;
            }
            State::Recording => {
                self.frames = 0;
                self.state = State::Empty;
            }
            State::Armed => {
                self.state = if self.frames > 0 {
                    State::Stopped
                } else {
                    State::Empty
                };
            }
            State::Overdubbing => self.state = State::Playing,
            _ => {}
        }
    }

    fn stop(&mut self) {
        self.arm_remaining = 0;
        match self.state {
            State::Recording => {
                self.frames = self.write;
                self.write = 0;
                self.pos = 0;
                self.state = if self.frames > 0 {
                    State::Stopped
                } else {
                    State::Empty
                };
            }
            State::Playing | State::Overdubbing | State::Armed => {
                self.pos = 0;
                self.state = if self.frames > 0 {
                    State::Stopped
                } else {
                    State::Empty
                };
            }
            _ => {}
        }
    }

    fn play(&mut self) {
        if self.frames > 0 {
            self.pos = 0;
            self.state = State::Playing;
        }
    }

    fn dub(&mut self) {
        if self.frames > 0 {
            if self.state != State::Playing && self.state != State::Overdubbing {
                self.pos = 0;
            }
            self.state = State::Overdubbing;
        }
    }

    fn cancel(&mut self) {
        self.arm_remaining = 0;
        self.write = 0;
        self.pos = 0;
        self.state = if self.frames > 0 {
            State::Stopped
        } else {
            State::Empty
        };
    }

    fn clear(&mut self) {
        self.frames = 0;
        self.write = 0;
        self.pos = 0;
        self.record_frames = 0;
        self.arm_remaining = 0;
        self.state = State::Empty;
    }
}

impl Effect for Loop {
    fn prepare(&mut self, rate: u32, _max_frames: usize) {
        self.rate = rate.max(1);
        self.max_frames = (MAX_SECONDS * self.rate as f32).round() as usize;
        self.buffer = vec![0.0; self.max_frames.max(1)];
        self.smooth = one_pole(SMOOTH_SECONDS, self.rate) as f32;
        self.reset();
    }

    fn process(&mut self, block: &mut [f32]) {
        if self.buffer.is_empty() {
            return;
        }
        let smooth = self.smooth;
        let max_frames = self.max_frames;
        for sample in block.iter_mut() {
            self.level += (self.level_target - self.level) * smooth;
            let dry = *sample;
            let mut out = dry;
            if self.arm_remaining > 0 {
                self.arm_remaining -= 1;
                if self.arm_remaining == 0 {
                    self.begin();
                }
            }
            if self.arm_remaining == 0 {
                match self.state {
                    State::Recording => {
                        if self.write < max_frames {
                            self.buffer[self.write] = dry;
                            self.write += 1;
                        }
                        if self.record_frames > 0 && self.write >= self.record_frames {
                            self.frames = self.record_frames;
                            self.write = self.record_frames;
                            self.pos = 0;
                            self.state = State::Playing;
                        } else if self.record_frames == 0 && self.write >= max_frames {
                            self.frames = max_frames;
                            self.write = max_frames;
                            self.pos = 0;
                            self.state = State::Playing;
                        }
                    }
                    State::Playing | State::Overdubbing => {
                        if self.frames > 0 {
                            let p = self.pos;
                            let looped = self.buffer[p];
                            out = dry + looped * self.level;
                            if self.state == State::Overdubbing {
                                self.buffer[p] = (looped + dry * DUB_GAIN).clamp(-1.0, 1.0);
                            }
                            self.pos = (p + 1) % self.frames;
                        }
                    }
                    _ => {}
                }
            }
            *sample = out;
        }
    }

    fn reset(&mut self) {
        self.frames = 0;
        self.pos = 0;
        self.write = 0;
        self.record_frames = 0;
        self.arm_remaining = 0;
        self.state = State::Empty;
        self.level = self.level_target;
    }

    fn set(&mut self, name: &str, value: f32) -> bool {
        match name {
            "level" => {
                if value.is_finite() {
                    self.level_target = value.clamp(0.0, 1.5);
                }
                true
            }
            "length" => {
                if value.is_finite() {
                    self.length_seconds = value.clamp(0.0, MAX_SECONDS);
                }
                true
            }
            "delay" => {
                if value.is_finite() {
                    self.delay_seconds = value.clamp(0.0, MAX_DELAY_SECONDS);
                }
                true
            }
            "command" => {
                if value.is_finite() {
                    self.command(value);
                }
                true
            }
            _ => false,
        }
    }

    fn name(&self) -> &'static str {
        "loop"
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    const RATE: u32 = 48_000;

    fn effect_at(level: f32) -> Loop {
        let mut effect = Loop::new(level);
        effect.prepare(RATE, 128);
        effect
    }

    fn effect() -> Loop {
        effect_at(0.8)
    }

    fn run(effect: &mut Loop, input: f32, frames: usize) -> f32 {
        let mut last = 0.0;
        let mut left = frames;
        while left > 0 {
            let count = left.min(128);
            let mut block = vec![input; count];
            effect.process(&mut block);
            last = block[count - 1];
            left -= count;
        }
        last
    }

    #[test]
    fn buffer_is_three_minutes_at_the_rate() {
        let effect = effect();
        assert_eq!(effect.max_frames, (MAX_SECONDS * RATE as f32) as usize);
        assert_eq!(effect.max_frames, 180 * RATE as usize);
    }

    #[test]
    fn free_recording_plays_after_finish() {
        let mut effect = effect_at(0.5);
        assert!(effect.set("length", 0.0));
        assert!(effect.set("delay", 0.0));
        assert!(effect.set("command", CMD_RECORD));
        let last = run(&mut effect, 0.25, RATE as usize);
        assert_eq!(last, 0.25, "recording passes the dry signal");
        assert_eq!(effect.state, State::Recording);
        assert!(effect.set("command", CMD_FINISH));
        assert_eq!(effect.state, State::Playing);
        assert_eq!(effect.frames, RATE as usize);
        assert!((run(&mut effect, 0.25, 1) - 0.375).abs() < 1e-6);
    }

    #[test]
    fn bar_counted_recording_closes_itself() {
        let mut effect = effect();
        assert!(effect.set("level", 0.0));
        assert!(effect.set("length", 1.0));
        assert!(effect.set("command", CMD_RECORD));
        assert_eq!(effect.record_frames, RATE as usize);
        run(&mut effect, 0.2, RATE as usize);
        assert_eq!(effect.state, State::Playing);
        assert_eq!(effect.frames, RATE as usize);
    }

    #[test]
    fn a_long_bar_count_stops_at_three_minutes() {
        let mut effect = effect();
        assert!(effect.set("length", 10_000.0));
        assert!(effect.set("command", CMD_RECORD));
        assert_eq!(effect.record_frames, effect.max_frames);
    }

    #[test]
    fn armed_waits_before_recording() {
        let mut effect = effect();
        assert!(effect.set("length", 1.0));
        assert!(effect.set("delay", 0.1));
        assert!(effect.set("command", CMD_RECORD));
        assert_eq!(effect.state, State::Armed);
        run(&mut effect, 0.2, (RATE / 20) as usize);
        assert_eq!(effect.state, State::Armed);
        run(&mut effect, 0.2, (RATE / 20 + 2) as usize);
        assert_eq!(effect.state, State::Recording);
    }

    #[test]
    fn stop_and_play_keep_the_buffer() {
        let mut effect = effect_at(0.5);
        assert!(effect.set("length", 1.0));
        assert!(effect.set("command", CMD_RECORD));
        run(&mut effect, 0.25, RATE as usize);
        assert_eq!(effect.state, State::Playing);
        assert!(effect.set("command", CMD_STOP));
        assert_eq!(effect.state, State::Stopped);
        assert_eq!(effect.frames, RATE as usize);
        assert!((run(&mut effect, 0.1, 1) - 0.1).abs() < 1e-6);
        assert!(effect.set("command", CMD_PLAY));
        assert_eq!(effect.state, State::Playing);
        assert!((run(&mut effect, 0.1, 1) - 0.225).abs() < 1e-6);
    }

    #[test]
    fn overdub_adds_to_the_buffer() {
        let mut effect = effect_at(0.5);
        assert!(effect.set("length", 1.0));
        assert!(effect.set("command", CMD_RECORD));
        run(&mut effect, 0.2, RATE as usize);
        assert!(effect.set("command", CMD_DUB));
        assert_eq!(effect.state, State::Overdubbing);
        run(&mut effect, 0.4, 128);
        assert!(effect.set("command", CMD_STOP));
        assert!(effect.set("command", CMD_PLAY));
        assert!((run(&mut effect, 0.0, 1) - 0.25).abs() < 1e-6);
    }

    #[test]
    fn clear_frees_the_take() {
        let mut effect = effect();
        assert!(effect.set("command", CMD_RECORD));
        run(&mut effect, 0.2, 128);
        assert!(effect.set("command", CMD_CLEAR));
        assert_eq!(effect.state, State::Empty);
        assert_eq!(effect.frames, 0);
        assert_eq!(run(&mut effect, 0.3, 1), 0.3);
    }

    #[test]
    fn level_is_smoothed_and_clamped() {
        let mut effect = effect();
        assert!(effect.set("level", 99.0));
        assert_eq!(effect.level_target, 1.5);
        assert!(effect.set("level", -2.0));
        assert_eq!(effect.level_target, 0.0);
        assert!(!effect.set("unknown", 1.0));
    }
}
