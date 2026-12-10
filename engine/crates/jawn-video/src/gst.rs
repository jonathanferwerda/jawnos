//! A GStreamer-backed file source.
//!
//! Phase 0 chose GStreamer as the first codec seam (`docs/video-engine.md` §3.1).
//! This module is that seam: `filesrc ! decodebin ! videoconvert ! RGBA !
//! appsink`, pulled one [`Frame`] at a time. It links the system GStreamer
//! libraries through `gstreamer-rs`, so it lives behind the optional, non-default
//! `gst` feature; the default build never sees this file or its dependencies.
//!
//! The ffmpeg-subprocess source ([`crate::FfmpegSource`]) remains the runtime
//! fallback when GStreamer is not installed or a plugin is missing.
//!
//! `gst::init()` is idempotent and safe from any thread, so [`GstSource::new`]
//! and [`GstSource::probe`] initialize it themselves. The source is not
//! `Send`-dependent: one pipeline belongs to the thread that built it.

use std::path::{Path, PathBuf};

use gstreamer as gst;
use gstreamer_app::AppSink;
use gstreamer_pbutils::Discoverer;
use gstreamer_video::{VideoFormat, VideoInfo};

use gst::prelude::*;

use crate::source::{FrameRate, Source, SourceError, SourceInfo};
use crate::{Frame, PixelFormat, BYTES_PER_PIXEL};

/// How long `next_frame` waits for a sample before calling the pipeline stalled.
const PULL_TIMEOUT: gst::ClockTime = gst::ClockTime::from_seconds(10);

/// How long a forced preroll (see `seek_to`) may take before the seek retry.
const PREROLL_TIMEOUT: gst::ClockTime = gst::ClockTime::from_seconds(10);

/// How long the discoverer may spend probing a file.
const DISCOVER_TIMEOUT: gst::ClockTime = gst::ClockTime::from_seconds(10);

/// The decode shape. `location` is set on the named `filesrc` after launch, so
/// a path with spaces, quotes or backslashes never has to be escaped into the
/// description.
const PIPELINE: &str = "filesrc name=src ! decodebin ! videoconvert \
     ! video/x-raw,format=RGBA ! appsink name=sink max-buffers=1 sync=false";

/// Decodes any container GStreamer can demux into RGBA [`Frame`]s.
///
/// The decode shape is fixed at construction: the caller gives the width,
/// height and frame rate, usually from [`GstSource::probe`]. The source is
/// open-ended in the [`Source`] sense (`frame_count: None`); the file's end
/// returns `Ok(None)`. A frame's `pts` is its buffer's real presentation
/// time, falling back to the index-derived time only when the buffer's `pts`
/// is undefined (`NONE`).
///
/// A seek is a flushing `KEY_UNIT` seek on the pipeline, so the pipeline
/// lands on the keyframe at or before the target and may deliver that
/// keyframe (and the frames after it, still before the target) first.
/// [`Source::next_frame`] discards every pulled frame whose `pts` is before
/// the seek target and returns the first frame at or after it; a frame
/// exactly at the target is kept. Reaching the end of the stream while still
/// discarding returns `Ok(None)`. Dropping the source sets the pipeline to
/// `NULL`, which stops every element and its threads.
pub struct GstSource {
    pipeline: gst::Pipeline,
    appsink: AppSink,
    width: u32,
    height: u32,
    fps: FrameRate,
    /// Count of pulled frames, seeded by a seek, used only to synthesize a
    /// `pts` for a buffer whose own `pts` is undefined.
    index: u64,
    /// Set by a seek, cleared by the first kept frame: while it is set,
    /// frames pulled with a `pts` before it are discarded.
    seek_target: Option<i64>,
    finished: bool,
}

