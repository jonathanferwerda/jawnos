//! Playback speed: a source wrapper that resamples the picture in time.
//!
//! A speed ramp changes how fast the *content* moves. It cannot be a pixel
//! effect: by the time a frame reaches the effect chain it is already on the
//! output timeline, so holding or repeating it there would just stutter. This
//! module sits in front of the decoder instead. It maps each output frame to a
//! position on the source timeline (`position = output_index * speed / 100`),
//! pulls the source frames bracketing that position, and emits either the
//! nearest one or a blend of the two. Output frames carry a fresh `pts` on the
//! output timeline, so the worker's existing clock decision paces them
//! normally.
//!
//! **A/V sync.** The speed stage is only wrapped around a **silent** source
//! (`SourceSpec::audio_path` is `None`). A source that carries audio keeps real
//! time: speeding its picture would move it against its own sound, so the
//! engine leaves it alone. The Studio video program (a test pattern, a recorded
//! video take) is the user of this stage; Music playback and any muxed audio
//! path stay at 100.
//!
//! `nearest` repeats the current frame (slow) or drops frames (fast). `blend`
//! averages the two bracketing frames, which smooths a slow ramp and is the
//! honest "frame blend" interpolation. Optical flow (motion-compensated
//! interpolation) is not implemented here; a decoder-level interpolator would
//! be the place for it.

use std::collections::VecDeque;

use crate::source::{Source, SourceError, SourceInfo};
use crate::timeline::{blend_frames_mode, BlendMode};
use crate::Frame;

/// The slowest speed a plan may name, in percent.
pub const MIN_SPEED: u16 = 10;
/// The fastest speed a plan may name, in percent.
pub const MAX_SPEED: u16 = 400;
/// Real time.
pub const DEFAULT_SPEED: u16 = 100;

/// How a speed change fills the gap between two source frames.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub enum TimeMode {
    /// Repeat the nearest source frame; good for a fast-forward.
    #[default]
    Nearest,
    /// Average the two frames around the mapped position.
    Blend,
}

impl TimeMode {
    /// Parse the plan's wire name.
    pub fn from_wire(name: &str) -> Option<Self> {
        match name {
            "nearest" => Some(TimeMode::Nearest),
            "blend" | "frame_blend" => Some(TimeMode::Blend),
            _ => None,
        }
    }

    /// The wire name.
    pub const fn as_str(self) -> &'static str {
        match self {
            TimeMode::Nearest => "nearest",
            TimeMode::Blend => "blend",
        }
    }
}

/// A resolved speed stage.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct TimePlan {
    /// Percent of real time (`10..=400`, `100` is unchanged).
    pub speed: u16,
    /// Nearest frame or a blend of the two around the mapped time.
    pub mode: TimeMode,
}

impl Default for TimePlan {
    fn default() -> Self {
        Self {
            speed: DEFAULT_SPEED,
            mode: TimeMode::Nearest,
        }
    }
}

impl TimePlan {
    /// Build a stage, clamping the speed to `10..=400`.
    pub fn new(speed: u16, mode: TimeMode) -> Self {
        Self {
            speed: speed.clamp(MIN_SPEED, MAX_SPEED),
            mode,
        }
    }

    /// True when the stage changes nothing.
    pub fn is_identity(&self) -> bool {
        self.speed == DEFAULT_SPEED
    }
}

/// A [`Source`] that resamples another source in time.
pub struct RetimedSource {
    inner: Box<dyn Source>,
    info: SourceInfo,
    plan: TimePlan,
    output_index: u64,
    buffer: VecDeque<Frame>,
    /// The source index of `buffer.front()`.
    base_index: u64,
    /// The next source index to pull.
    source_index: u64,
    ended: bool,
}

impl RetimedSource {
    /// Wrap `inner` with `plan`. A speed of 100 is a pass-through in effect,
    /// though the wrapper still normalises the output timeline.
    pub fn new(inner: Box<dyn Source>, plan: TimePlan) -> Self {
        let info = inner.describe();
        Self {
            inner,
            info,
            plan,
            output_index: 0,
            buffer: VecDeque::new(),
            base_index: 0,
            source_index: 0,
            ended: false,
        }
    }

    /// Pull source frames until `pull_to` is buffered (or the source ends),
    /// then drop frames older than `keep_from`.
    fn ensure(&mut self, keep_from: u64, pull_to: u64) -> Result<(), SourceError> {
        while self.source_index <= pull_to && !self.ended {
            match self.inner.next_frame()? {
                Some(mut frame) => {
                    // The source's own pts is on its timeline; the wrapper
                    // assigns the output pts, so keep the frames ordered by
                    // pulling index but carry the source pts for nothing else.
                    frame.set_pts(self.info.fps.frame_duration_ns(self.source_index));
                    self.buffer.push_back(frame);
                    self.source_index += 1;
                }
                None => self.ended = true,
            }
        }
        while self.base_index < keep_from {
            if self.buffer.pop_front().is_some() {
                self.base_index += 1;
            } else {
                break;
            }
        }
        Ok(())
    }

    fn frame_at(&self, index: u64) -> Option<&Frame> {
        if index < self.base_index {
            return None;
        }
        self.buffer.get((index - self.base_index) as usize)
    }

    /// The number of output frames a known source produces at this speed.
    fn output_count(&self, source_frames: u64) -> u64 {
        if source_frames == 0 {
            return 0;
        }
        let scaled = u128::from(source_frames) * 100;
        let speed = u128::from(self.plan.speed.max(1));
        u64::try_from((scaled + speed - 1) / speed).unwrap_or(u64::MAX)
    }
}

