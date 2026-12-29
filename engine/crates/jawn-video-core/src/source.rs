//! Where frames come from.
//!
//! A [`Source`] is the front of the frame graph. It reports its shape without
//! consuming a frame, then hands one [`Frame`] at a time until it ends or the
//! graph stops it. The trait is deliberately small so the next slice can put a
//! decoder behind it without changing the plan or the sinks.
//!
//! **The GStreamer file source is not in this module.** The Phase 0 report chose
//! GStreamer as the first codec seam (`docs/video-engine-phase0.md` §6), and the
//! adapter lives in `src/gst.rs`: it implements [`Source`] over a
//! `decodebin`/`appsink` pipeline and is gated by the optional `gst` feature that
//! is **not** in the default build; `gstreamer-rs` and its system libraries
//! arrive only with that feature. This module stays dependency-free.
//!
//! [`TestPatternSource`] is the deterministic source the tests and a first
//! preview use: SMPTE-like bars over a moving grayscale ramp, or one solid
//! colour. It produces exactly the frame count it is given, or runs until the
//! caller stops it.

use std::fmt;

use crate::{Frame, PixelFormat};

/// A rational frame rate, kept as a ratio so 29.97 is exact.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct FrameRate {
    /// Frames per `denominator` seconds.
    pub numerator: u32,
    /// Seconds in the ratio's denominator.
    pub denominator: u32,
}

impl FrameRate {
    /// Build a rate. Both parts must be non-zero: a zero rate has no timeline.
    pub const fn new(numerator: u32, denominator: u32) -> Self {
        assert!(numerator > 0, "frame rate numerator must be non-zero");
        assert!(denominator > 0, "frame rate denominator must be non-zero");
        Self {
            numerator,
            denominator,
        }
    }

    /// A whole-number rate, for example `FrameRate::hz(30)`.
    pub const fn hz(frames_per_second: u32) -> Self {
        Self::new(frames_per_second, 1)
    }

    /// The rate as a floating-point value, for a status line only.
    pub fn as_f64(self) -> f64 {
        f64::from(self.numerator) / f64::from(self.denominator)
    }

    /// The slower of this rate and `max`, keeping the rational form.
    ///
    /// The comparison cross-multiplies, so a rate such as `30000/1001` stays
    /// exact: only the actual frame time decides which rate is slower, never a
    /// rounded floating-point value. An equal rate keeps `self`.
    pub fn capped(self, max: FrameRate) -> FrameRate {
        let self_scaled = u64::from(self.numerator) * u64::from(max.denominator);
        let max_scaled = u64::from(max.numerator) * u64::from(self.denominator);
        if self_scaled <= max_scaled {
            self
        } else {
            max
        }
    }

    /// Frame `frame_index`'s presentation time in nanoseconds.
    ///
    /// The product is taken before the division, so the time of frame *n* is
    /// exactly `n * 1_000_000_000 * denominator / numerator` rather than
    /// *n* times a rounded frame duration. The result saturates at
    /// [`i64::MAX`].
    pub fn frame_duration_ns(self, frame_index: u64) -> i64 {
        let ns = u128::from(frame_index) * 1_000_000_000u128 * u128::from(self.denominator)
            / u128::from(self.numerator);
        i64::try_from(ns).unwrap_or(i64::MAX)
    }

    /// The frame index at or before `pts_ns`.
    ///
    /// This is [`frame_duration_ns`](Self::frame_duration_ns) inverted, rounding
    /// down so a seek lands on the frame already due at that time. A `pts` at or
    /// before zero clamps to index zero; the result saturates at [`u64::MAX`].
    pub fn index_at_pts_ns(self, pts_ns: i64) -> u64 {
        if pts_ns <= 0 {
            return 0;
        }
        let ns = pts_ns as u128;
        let index =
            ns * u128::from(self.numerator) / (1_000_000_000u128 * u128::from(self.denominator));
        u64::try_from(index).unwrap_or(u64::MAX)
    }
}

/// What a source will produce, available before the first frame.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct SourceInfo {
    /// The pixel layout every frame will carry.
    pub format: PixelFormat,
    /// Visible width in pixels.
    pub width: u32,
    /// Visible height in pixels.
    pub height: u32,
    /// The source's frame rate.
    pub fps: FrameRate,
    /// How many frames it will produce, or `None` for an open-ended source.
    pub frame_count: Option<u64>,
}

/// Why a source could not produce a frame.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum SourceError {
    /// The underlying reader failed. The text names the cause; the GStreamer
    /// adapter will put the element's error here.
    Io(String),
    /// The source's configuration cannot produce frames.
    InvalidConfig(String),
}