impl GstSource {
    /// Build the pipeline for `path`, forcing RGBA output at the given shape.
    ///
    /// A zero width or height, or dimensions whose frame size overflows the
    /// address space, is [`SourceError::InvalidConfig`] and is rejected before
    /// GStreamer is touched. A missing element or plugin is reported by
    /// `set_state` or by the first [`Source::next_frame`].
    pub fn new(
        path: impl Into<PathBuf>,
        width: u32,
        height: u32,
        fps: FrameRate,
    ) -> Result<Self, SourceError> {
        validate_shape(width, height)?;
        let path = path.into();

        gst::init().map_err(|error| {
            SourceError::Io(format!("could not initialize GStreamer: {error}"))
        })?;

        let element = gst::parse::launch(PIPELINE).map_err(|error| {
            SourceError::InvalidConfig(format!(
                "could not build the GStreamer pipeline: {error}"
            ))
        })?;
        let pipeline = element.downcast::<gst::Pipeline>().map_err(|_| {
            SourceError::InvalidConfig(
                "the GStreamer description did not produce a pipeline".to_string(),
            )
        })?;

        let filesrc = pipeline.by_name("src").ok_or_else(|| {
            SourceError::InvalidConfig("the GStreamer pipeline has no filesrc".to_string())
        })?;
        let location = path.to_string_lossy();
        filesrc.set_property("location", location.as_ref());

        let appsink = pipeline
            .by_name("sink")
            .and_then(|element| element.downcast::<AppSink>().ok())
            .ok_or_else(|| {
                SourceError::InvalidConfig("the GStreamer pipeline has no appsink".to_string())
            })?;

        if let Err(error) = pipeline.set_state(gst::State::Playing) {
            let _ = pipeline.set_state(gst::State::Null);
            return Err(SourceError::Io(format!(
                "GStreamer could not start the pipeline: {error}"
            )));
        }

        Ok(Self {
            pipeline,
            appsink,
            width,
            height,
            fps,
            index: 0,
            seek_target: None,
            finished: false,
        })
    }

    /// Probe the first video stream's width, height and rational frame rate
    /// with `Discoverer`.
    ///
    /// The result is a [`SourceInfo`] with [`PixelFormat::Rgba8`] and
    /// `frame_count: None`, ready to hand to [`GstSource::new`]. A file with no
    /// video stream, an unusable size or no frame rate is
    /// [`SourceError::InvalidConfig`].
    pub fn probe(path: impl AsRef<Path>) -> Result<SourceInfo, SourceError> {
        gst::init().map_err(|error| {
            SourceError::Io(format!("could not initialize GStreamer: {error}"))
        })?;

        let path = path.as_ref();
        let uri = gst::glib::filename_to_uri(path, None).map_err(|error| {
            SourceError::InvalidConfig(format!(
                "cannot make a file URI for {}: {error}",
                path.display()
            ))
        })?;
        let discoverer = Discoverer::new(DISCOVER_TIMEOUT).map_err(|error| {
            SourceError::Io(format!(
                "could not start the GStreamer discoverer: {error}"
            ))
        })?;
        let info = discoverer.discover_uri(uri.as_str()).map_err(|error| {
            SourceError::Io(format!("GStreamer could not probe the file: {error}"))
        })?;

        let streams = info.video_streams();
        let stream = streams.first().ok_or_else(|| {
            SourceError::InvalidConfig(
                "the file has no video stream GStreamer could read".to_string(),
            )
        })?;
        let width = stream.width();
        let height = stream.height();
        if width == 0 || height == 0 {
            return Err(SourceError::InvalidConfig(format!(
                "the video stream reports an unusable size {width}x{height}"
            )));
        }
        let rate = stream.framerate();
        let fps = fraction_to_rate(rate.numer(), rate.denom())?;

        Ok(SourceInfo {
            format: PixelFormat::Rgba8,
            width,
            height,
            fps,
            frame_count: None,
        })
    }

    /// The pipeline's first error message, if one is waiting on its bus.
    fn bus_error(&self) -> Option<SourceError> {
        let bus = self.pipeline.bus()?;
        let message = bus.pop_filtered(&[gst::MessageType::Error])?;
        match message.view() {
            gst::MessageView::Error(error) => Some(SourceError::Io(format!(
                "GStreamer decode failed: {}",
                error.error()
            ))),
            _ => None,
        }
    }
}