impl Source for RetimedSource {
    fn name(&self) -> &'static str {
        self.inner.name()
    }

    fn next_frame(&mut self) -> Result<Option<Frame>, SourceError> {
        let position =
            self.output_index as f64 * f64::from(self.plan.speed) / f64::from(DEFAULT_SPEED);
        let nearest = position.floor() as u64;
        if let Some(count) = self.info.frame_count {
            if nearest >= count {
                return Ok(None);
            }
        }
        let pull_to = match self.plan.mode {
            TimeMode::Nearest => nearest,
            TimeMode::Blend => nearest.saturating_add(1),
        };
        self.ensure(nearest, pull_to)?;

        let mut output = match self.plan.mode {
            TimeMode::Nearest => match self.frame_at(nearest) {
                Some(frame) => frame.clone(),
                None => return Ok(None),
            },
            TimeMode::Blend => {
                let first = match self.frame_at(nearest) {
                    Some(frame) => frame.clone(),
                    None => return Ok(None),
                };
                let second = self
                    .frame_at(nearest + 1)
                    .cloned()
                    .unwrap_or_else(|| first.clone());
                let fraction = position - position.floor();
                let weight = (fraction * 255.0).round().clamp(0.0, 255.0) as u8;
                blend_frames_mode(&first, &second, weight, BlendMode::Normal)
            }
        };
        output.set_pts(self.info.fps.frame_duration_ns(self.output_index));
        self.output_index = self.output_index.saturating_add(1);
        Ok(Some(output))
    }

    fn describe(&self) -> SourceInfo {
        SourceInfo {
            frame_count: self.info.frame_count.map(|count| self.output_count(count)),
            ..self.info
        }
    }

    fn seek_to(&mut self, pts_ns: i64) -> Result<(), SourceError> {
        // The output timeline is the retimed one, so a seek there maps back to
        // the source timeline before it reaches the decoder.
        let source_pts =
            (pts_ns as f64 * f64::from(self.plan.speed) / f64::from(DEFAULT_SPEED)) as i64;
        self.inner.seek_to(source_pts)?;
        self.buffer.clear();
        self.base_index = 0;
        self.source_index = 0;
        self.ended = false;
        self.output_index = self.info.fps.index_at_pts_ns(pts_ns);
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::source::{FrameRate, TestPatternSource};

    fn source(frames: u64) -> Box<dyn Source> {
        Box::new(TestPatternSource::bars(
            4,
            3,
            FrameRate::hz(10),
            Some(frames),
        ))
    }

    fn collect(source: &mut dyn Source) -> Vec<Frame> {
        let mut frames = Vec::new();
        while let Some(frame) = source.next_frame().expect("a frame") {
            frames.push(frame);
        }
        frames
    }

    #[test]
    fn speed_100_is_the_identity() {
        let mut plain = source(6);
        let expected = collect(plain.as_mut());
        let mut retimed = RetimedSource::new(source(6), TimePlan::default());
        let got = collect(&mut retimed);
        assert_eq!(got.len(), expected.len());
        for (got, expected) in got.iter().zip(expected.iter()) {
            assert_eq!(got.pixel(0, 0), expected.pixel(0, 0));
            assert_eq!(got.pts(), expected.pts());
        }
    }

    #[test]
    fn slow_motion_repeats_frames_and_lengthens_the_timeline() {
        let mut retimed = RetimedSource::new(source(10), TimePlan::new(50, TimeMode::Nearest));
        assert_eq!(retimed.describe().frame_count, Some(20));
        let frames = collect(&mut retimed);
        assert_eq!(frames.len(), 20);
        assert_eq!(frames[0].pts(), 0);
        assert_eq!(frames[1].pts(), 100_000_000);
        // 50% speed repeats each source frame twice (nearest).
        assert_eq!(frames[0].data(), frames[1].data());
        assert_ne!(frames[1].data(), frames[2].data());
    }

    #[test]
    fn fast_motion_drops_frames_and_shortens_the_timeline() {
        let mut plain = source(10);
        let expected = collect(plain.as_mut());
        let mut retimed = RetimedSource::new(source(10), TimePlan::new(200, TimeMode::Nearest));
        assert_eq!(retimed.describe().frame_count, Some(5));
        let frames = collect(&mut retimed);
        assert_eq!(frames.len(), 5);
        for (index, frame) in frames.iter().enumerate() {
            assert_eq!(frame.pixel(0, 0), expected[index * 2].pixel(0, 0));
        }
    }

    #[test]
    fn frame_blend_inserts_a_between_frame_at_half_speed() {
        let mut retimed = RetimedSource::new(source(4), TimePlan::new(50, TimeMode::Blend));
        let frames = collect(&mut retimed);
        assert_eq!(frames.len(), 8);
        // Output 1 is halfway between source frames 0 and 1.
        let first = frames[0].pixel(0, 0).unwrap();
        let second = frames[2].pixel(0, 0).unwrap();
        let between = frames[1].pixel(0, 0).unwrap();
        for channel in 0..3 {
            let low = first[channel].min(second[channel]) as i32;
            let high = first[channel].max(second[channel]) as i32;
            let value = between[channel] as i32;
            assert!(
                value >= low - 1 && value <= high + 1,
                "blended channel {channel} {value} is outside {low}..{high}"
            );
        }
        assert_eq!(frames[1].pts(), 100_000_000);
    }

    #[test]
    fn a_one_frame_source_survives_every_speed() {
        for speed in [MIN_SPEED, 50, 100, 200, MAX_SPEED] {
            for mode in [TimeMode::Nearest, TimeMode::Blend] {
                let mut retimed = RetimedSource::new(source(1), TimePlan::new(speed, mode));
                let frames = collect(&mut retimed);
                assert!(!frames.is_empty(), "speed {speed} mode {mode:?}");
                assert_eq!(frames[0].width(), 4);
                assert_eq!(frames[0].height(), 3);
            }
        }
    }
}