impl fmt::Display for SourceError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            SourceError::Io(message) => write!(f, "source I/O failed: {message}"),
            SourceError::InvalidConfig(message) => {
                write!(f, "source configuration is invalid: {message}")
            }
        }
    }
}

impl std::error::Error for SourceError {}

/// The front of the frame graph.
///
/// `Ok(None)` means the source ended cleanly. An open-ended source returns
/// `Ok(Some(_))` until the caller stops asking.
pub trait Source {
    /// The wire name, for a status line and a saved plan.
    fn name(&self) -> &'static str;

    /// The next frame, `Ok(None)` at the end, or an error.
    fn next_frame(&mut self) -> Result<Option<Frame>, SourceError>;

    /// The source's shape, without consuming a frame.
    fn describe(&self) -> SourceInfo;

    /// Position the source at `pts_ns` so the next frame is the one due there.
    ///
    /// The trait's default refuses the request: a source that cannot seek (a
    /// live input, a one-shot pipe) keeps its own position. A source that can
    /// seek resets whatever counter it derives its `pts` from, so the frame it
    /// produces next sits at or after the target. A target at or before zero
    /// means the beginning.
    fn seek_to(&mut self, _pts_ns: i64) -> Result<(), SourceError> {
        Err(SourceError::InvalidConfig(
            "this source cannot seek".to_string(),
        ))
    }
}

/// The pattern [`TestPatternSource`] draws.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum TestPattern {
    /// Every pixel the same RGBA colour.
    Solid([u8; 4]),
    /// Seven SMPTE-like vertical bars over a moving grayscale ramp.
    SmpteBars,
}

/// A deterministic synthetic source: no decoder and no file.
///
/// The frame's `pts` is derived from its index and the rational frame rate, so
/// two runs of the same configuration produce byte-identical frames and
/// timestamps. It is the fixture for the source/sink seam and the content of a
/// first loopback preview, not a substitute for a decoder.
#[derive(Clone, Debug)]
pub struct TestPatternSource {
    width: u32,
    height: u32,
    fps: FrameRate,
    frame_count: Option<u64>,
    pattern: TestPattern,
    next_index: u64,
}

/// The classic top row of SMPTE colour bars, left to right.
const BAR_COLOURS: [[u8; 4]; 7] = [
    [255, 255, 255, 255],
    [255, 255, 0, 255],
    [0, 255, 255, 255],
    [0, 255, 0, 255],
    [255, 0, 255, 255],
    [255, 0, 0, 255],
    [0, 0, 255, 255],
];

impl TestPatternSource {
    /// Build a source. `frame_count` is `None` for an open-ended source.
    pub fn new(
        width: u32,
        height: u32,
        fps: FrameRate,
        frame_count: Option<u64>,
        pattern: TestPattern,
    ) -> Self {
        Self {
            width,
            height,
            fps,
            frame_count,
            pattern,
            next_index: 0,
        }
    }

    /// SMPTE-like bars over a moving grayscale ramp.
    pub fn bars(width: u32, height: u32, fps: FrameRate, frame_count: Option<u64>) -> Self {
        Self::new(width, height, fps, frame_count, TestPattern::SmpteBars)
    }

    /// One solid colour on every frame.
    pub fn solid(
        width: u32,
        height: u32,
        fps: FrameRate,
        frame_count: Option<u64>,
        rgba: [u8; 4],
    ) -> Self {
        Self::new(width, height, fps, frame_count, TestPattern::Solid(rgba))
    }

    /// The index the next call to [`Source::next_frame`] will render.
    pub fn next_index(&self) -> u64 {
        self.next_index
    }

    /// Return to the first frame.
    pub fn reset(&mut self) {
        self.next_index = 0;
    }

    fn render(&self, frame_index: u64) -> Frame {
        let mut frame = Frame::new(
            self.width,
            self.height,
            self.fps.frame_duration_ns(frame_index),
        );
        match self.pattern {
            TestPattern::Solid(rgba) => {
                for y in 0..self.height {
                    for x in 0..self.width {
                        frame.set_pixel(x, y, rgba);
                    }
                }
            }
            TestPattern::SmpteBars => self.render_bars(&mut frame, frame_index),
        }
        frame
    }