impl Source for GstSource {
    fn name(&self) -> &'static str {
        "gst"
    }

    fn next_frame(&mut self) -> Result<Option<Frame>, SourceError> {
        if self.finished {
            return Ok(None);
        }

        // Loop only to discard the frames a `KEY_UNIT` seek lands before the
        // target (see `seek_to`); a normal pull returns on the first pass.
        // Each pull keeps the bounded `PULL_TIMEOUT` wait.
        loop {
            let sample = match self.appsink.try_pull_sample(PULL_TIMEOUT) {
                Some(sample) => sample,
                None if self.appsink.is_eos() => {
                    // EOS before any frame at or after a seek target also
                    // lands here: the source is finished either way.
                    self.finished = true;
                    self.seek_target = None;
                    return Ok(None);
                }
                None => {
                    if let Some(error) = self.bus_error() {
                        self.finished = true;
                        self.seek_target = None;
                        return Err(error);
                    }
                    return Err(SourceError::Io(
                        "timed out waiting for a frame from GStreamer".to_string(),
                    ));
                }
            };

            let buffer = sample.buffer().ok_or_else(|| {
                SourceError::Io("GStreamer produced a sample with no buffer".to_string())
            })?;
            let caps = sample.caps().ok_or_else(|| {
                SourceError::Io("GStreamer produced a sample with no caps".to_string())
            })?;
            let info = VideoInfo::from_caps(caps).map_err(|error| {
                SourceError::Io(format!("GStreamer produced unusable video info: {error}"))
            })?;

            if info.format() != VideoFormat::Rgba {
                return Err(SourceError::Io(format!(
                    "GStreamer produced {:?} where RGBA was requested",
                    info.format()
                )));
            }
            if info.width() != self.width || info.height() != self.height {
                return Err(SourceError::InvalidConfig(format!(
                    "GStreamer decoded {}x{} but the source was built for {}x{}",
                    info.width(),
                    info.height(),
                    self.width,
                    self.height
                )));
            }

            let stride = match info.stride().first() {
                Some(&stride) if stride > 0 => stride as usize,
                _ => {
                    return Err(SourceError::Io(
                        "GStreamer produced a frame with no usable stride".to_string(),
                    ));
                }
            };
            let minimum = self.width as usize * BYTES_PER_PIXEL;
            if stride < minimum {
                return Err(SourceError::Io(format!(
                    "GStreamer produced stride {stride}, smaller than a {minimum}-byte row"
                )));
            }
            let need = stride
                .checked_mul(self.height as usize)
                .ok_or_else(|| SourceError::Io("GStreamer frame size overflowed".to_string()))?;

            let map = buffer.map_readable().map_err(|error| {
                SourceError::Io(format!("could not map the GStreamer buffer: {error}"))
            })?;
            let bytes = map.as_slice();
            if bytes.len() < need {
                return Err(SourceError::Io(format!(
                    "GStreamer gave {} bytes for a {need}-byte frame",
                    bytes.len()
                )));
            }

            // The buffer's real `pts` decides both the frame's timestamp and
            // the seek discard below; the index only supplies a timestamp
            // when the buffer has none, and it counts every pulled frame,
            // kept or discarded, so a fallback stays in stream position.
            let pts = resolve_pts(buffer.pts(), self.fps, self.index);
            self.index += 1;
            if seek_discards(pts, self.seek_target) {
                continue;
            }
            self.seek_target = None;

            let frame =
                Frame::from_rgba(self.width, self.height, stride, pts, bytes[..need].to_vec())
                    .map_err(|error| {
                        SourceError::InvalidConfig(format!(
                            "GStreamer produced an unusable frame: {error}"
                        ))
                    })?;
            return Ok(Some(frame));
        }
    }

    fn describe(&self) -> SourceInfo {
        SourceInfo {
            format: PixelFormat::Rgba8,
            width: self.width,
            height: self.height,
            fps: self.fps,
            frame_count: None,
        }
    }

    /// Flush and seek the pipeline to `pts_ns`.
    ///
    /// `FLUSH` discards the queued samples from the old position and
    /// `KEY_UNIT` lands on the nearest decodable keyframe at or before the
    /// target. That keyframe can be up to a GOP before the target, so the
    /// seek itself is not the landing guarantee: `next_frame` records the
    /// target here and discards pulled frames with a `pts` before it, so the
    /// first frame returned after a seek is the first one at or after the
    /// target (a frame exactly at the target is kept), or `Ok(None)` if the
    /// stream ends first. The frame index is restored to the target so the
    /// synthesized fallback `pts` (for buffers with no `pts` of their own)
    /// follows the seek; a target at or before zero restarts from the
    /// beginning. A seek landing before the freshly built pipeline has
    /// prerolled (straight after construction, before any pull) is refused
    /// by the pipeline, so it is retried once after a forced preroll.
    fn seek_to(&mut self, pts_ns: i64) -> Result<(), SourceError> {
        let target = pts_ns.max(0);
        let position = gst::ClockTime::from_nseconds(target as u64);
        let seek_flags = gst::SeekFlags::FLUSH | gst::SeekFlags::KEY_UNIT;
        if let Err(first_error) = self.pipeline.seek_simple(seek_flags, position) {
            // A freshly built pipeline has not prerolled yet: `new` set it
            // PLAYING asynchronously, so `decodebin` may not have linked (or
            // the sink may not have caps) when a seek lands straight after
            // construction, before any pull, and the seek is refused.
            // Force the preroll -- PAUSED waits for the first buffer, then
            // PLAYING resumes -- and retry the seek exactly once. A source
            // that has already been pulled never takes this path, so the
            // sequential path is untouched.
            let _ = self.pipeline.set_state(gst::State::Paused);
            let _ = self.pipeline.state(PREROLL_TIMEOUT);
            let _ = self.pipeline.set_state(gst::State::Playing);
            let _ = self.pipeline.state(PREROLL_TIMEOUT);
            self.pipeline.seek_simple(seek_flags, position).map_err(|error| {
                SourceError::Io(format!(
                    "GStreamer could not seek: {error} (first attempt: {first_error})"
                ))
            })?;
        }
        self.index = self.fps.index_at_pts_ns(target);
        self.seek_target = Some(target);
        self.finished = false;
        Ok(())
    }
}

