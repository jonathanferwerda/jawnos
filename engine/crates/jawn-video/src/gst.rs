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
/// returns `Ok(None)`. A seek is a flushing `KEY_UNIT` seek on the pipeline, so
/// the next sample comes from the keyframe at or before the target. Dropping
/// the source sets the pipeline to `NULL`, which stops every element and its
/// threads.
pub struct GstSource {
    pipeline: gst::Pipeline,
    appsink: AppSink,
    width: u32,
    height: u32,
    fps: FrameRate,
    index: u64,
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

        let sample = match self.appsink.try_pull_sample(PULL_TIMEOUT) {
            Some(sample) => sample,
            None if self.appsink.is_eos() => {
                self.finished = true;
                return Ok(None);
            }
            None => {
                if let Some(error) = self.bus_error() {
                    self.finished = true;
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

        let pts = self.fps.frame_duration_ns(self.index);
        let frame = Frame::from_rgba(self.width, self.height, stride, pts, bytes[..need].to_vec())
            .map_err(|error| {
                SourceError::InvalidConfig(format!("GStreamer produced an unusable frame: {error}"))
            })?;
        self.index += 1;
        Ok(Some(frame))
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
    /// `KEY_UNIT` lands on the nearest decodable keyframe, so the next pull
    /// returns a frame at or shortly after the target. The frame index is
    /// restored to the target so the derived `pts` follows the seek; a target
    /// at or before zero restarts from the beginning.
    fn seek_to(&mut self, pts_ns: i64) -> Result<(), SourceError> {
        let target = pts_ns.max(0);
        let position = gst::ClockTime::from_nseconds(target as u64);
        self.pipeline
            .seek_simple(
                gst::SeekFlags::FLUSH | gst::SeekFlags::KEY_UNIT,
                position,
            )
            .map_err(|error| SourceError::Io(format!("GStreamer could not seek: {error}")))?;
        self.index = self.fps.index_at_pts_ns(target);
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
    fn the_source_trait_exposes_a_seek_the_worker_can_use() {
        // Compile-only: building a real pipeline needs a file and the
        // GStreamer plugins, so this pins the trait signature the worker calls
        // during a backward re-anchor or a decoder restart.
        let _seek: fn(&mut GstSource, i64) -> Result<(), SourceError> =
            <GstSource as Source>::seek_to;
    }
}