    fn render_bars(&self, frame: &mut Frame, frame_index: u64) {
        let width = self.width;
        // The top three quarters are the bars; the bottom quarter is a ramp that
        // moves one pixel per frame, so consecutive frames differ even at a
        // still `pts`.
        let bottom = self.height * 3 / 4;
        let sweep = if width == 0 {
            0
        } else {
            (frame_index.wrapping_mul(9) % u64::from(width)) as u32
        };
        for y in 0..self.height {
            if y < bottom {
                for x in 0..width {
                    let bar = ((u64::from(x) * 7) / u64::from(width).max(1)) as usize;
                    frame.set_pixel(x, y, BAR_COLOURS[bar.min(BAR_COLOURS.len() - 1)]);
                }
            } else {
                for x in 0..width {
                    let shifted = ((u64::from(x) + u64::from(sweep)) % u64::from(width)) as u32;
                    let value = ((u64::from(shifted) * 255) / u64::from(width)) as u8;
                    frame.set_pixel(x, y, [value, value, value, 255]);
                }
            }
        }
    }
}

impl Source for TestPatternSource {
    fn name(&self) -> &'static str {
        "test-pattern"
    }

    fn next_frame(&mut self) -> Result<Option<Frame>, SourceError> {
        if let Some(count) = self.frame_count {
            if self.next_index >= count {
                return Ok(None);
            }
        }
        let frame = self.render(self.next_index);
        self.next_index += 1;
        Ok(Some(frame))
    }

    fn describe(&self) -> SourceInfo {
        SourceInfo {
            format: PixelFormat::Rgba8,
            width: self.width,
            height: self.height,
            fps: self.fps,
            frame_count: self.frame_count,
        }
    }

    /// Seek by frame index: the pattern is a pure function of its index, so
    /// there is no decoder to flush.
    fn seek_to(&mut self, pts_ns: i64) -> Result<(), SourceError> {
        self.next_index = self.fps.index_at_pts_ns(pts_ns);
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn describe_reports_the_shape_without_consuming_a_frame() {
        let source = TestPatternSource::bars(4, 4, FrameRate::hz(30), Some(3));
        let info = source.describe();
        assert_eq!(info.format, PixelFormat::Rgba8);
        assert_eq!(info.width, 4);
        assert_eq!(info.height, 4);
        assert_eq!(info.fps, FrameRate::new(30, 1));
        assert_eq!(info.frame_count, Some(3));

        // Asking again still leaves the first frame for next_frame.
        assert_eq!(source.describe(), info);
        assert_eq!(source.next_index(), 0);
    }

    #[test]
    fn the_first_frame_is_the_first_pts_and_the_expected_bars() {
        let mut source = TestPatternSource::bars(4, 4, FrameRate::hz(30), Some(3));
        let frame = source
            .next_frame()
            .expect("no source error")
            .expect("a frame");

        assert_eq!(frame.pts(), 0);
        assert_eq!(frame.width(), 4);
        assert_eq!(frame.height(), 4);
        assert_eq!(frame.stride(), 16);
        assert_eq!(frame.format(), PixelFormat::Rgba8);
        assert_eq!(source.next_index(), 1);

        // x * 7 / 4 selects bars 0, 1, 3, 5 of the seven-colour row.
        assert_eq!(frame.pixel(0, 0), Some([255, 255, 255, 255]));
        assert_eq!(frame.pixel(1, 0), Some([255, 255, 0, 255]));
        assert_eq!(frame.pixel(2, 0), Some([0, 255, 0, 255]));
        assert_eq!(frame.pixel(3, 0), Some([255, 0, 0, 255]));
    }

    #[test]
    fn each_frame_carries_its_index_as_a_pts() {
        let mut source = TestPatternSource::bars(8, 4, FrameRate::hz(30), Some(3));
        let pts: Vec<i64> = (0..3)
            .map(|_| {
                source
                    .next_frame()
                    .expect("no error")
                    .expect("a frame")
                    .pts()
            })
            .collect();
        assert_eq!(pts, vec![0, 33_333_333, 66_666_666]);
    }

    #[test]
    fn a_rational_rate_keeps_its_denominator_exact() {
        // 29.97 = 30000/1001; frame 30 is exactly 1.001 s.
        let rate = FrameRate::new(30_000, 1_001);
        assert_eq!(rate.frame_duration_ns(0), 0);
        assert_eq!(rate.frame_duration_ns(30), 1_001_000_000);
        assert!((rate.as_f64() - 29.970_029_970_029_97).abs() < 1e-9);
    }

    #[test]
    fn a_source_puts_the_rational_rate_into_its_pts() {
        let mut source = TestPatternSource::bars(2, 2, FrameRate::new(30_000, 1_001), Some(31));
        let mut frame = None;
        for _ in 0..31 {
            frame = source.next_frame().expect("no error");
        }
        let frame = frame.expect("a frame");
        assert_eq!(frame.pts(), 1_001_000_000);
        assert_eq!(source.describe().fps.denominator, 1_001);
    }

    #[test]
    fn a_finite_source_ends_after_its_count() {
        let mut source = TestPatternSource::bars(2, 2, FrameRate::hz(24), Some(2));
        assert!(source.next_frame().expect("no error").is_some());
        assert!(source.next_frame().expect("no error").is_some());
        assert!(source.next_frame().expect("no error").is_none());
        // Asking again stays ended rather than restarting.
        assert!(source.next_frame().expect("no error").is_none());
        assert_eq!(source.next_index(), 2);
    }

    #[test]
    fn an_open_ended_source_keeps_producing() {
        let mut source = TestPatternSource::bars(2, 2, FrameRate::hz(24), None);
        for _ in 0..100 {
            assert!(source.next_frame().expect("no error").is_some());
        }
        assert_eq!(source.next_index(), 100);
        assert_eq!(source.describe().frame_count, None);
    }

    #[test]
    fn a_solid_source_fills_every_pixel() {
        let mut source =
            TestPatternSource::solid(3, 2, FrameRate::hz(24), Some(1), [10, 20, 30, 40]);
        let frame = source.next_frame().expect("no error").expect("a frame");
        for y in 0..2 {
            for x in 0..3 {
                assert_eq!(frame.pixel(x, y), Some([10, 20, 30, 40]));
            }
        }
    }

    #[test]
    fn the_ramp_moves_between_frames_and_the_pattern_is_deterministic() {
        let mut first_run = TestPatternSource::bars(8, 4, FrameRate::hz(30), Some(2));
        let mut second_run = TestPatternSource::bars(8, 4, FrameRate::hz(30), Some(2));
        let frame0 = first_run.next_frame().expect("no error").expect("a frame");
        let frame1 = first_run.next_frame().expect("no error").expect("a frame");

        assert_eq!(
            frame0,
            second_run.next_frame().expect("no error").expect("a frame")
        );
        assert_eq!(
            frame1,
            second_run.next_frame().expect("no error").expect("a frame")
        );
        // The bottom row is the moving ramp, so two frames differ there.
        assert_ne!(frame0.row(3), frame1.row(3));
    }

    #[test]
    fn a_seek_lands_on_the_frame_due_at_the_target() {
        let mut source = TestPatternSource::bars(2, 2, FrameRate::hz(30), None);
        source.seek_to(1_000_000_000).expect("the pattern can seek");
        assert_eq!(source.next_index(), 30);
        let frame = source.next_frame().expect("no error").expect("a frame");
        assert_eq!(frame.pts(), 1_000_000_000);
    }

    #[test]
    fn a_seek_before_zero_clamps_to_the_first_frame() {
        let mut source = TestPatternSource::bars(2, 2, FrameRate::hz(30), None);
        source.seek_to(500_000_000).expect("seek forward");
        source.seek_to(-1_000_000_000).expect("seek before zero");
        assert_eq!(source.next_index(), 0);
        let frame = source.next_frame().expect("no error").expect("a frame");
        assert_eq!(frame.pts(), 0);
    }

    #[test]
    fn capped_returns_the_slower_rate_and_keeps_the_ratio_exact() {
        let sixty = FrameRate::hz(60);
        let twenty_four = FrameRate::hz(24);
        assert_eq!(sixty.capped(twenty_four), twenty_four);
        assert_eq!(twenty_four.capped(sixty), twenty_four);
        assert_eq!(twenty_four.capped(twenty_four), twenty_four);

        // 29.97 is slower than a 30 fps cap, so the rational source rate wins.
        let ntsc = FrameRate::new(30_000, 1_001);
        assert_eq!(ntsc.capped(FrameRate::hz(30)), ntsc);
        assert_eq!(ntsc.capped(FrameRate::hz(24)), FrameRate::hz(24));
        // A cap slower than the source still keeps its own rational form.
        assert_eq!(
            FrameRate::hz(60).capped(FrameRate::new(24_000, 1_001)),
            FrameRate::new(24_000, 1_001)
        );
    }

    #[test]
    fn index_at_pts_ns_inverts_the_frame_time() {
        let rate = FrameRate::new(30_000, 1_001);
        assert_eq!(rate.index_at_pts_ns(0), 0);
        assert_eq!(rate.index_at_pts_ns(-1), 0);
        assert_eq!(rate.index_at_pts_ns(1_001_000_001), 30);
    }

    #[test]
    fn reset_returns_to_the_first_frame() {
        let mut source = TestPatternSource::bars(2, 2, FrameRate::hz(30), Some(2));
        let first = source.next_frame().expect("no error").expect("a frame");
        source.next_frame().expect("no error").expect("a frame");
        assert!(source.next_frame().expect("no error").is_none());
        source.reset();
        assert_eq!(
            source.next_frame().expect("no error").expect("a frame"),
            first
        );
    }
}