impl Drop for GstSource {
    fn drop(&mut self) {
        self.finished = true;
        let _ = self.pipeline.set_state(gst::State::Null);
    }
}

/// Reject a shape GStreamer (or a [`Frame`]) cannot represent.
fn validate_shape(width: u32, height: u32) -> Result<(), SourceError> {
    if width == 0 || height == 0 {
        return Err(SourceError::InvalidConfig(
            "GStreamer source needs a non-zero width and height".to_string(),
        ));
    }
    (width as usize)
        .checked_mul(height as usize)
        .and_then(|pixels| pixels.checked_mul(BYTES_PER_PIXEL))
        .ok_or_else(|| {
            SourceError::InvalidConfig(
                "GStreamer frame dimensions overflow the address space".to_string(),
            )
        })?;
    Ok(())
}

/// Turn a discovered rational frame rate into a [`FrameRate`].
///
/// A zero or negative numerator or denominator has no timeline, so it is
/// rejected rather than passed to [`FrameRate::new`], which asserts.
fn fraction_to_rate(numerator: i32, denominator: i32) -> Result<FrameRate, SourceError> {
    if numerator <= 0 || denominator <= 0 {
        return Err(SourceError::InvalidConfig(format!(
            "the video stream has no usable frame rate ({numerator}/{denominator})"
        )));
    }
    Ok(FrameRate::new(numerator as u32, denominator as u32))
}

/// The `pts` a pulled buffer carries: its real presentation time when the
/// buffer has one, and only then the index-derived fallback.
///
/// `buffer.pts()` is `None` exactly when the buffer's `pts` is the undefined
/// sentinel. A defined value saturates at [`i64::MAX`] rather than wrapping,
/// matching [`FrameRate::frame_duration_ns`].
fn resolve_pts(buffer_pts: Option<gst::ClockTime>, fps: FrameRate, index: u64) -> i64 {
    match buffer_pts {
        Some(pts) => i64::try_from(pts.nseconds()).unwrap_or(i64::MAX),
        None => fps.frame_duration_ns(index),
    }
}

/// Whether a pulled frame at `pts` must be discarded after a seek: only
/// frames strictly before the target are discarded, so a frame exactly at
/// the target is the first kept frame, and with no seek pending nothing is
/// discarded.
fn seek_discards(pts: i64, seek_target: Option<i64>) -> bool {
    matches!(seek_target, Some(target) if pts < target)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn new_rejects_a_zero_dimension_before_touching_gstreamer() {
        for (width, height) in [(0, 4), (4, 0), (0, 0)] {
            let error = GstSource::new("/nonexistent", width, height, FrameRate::hz(2))
                .err()
                .expect("zero dimension");
            assert!(matches!(error, SourceError::InvalidConfig(_)));
        }
    }

    #[test]
    fn new_rejects_dimensions_that_overflow() {
        let error = GstSource::new("/nonexistent", u32::MAX, u32::MAX, FrameRate::hz(2))
            .err()
            .expect("overflow");
        assert!(matches!(error, SourceError::InvalidConfig(_)));
    }

    #[test]
    fn a_rational_rate_keeps_its_denominator() {
        let fps = fraction_to_rate(30_000, 1_001).expect("a usable rate");
        assert_eq!(fps, FrameRate::new(30_000, 1_001));
    }

    #[test]
    fn a_zero_or_negative_rate_is_rejected() {
        for (numerator, denominator) in [(0, 1), (1, 0), (-30, 1), (30, -1)] {
            let error = fraction_to_rate(numerator, denominator).expect_err("no usable rate");
            assert!(matches!(error, SourceError::InvalidConfig(_)));
        }
    }

    #[test]
    fn a_defined_buffer_pts_wins_over_the_index_derived_one() {
        // Index 999 at 30 fps would synthesize ~33 s; the buffer's own
        // timestamp is the one that must reach the frame.
        let pts = resolve_pts(
            Some(gst::ClockTime::from_nseconds(123_456_789)),
            FrameRate::hz(30),
            999,
        );
        assert_eq!(pts, 123_456_789);
    }

    #[test]
    fn an_undefined_buffer_pts_falls_back_to_the_index_derived_one() {
        assert_eq!(resolve_pts(None, FrameRate::hz(30), 0), 0);
        assert_eq!(resolve_pts(None, FrameRate::hz(30), 3), 100_000_000);
        assert_eq!(resolve_pts(None, FrameRate::hz(2), 3), 1_500_000_000);
    }

    #[test]
    fn a_buffer_pts_beyond_i64_saturates_instead_of_wrapping() {
        assert_eq!(
            resolve_pts(Some(gst::ClockTime::MAX), FrameRate::hz(30), 0),
            i64::MAX
        );
    }

    #[test]
    fn only_frames_strictly_before_a_seek_target_are_discarded() {
        let target = Some(1_000_000_000);
        assert!(seek_discards(999_999_999, target));
        assert!(!seek_discards(1_000_000_000, target), "exactly at the target");
        assert!(!seek_discards(1_000_000_001, target));
        assert!(!seek_discards(0, None), "no seek pending");
    }

    #[test]
    fn a_seek_discards_pulled_frames_until_the_first_at_or_after_the_target() {
        // A fake pull seam: run the same `resolve_pts`/`seek_discards` state
        // `next_frame` runs over the buffer timestamps a `KEY_UNIT` seek to
        // `target` would deliver, and report the first kept `pts` — or
        // `None` when the pull ends (EOS) before the target is reached.
        fn pull_until_kept(
            pulled: &[Option<gst::ClockTime>],
            fps: FrameRate,
            target: i64,
        ) -> Option<i64> {
            let mut index = fps.index_at_pts_ns(target);
            let mut seek_target = Some(target);
            for buffer_pts in pulled {
                let pts = resolve_pts(*buffer_pts, fps, index);
                index += 1;
                if seek_discards(pts, seek_target) {
                    continue;
                }
                // First kept frame: `next_frame` clears its `seek_target`
                // here before returning it.
                return Some(pts);
            }
            assert!(seek_target.is_some(), "EOS before the target");
            None
        }

        let at = |ns: u64| Some(gst::ClockTime::from_nseconds(ns));
        let pulled = [
            at(0),
            at(500_000_000),
            at(1_000_000_000),
            at(1_500_000_000),
        ];
        // Exactly at the target: kept, not discarded.
        assert_eq!(
            pull_until_kept(&pulled, FrameRate::hz(2), 1_000_000_000),
            Some(1_000_000_000)
        );
        // Between frames: the keyframe run before the target is discarded
        // and the first frame at or after it is kept.
        assert_eq!(
            pull_until_kept(&pulled, FrameRate::hz(2), 1_250_000_000),
            Some(1_500_000_000)
        );
        // EOS before the target: nothing is kept.
        assert_eq!(pull_until_kept(&pulled, FrameRate::hz(2), 10_000_000_000), None);
        // With no buffer timestamps the synthesized fallback decides the
        // discard: seeking to 600 ms at 2 fps starts at index 1 (500 ms,
        // discarded) and keeps the next synthesized frame at 1 s.
        assert_eq!(
            pull_until_kept(&[None, None, None], FrameRate::hz(2), 600_000_000),
            Some(1_000_000_000)
        );
    }

    #[test]
    fn the_source_trait_exposes_a_seek_the_worker_can_use() {
        // Compile-only: building a real pipeline needs a file and the
        // GStreamer plugins, so this pins the trait signature the worker calls
        // during a backward re-anchor or a decoder restart.
        let _seek: fn(&mut GstSource, i64) -> Result<(), SourceError> =
            <GstSource as Source>::seek_to;
    }
}
