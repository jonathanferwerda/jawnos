//! The JawnOS video frame graph — the first, unwired layer.
//!
//! This crate is deliberately small and dependency-free. It fixes the two
//! nouns the rest of the video engine will share: a [`Frame`] of RGBA pixels
//! with a presentation timestamp, and an [`Effect`] that transforms one frame
//! in place. A [`Pipeline`] is an ordered list of effects, the video analogue
//! of the audio engine's insert chain (`engine/src/effect.rs`).
//!
//! **This is not the whole engine yet.** There is no decoder, encoder,
//! container, network sink, GPU surface or camera backend here. Those are later
//! phases (docs/video-engine.md):
//!
//! * Phase 0 — this crate, its tests, and the measurements.
//! * Phase 1 — first slice in this tree: [`FrameContext`], [`Source`]/[`Sink`],
//!   [`TestPatternSource`], [`PngFileSink`], [`PreviewSink`], [`BroadcastSink`],
//!   the pixel-preserving effect catalogue and [`VideoPlan`]. The GStreamer file source sits behind
//!   an optional, non-default `gst` feature; still to come are the engine `video`
//!   command and the browser consumer.
//! * Phase 2 — Music playback to the browser with the audio clock.
//! * Phase 3 — signed broadcast to `remote_machines`.
//!
//! Nothing in the audio engine links this crate, and no runtime path uses it.
//! `jawn-audio` stays exactly what it was; this sits beside it as an optional,
//! testable core so a later binary can grow without disturbing the sound card
//! path.
//!
//! The pixel contract is one format for now: tightly packed, 8-bit RGBA, with
//! `stride >= width * 4`. A decoder may hand over padded rows (a stride larger
//! than the packed row), which is why row operations never assume the next
//! pixel starts immediately after the last visible one. Future phases add
//! YUV/NV12, 10-bit and GPU-resident formats behind the same effect boundary;
//! they are not part of this skeleton.

use std::fmt;

mod camera;
mod camera_watch;
mod context;
mod effects;
mod ffmpeg;
mod geometry;
#[cfg(feature = "gst")]
mod gst;
mod hwaccel;
#[cfg(feature = "serve")]
mod mixer;
mod overlay;
mod plan;
mod publish;
mod retime;
#[cfg(feature = "remote")]
mod remote;
#[cfg(feature = "remote")]
mod remote_chunk;
#[cfg(feature = "remote")]
mod remote_session;
#[cfg(feature = "remote")]
mod remote_turn;
mod screen;
#[cfg(feature = "serve")]
pub mod serve;
mod sink;
mod source;
mod timeline;
#[cfg(feature = "vision")]
mod tflite;
mod vision;
mod vision_face;
mod vision_hands;
#[cfg(feature = "vision")]
mod vision_face_model;
#[cfg(feature = "vision")]
mod vision_hands_model;

pub use camera::{CameraCapture, CameraHub, CameraSubscriber};
pub use camera_watch::{CameraWatch, CameraWatchConfig, CameraWatchFormat, CameraWatchStatus};
pub use context::{pts_ns_to_samples, samples_to_pts_ns, FrameContext};
pub use effects::*;
pub use ffmpeg::FfmpegSource;
pub use geometry::{
    GeometryError, GeometryOp, GeometryPlan, ScaleMode, MAX_DIMENSION, MAX_OUTPUT_BYTES,
};
#[cfg(feature = "gst")]
pub use gst::GstSource;
pub use hwaccel::HwEncoder;
pub use overlay::{Overlay, OverlayError, OverlayImage, MAX_OVERLAY_BYTES, MAX_OVERLAY_DIMENSION};
pub use plan::{
    is_known_effect, ControlChange, DroppedEffect, Insert, PlanProblem, PlanRepair, VideoPlan,
    BRIGHTNESS_MAX, BRIGHTNESS_MIN, SUPPORTED_EFFECTS,
};
pub use publish::{PublishCatalog, PublishConfig, PublishHub, PublishSource, PublishStats};
pub use retime::{RetimedSource, TimeMode, TimePlan, DEFAULT_SPEED, MAX_SPEED, MIN_SPEED};
pub use sink::{
    encode_png, record_arguments, record_codec_for_path, stream_arguments,
    stream_arguments_with_encoder, BroadcastFormat, BroadcastSink, PngFileSink, PreviewHeader,
    PreviewSink, RecordCodec, RecordConfig, RecordSink, Sink, SinkError, StreamAudio, StreamFormat,
    StreamSink, BROADCAST_MAX_CLIENTS, DEFAULT_RECORD_CRF, MAX_RECORD_CRF, PREVIEW_HEADER_LEN,
    PREVIEW_MAGIC, PREVIEW_VERSION,
};
#[cfg(all(feature = "remote", feature = "serve"))]
pub use remote::{RemoteEvent, RemoteHost};
pub use screen::{v4l2_arguments, GrimScreenSource, V4l2Sink};
pub use source::{FrameRate, Source, SourceError, SourceInfo, TestPattern, TestPatternSource};
pub use timeline::{BlendMode, TimelineOp, TimelinePlan, TimelineStage, WipeDirection};
#[cfg(feature = "vision")]
pub use tflite::{TfliteInterpreter, TfliteModel, TfliteTensor};
pub use vision::{VisionConfig, VisionStatus, VisionWorker};
pub use vision_hands::{Gesture, HandResult, NormalizedRect, PalmDetection};

/// Bytes in one RGBA8 pixel.
pub const BYTES_PER_PIXEL: usize = 4;

/// The pixel layout a [`Frame`] carries.
///
/// Only [`PixelFormat::Rgba8`] exists today. Keeping the type separate from
/// [`Frame`] means a future decoder can add `Yuv420p`, `Nv12`, `Rgba16f` or a
/// GPU handle without changing the effect trait's shape.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum PixelFormat {
    /// Eight bits per component, four components, R first and alpha last.
    Rgba8,
}

impl PixelFormat {
    /// Bytes one pixel occupies in this format.
    pub const fn bytes_per_pixel(self) -> usize {
        match self {
            PixelFormat::Rgba8 => BYTES_PER_PIXEL,
        }
    }
}

/// Why a [`Frame`] could not be built from caller-owned bytes.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum FrameError {
    /// The row stride cannot hold one packed row of this width.
    StrideTooSmall { stride: usize, minimum: usize },
    /// A stride must be a whole number of RGBA pixels.
    UnalignedStride { stride: usize },
    /// `stride * height` does not fit in `usize`.
    TooLarge,
    /// The caller supplied fewer bytes than the frame needs.
    DataTooShort { have: usize, need: usize },
}

impl fmt::Display for FrameError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            FrameError::StrideTooSmall { stride, minimum } => {
                write!(f, "stride {stride} is less than one packed row ({minimum})")
            }
            FrameError::UnalignedStride { stride } => {
                write!(f, "stride {stride} is not a whole number of RGBA pixels")
            }
            FrameError::TooLarge => write!(f, "frame dimensions overflow the address space"),
            FrameError::DataTooShort { have, need } => {
                write!(f, "frame needs {need} bytes but the buffer has {have}")
            }
        }
    }
}

impl std::error::Error for FrameError {}

/// One decoded or rendered picture.
///
/// `pts` is presentation time in **nanoseconds** on the engine's media
/// timeline. The integration point converts it to the audio engine's master
/// sample clock with `samples = pts * 48_000 / 1_000_000_000`; at 48 kHz one
/// millisecond is 48 samples. A signed value is kept because a preroll or a
/// seek may legitimately place a frame before zero.
///
/// The invariant is `data.len() == stride * height` and
/// `stride >= width * 4`. Rows may carry padding after the visible pixels;
/// effects must preserve it. Build a frame with [`Frame::new`] or
/// [`Frame::from_rgba`] and read it through the accessors, so the invariant
/// cannot be broken by assigning a field.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Frame {
    format: PixelFormat,
    width: u32,
    height: u32,
    stride: usize,
    pts: i64,
    data: Vec<u8>,
}

impl Frame {
    /// An all-zero (transparent black) frame with packed rows.
    ///
    /// Panics only when `width * height * 4` cannot be represented in
    /// `usize`, which no real decoder can supply anyway; use
    /// [`Frame::from_rgba`] when the dimensions come from outside.
    pub fn new(width: u32, height: u32, pts: i64) -> Self {
        let stride = (width as usize)
            .checked_mul(BYTES_PER_PIXEL)
            .expect("frame width overflows the address space");
        let len = stride
            .checked_mul(height as usize)
            .expect("frame size overflows the address space");
        Self {
            format: PixelFormat::Rgba8,
            width,
            height,
            stride,
            pts,
            data: vec![0; len],
        }
    }

    /// Build a frame from caller-owned RGBA bytes.
    ///
    /// `stride` is bytes per row and must be at least `width * 4`, a multiple
    /// of four, and large enough for `height` rows. Extra trailing bytes are
    /// dropped so the frame keeps its invariant.
    pub fn from_rgba(
        width: u32,
        height: u32,
        stride: usize,
        pts: i64,
        mut data: Vec<u8>,
    ) -> Result<Self, FrameError> {
        let minimum = (width as usize)
            .checked_mul(BYTES_PER_PIXEL)
            .ok_or(FrameError::TooLarge)?;
        if stride < minimum {
            return Err(FrameError::StrideTooSmall { stride, minimum });
        }
        if stride % BYTES_PER_PIXEL != 0 {
            return Err(FrameError::UnalignedStride { stride });
        }
        let need = stride
            .checked_mul(height as usize)
            .ok_or(FrameError::TooLarge)?;
        if data.len() < need {
            return Err(FrameError::DataTooShort {
                have: data.len(),
                need,
            });
        }
        data.truncate(need);
        Ok(Self {
            format: PixelFormat::Rgba8,
            width,
            height,
            stride,
            pts,
            data,
        })
    }

    /// The pixel layout; always RGBA8 in this phase.
    pub fn format(&self) -> PixelFormat {
        self.format
    }

    /// Visible width in pixels.
    pub fn width(&self) -> u32 {
        self.width
    }

    /// Visible height in pixels.
    pub fn height(&self) -> u32 {
        self.height
    }

    /// Bytes from the start of one row to the start of the next.
    pub fn stride(&self) -> usize {
        self.stride
    }

    /// Presentation timestamp in nanoseconds.
    pub fn pts(&self) -> i64 {
        self.pts
    }

    /// Move the timestamp without copying pixels. A pipeline normally leaves
    /// this alone; a sink that re-times a held frame uses it.
    pub fn set_pts(&mut self, pts: i64) {
        self.pts = pts;
    }

    /// All rows, including any padding after the visible pixels.
    pub fn data(&self) -> &[u8] {
        &self.data
    }

    /// All rows mutably, including padding. Prefer [`Frame::row_mut`] in an
    /// effect so a row's visible width and its padding stay distinct.
    pub fn data_mut(&mut self) -> &mut [u8] {
        &mut self.data
    }

    /// One full row, padding included.
    pub fn row(&self, y: u32) -> &[u8] {
        let start = y as usize * self.stride;
        &self.data[start..start + self.stride]
    }

    /// One full row, padding included.
    pub fn row_mut(&mut self, y: u32) -> &mut [u8] {
        let start = y as usize * self.stride;
        &mut self.data[start..start + self.stride]
    }

    /// One pixel, or `None` outside the visible picture.
    pub fn pixel(&self, x: u32, y: u32) -> Option<[u8; BYTES_PER_PIXEL]> {
        if x >= self.width || y >= self.height {
            return None;
        }
        let start = y as usize * self.stride + x as usize * BYTES_PER_PIXEL;
        Some([
            self.data[start],
            self.data[start + 1],
            self.data[start + 2],
            self.data[start + 3],
        ])
    }

    /// Replace one pixel, or do nothing outside the visible picture.
    pub fn set_pixel(&mut self, x: u32, y: u32, rgba: [u8; BYTES_PER_PIXEL]) {
        if x >= self.width || y >= self.height {
            return;
        }
        let start = y as usize * self.stride + x as usize * BYTES_PER_PIXEL;
        self.data[start..start + BYTES_PER_PIXEL].copy_from_slice(&rgba);
    }

    /// The visible bytes of one row, without its padding, mutably.
    fn visible_row_mut(&mut self, y: u32) -> &mut [u8] {
        let start = y as usize * self.stride;
        let end = start + self.width as usize * BYTES_PER_PIXEL;
        &mut self.data[start..end]
    }
}

/// One picture effect, in place.
///
/// The shape mirrors the audio engine's [`Effect`] trait deliberately: a name
/// the plan and the report share, and one operation that transforms the
/// previous stage's output. Video effects are cheaper to keep stateless than
/// audio filters, so `apply` takes `&self`; an effect with memory (a crossfade,
/// motion blur or a temporal denoiser) will get a separate timeline stage in
/// Phase 1 rather than smuggling mutable state through this method.
///
/// An implementation must not change the frame's dimensions, stride or format.
/// It may read and write only the visible pixels; padding is left untouched.
pub trait Effect: Send {
    /// The wire name shared by the plan, the report and the browser contract,
    /// for example `grayscale` or `brightness`.
    fn name(&self) -> &'static str;

    /// Transform one frame in place.
    fn apply(&self, frame: &mut Frame);
}

/// An ordered list of effects — the video insert chain.
///
/// The order is the chain order, exactly as the audio plan's `inserts` array is
/// applied left to right. An empty pipeline is the identity.
#[derive(Default)]
pub struct Pipeline {
    effects: Vec<Box<dyn Effect>>,
}

impl Pipeline {
    /// An empty chain.
    pub fn new() -> Self {
        Self {
            effects: Vec::new(),
        }
    }

    /// Append one effect to the end of the chain.
    pub fn push<E: Effect + 'static>(&mut self, effect: E) -> &mut Self {
        self.effects.push(Box::new(effect));
        self
    }

    /// Append an already boxed effect, for a plan builder that owns a
    /// `Box<dyn Effect>`.
    pub fn push_boxed(&mut self, effect: Box<dyn Effect>) -> &mut Self {
        self.effects.push(effect);
        self
    }

    /// How many effects run.
    pub fn len(&self) -> usize {
        self.effects.len()
    }

    /// True when the chain changes nothing.
    pub fn is_empty(&self) -> bool {
        self.effects.is_empty()
    }

    /// Run the chain in order. Each effect sees the previous effect's output.
    pub fn apply(&self, frame: &mut Frame) {
        for effect in &self.effects {
            effect.apply(frame);
        }
    }

    /// The names in chain order, for a status line or a saved plan.
    pub fn names(&self) -> Vec<&'static str> {
        self.effects.iter().map(|effect| effect.name()).collect()
    }
}

/// Rec. 709 luma, fixed point. The weights sum to 256 so the result stays in
/// `0..=255`, and no floating-point rounding differs between targets.
fn rec709_luma(r: u8, g: u8, b: u8) -> u8 {
    let y = 54u32 * u32::from(r) + 183 * u32::from(g) + 19 * u32::from(b) + 128;
    (y >> 8) as u8
}

/// Replace every pixel with the same Rec. 709 luma. Alpha is preserved.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct Grayscale;

impl Effect for Grayscale {
    fn name(&self) -> &'static str {
        "grayscale"
    }

    fn apply(&self, frame: &mut Frame) {
        for y in 0..frame.height {
            for pixel in frame.visible_row_mut(y).chunks_exact_mut(BYTES_PER_PIXEL) {
                let luma = rec709_luma(pixel[0], pixel[1], pixel[2]);
                pixel[0] = luma;
                pixel[1] = luma;
                pixel[2] = luma;
            }
        }
    }
}

/// Flip the picture left to right. The vertical axis and alpha are unchanged.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct Mirror;

impl Effect for Mirror {
    fn name(&self) -> &'static str {
        "mirror"
    }

    fn apply(&self, frame: &mut Frame) {
        let width = frame.width;
        let half = width / 2;
        for y in 0..frame.height {
            let row = frame.visible_row_mut(y);
            for x in 0..half {
                let left = x as usize * BYTES_PER_PIXEL;
                let right = (width as usize - 1 - x as usize) * BYTES_PER_PIXEL;
                if left == right {
                    continue;
                }
                for offset in 0..BYTES_PER_PIXEL {
                    row.swap(left + offset, right + offset);
                }
            }
        }
    }
}

/// Add a signed amount to red, green and blue, clamping each channel to
/// `0..=255`. Alpha is preserved.
///
/// `delta` is clamped to `-255..=255` when the effect is built, so a plan or a
/// control message cannot put it outside the meaningful range.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Brightness {
    delta: i16,
}

impl Brightness {
    /// Build the effect with an additive amount.
    pub fn new(delta: i16) -> Self {
        Self {
            delta: delta.clamp(-255, 255),
        }
    }

    /// The amount this effect adds.
    pub fn delta(&self) -> i16 {
        self.delta
    }
}

impl Default for Brightness {
    fn default() -> Self {
        Self { delta: 0 }
    }
}

impl Effect for Brightness {
    fn name(&self) -> &'static str {
        "brightness"
    }

    fn apply(&self, frame: &mut Frame) {
        let delta = i32::from(self.delta);
        for y in 0..frame.height {
            for pixel in frame.visible_row_mut(y).chunks_exact_mut(BYTES_PER_PIXEL) {
                for channel in 0..3 {
                    pixel[channel] = (i32::from(pixel[channel]) + delta).clamp(0, 255) as u8;
                }
            }
        }
    }
}

/// Pivot contrast: stretch each channel away from `pivot` by `amount` percent.
///
/// `amount` is clamped to `-100..=100` when built. `0` is the identity, `100`
/// doubles the distance from the pivot, and `-100` flattens everything to the
/// pivot. Alpha is preserved.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Contrast {
    amount: i16,
    pivot: u8,
}

impl Contrast {
    /// Build the effect with a percentage amount and a `0..=255` pivot.
    pub fn new(amount: i16, pivot: u8) -> Self {
        Self {
            amount: amount.clamp(-100, 100),
            pivot,
        }
    }

    /// The percentage this effect applies.
    pub fn amount(&self) -> i16 {
        self.amount
    }

    /// The level the contrast pivots around.
    pub fn pivot(&self) -> u8 {
        self.pivot
    }
}

impl Default for Contrast {
    fn default() -> Self {
        Self {
            amount: 0,
            pivot: 128,
        }
    }
}

impl Effect for Contrast {
    fn name(&self) -> &'static str {
        "contrast"
    }

    fn apply(&self, frame: &mut Frame) {
        let factor = 100 + i32::from(self.amount);
        let pivot = i32::from(self.pivot);
        for y in 0..frame.height {
            for pixel in frame.visible_row_mut(y).chunks_exact_mut(BYTES_PER_PIXEL) {
                for channel in 0..3 {
                    let value = i32::from(pixel[channel]);
                    pixel[channel] = ((value - pivot) * factor / 100 + pivot).clamp(0, 255) as u8;
                }
            }
        }
    }
}

/// Luma-preserving saturation.
///
/// `amount` is clamped to `-100..=100` when built. `-100` leaves only the Rec.
/// 709 luma, `0` is the identity, and `100` doubles the distance from it.
/// Alpha is preserved.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct Saturation {
    amount: i16,
}

impl Saturation {
    /// Build the effect with a percentage amount.
    pub fn new(amount: i16) -> Self {
        Self {
            amount: amount.clamp(-100, 100),
        }
    }

    /// The percentage this effect applies.
    pub fn amount(&self) -> i16 {
        self.amount
    }
}

impl Effect for Saturation {
    fn name(&self) -> &'static str {
        "saturation"
    }

    fn apply(&self, frame: &mut Frame) {
        let factor = 100 + i32::from(self.amount);
        for y in 0..frame.height {
            for pixel in frame.visible_row_mut(y).chunks_exact_mut(BYTES_PER_PIXEL) {
                let luma = i32::from(rec709_luma(pixel[0], pixel[1], pixel[2]));
                for channel in 0..3 {
                    let value = i32::from(pixel[channel]);
                    pixel[channel] = (luma + (value - luma) * factor / 100).clamp(0, 255) as u8;
                }
            }
        }
    }
}

/// Rotate hue by `degrees`, keeping the RGB cube's luminance response.
///
/// The rotation matrix is the one the SVG `feColorMatrix` hue-rotate defines,
/// held in Q12 fixed point so the pixel path stays integer. `degrees` is
/// clamped to `-180..=180` when built. Alpha is preserved.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Hue {
    matrix: [[i32; 3]; 3],
    degrees: i16,
}

impl Hue {
    /// Build the effect with a rotation in degrees.
    pub fn new(degrees: i16) -> Self {
        let degrees = degrees.clamp(-180, 180);
        let angle = f64::from(degrees).to_radians();
        let (sin, cos) = angle.sin_cos();
        let q = |value: f64| (value * 4096.0).round() as i32;
        let matrix = [
            [
                q(0.213 + cos * 0.787 - sin * 0.213),
                q(0.715 - cos * 0.715 - sin * 0.715),
                q(0.072 - cos * 0.072 + sin * 0.928),
            ],
            [
                q(0.213 - cos * 0.213 + sin * 0.143),
                q(0.715 + cos * 0.285 + sin * 0.140),
                q(0.072 - cos * 0.072 - sin * 0.283),
            ],
            [
                q(0.213 - cos * 0.213 - sin * 0.787),
                q(0.715 - cos * 0.715 + sin * 0.715),
                q(0.072 + cos * 0.928 + sin * 0.072),
            ],
        ];
        Self { matrix, degrees }
    }

    /// The rotation this effect applies.
    pub fn degrees(&self) -> i16 {
        self.degrees
    }
}

impl Default for Hue {
    fn default() -> Self {
        Self::new(0)
    }
}

impl Effect for Hue {
    fn name(&self) -> &'static str {
        "hue"
    }

    fn apply(&self, frame: &mut Frame) {
        let matrix = &self.matrix;
        for y in 0..frame.height {
            for pixel in frame.visible_row_mut(y).chunks_exact_mut(BYTES_PER_PIXEL) {
                let r = i32::from(pixel[0]);
                let g = i32::from(pixel[1]);
                let b = i32::from(pixel[2]);
                let out_r = (matrix[0][0] * r + matrix[0][1] * g + matrix[0][2] * b + 2048) >> 12;
                let out_g = (matrix[1][0] * r + matrix[1][1] * g + matrix[1][2] * b + 2048) >> 12;
                let out_b = (matrix[2][0] * r + matrix[2][1] * g + matrix[2][2] * b + 2048) >> 12;
                pixel[0] = out_r.clamp(0, 255) as u8;
                pixel[1] = out_g.clamp(0, 255) as u8;
                pixel[2] = out_b.clamp(0, 255) as u8;
            }
        }
    }
}

/// Lift or cut shadows, midtones and highlights independently.
///
/// Each control is an additive amount clamped to `-255..=255`. A pixel's luma
/// picks the three weights, which sum to 128, so the result is a simple
/// deterministic weighted average and not a gamma curve. Alpha is preserved.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct ColorBalance {
    low: i16,
    mid: i16,
    high: i16,
}

impl ColorBalance {
    /// Build the effect from three additive amounts.
    pub fn new(low: i16, mid: i16, high: i16) -> Self {
        Self {
            low: low.clamp(-255, 255),
            mid: mid.clamp(-255, 255),
            high: high.clamp(-255, 255),
        }
    }

    /// The shadow amount.
    pub fn low(&self) -> i16 {
        self.low
    }

    /// The midtone amount.
    pub fn mid(&self) -> i16 {
        self.mid
    }

    /// The highlight amount.
    pub fn high(&self) -> i16 {
        self.high
    }
}

impl Effect for ColorBalance {
    fn name(&self) -> &'static str {
        "color_balance"
    }

    fn apply(&self, frame: &mut Frame) {
        let low = i32::from(self.low);
        let mid = i32::from(self.mid);
        let high = i32::from(self.high);
        for y in 0..frame.height {
            for pixel in frame.visible_row_mut(y).chunks_exact_mut(BYTES_PER_PIXEL) {
                let luma = i32::from(rec709_luma(pixel[0], pixel[1], pixel[2]));
                let low_w = (128 - luma).clamp(0, 128);
                let high_w = (luma - 128).clamp(0, 127);
                let mid_w = 128 - low_w - high_w;
                let delta = (low_w * low + mid_w * mid + high_w * high) / 128;
                for channel in 0..3 {
                    pixel[channel] = (i32::from(pixel[channel]) + delta).clamp(0, 255) as u8;
                }
            }
        }
    }
}

/// Unsharp mask: add `amount` percent of each pixel's distance from its 3x3
/// neighbour average. `amount` is clamped to `0..=100`; `0` is the identity.
///
/// The effect needs the untouched picture, so it copies the frame once per
/// call. Alpha is preserved.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct Sharpen {
    amount: u8,
}

impl Sharpen {
    /// Build the effect with a percentage amount.
    pub fn new(amount: u8) -> Self {
        Self {
            amount: amount.min(100),
        }
    }

    /// The percentage this effect applies.
    pub fn amount(&self) -> u8 {
        self.amount
    }
}

impl Effect for Sharpen {
    fn name(&self) -> &'static str {
        "sharpen"
    }

    fn apply(&self, frame: &mut Frame) {
        if self.amount == 0 {
            return;
        }
        let width = frame.width;
        let height = frame.height;
        let stride = frame.stride;
        if width == 0 || height == 0 {
            return;
        }
        let source = frame.data.clone();
        let amount = i32::from(self.amount);
        for y in 0..height {
            let row = frame.visible_row_mut(y);
            let y0 = y.saturating_sub(1);
            let y1 = (y + 1).min(height - 1);
            for x in 0..width {
                let x0 = x.saturating_sub(1);
                let x1 = (x + 1).min(width - 1);
                for channel in 0..3 {
                    let mut sum = 0u32;
                    let mut count = 0u32;
                    for ny in y0..=y1 {
                        for nx in x0..=x1 {
                            sum += u32::from(
                                source[ny as usize * stride
                                    + nx as usize * BYTES_PER_PIXEL
                                    + channel],
                            );
                            count += 1;
                        }
                    }
                    let blur = (sum / count) as i32;
                    let original = i32::from(
                        source[y as usize * stride + x as usize * BYTES_PER_PIXEL + channel],
                    );
                    let value = original + (original - blur) * amount / 100;
                    row[x as usize * BYTES_PER_PIXEL + channel] = value.clamp(0, 255) as u8;
                }
            }
        }
    }
}

/// A separable box blur of `radius` pixels. `radius` is clamped to `0..=64`;
/// `0` is the identity. Edges are clamped, so the picture's size never changes.
///
/// The effect needs a scratch buffer for the separable pass, so it allocates
/// one buffer per call. Alpha is blurred with the colour channels.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct Blur {
    radius: u8,
}

impl Blur {
    /// Build the effect with a pixel radius.
    pub fn new(radius: u8) -> Self {
        Self {
            radius: radius.min(64),
        }
    }

    /// The radius in pixels.
    pub fn radius(&self) -> u8 {
        self.radius
    }
}

impl Effect for Blur {
    fn name(&self) -> &'static str {
        "blur"
    }

    fn apply(&self, frame: &mut Frame) {
        if self.radius == 0 {
            return;
        }
        let width = frame.width;
        let height = frame.height;
        let stride = frame.stride;
        if width == 0 || height == 0 {
            return;
        }
        let radius = i32::from(self.radius);
        let divisor = (2 * radius + 1) as u32;
        // The horizontal pass reads the frame and writes only the scratch
        // buffer, so no copy of the frame is needed; the vertical pass then
        // reads the scratch buffer and writes the frame.
        let source = frame.data();
        let mut horizontal = vec![0u8; stride * height as usize];

        for y in 0..height {
            let base = y as usize * stride;
            for x in 0..width {
                for channel in 0..BYTES_PER_PIXEL {
                    let mut sum = 0u32;
                    for dx in -radius..=radius {
                        let nx = (x as i32 + dx).clamp(0, width as i32 - 1) as usize;
                        sum += u32::from(source[base + nx * BYTES_PER_PIXEL + channel]);
                    }
                    horizontal[base + x as usize * BYTES_PER_PIXEL + channel] =
                        (sum / divisor) as u8;
                }
            }
        }

        for y in 0..height {
            let row = frame.visible_row_mut(y);
            for x in 0..width {
                for channel in 0..BYTES_PER_PIXEL {
                    let mut sum = 0u32;
                    for dy in -radius..=radius {
                        let ny = (y as i32 + dy).clamp(0, height as i32 - 1) as usize;
                        sum += u32::from(
                            horizontal[ny * stride + x as usize * BYTES_PER_PIXEL + channel],
                        );
                    }
                    row[x as usize * BYTES_PER_PIXEL + channel] = (sum / divisor) as u8;
                }
            }
        }
    }
}

/// Darken the picture toward its corners.
///
/// `amount` is the maximum darkening percentage and `radius` is the percentage
/// of the half-diagonal where darkening begins; both are clamped to `0..=100`.
/// `amount = 0` is the identity. Alpha is preserved.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Vignette {
    amount: u8,
    radius: u8,
}

impl Vignette {
    /// Build the effect with a darkening amount and a start radius.
    pub fn new(amount: u8, radius: u8) -> Self {
        Self {
            amount: amount.min(100),
            radius: radius.min(100),
        }
    }

    /// The maximum darkening percentage.
    pub fn amount(&self) -> u8 {
        self.amount
    }

    /// Where darkening begins, as a percentage of the half-diagonal.
    pub fn radius(&self) -> u8 {
        self.radius
    }
}

impl Default for Vignette {
    fn default() -> Self {
        Self {
            amount: 0,
            radius: 50,
        }
    }
}

impl Effect for Vignette {
    fn name(&self) -> &'static str {
        "vignette"
    }

    fn apply(&self, frame: &mut Frame) {
        if self.amount == 0 {
            return;
        }
        let width = frame.width as i64;
        let height = frame.height as i64;
        if width == 0 || height == 0 {
            return;
        }
        let half_x = width - 1;
        let half_y = height - 1;
        let max_d2 = half_x * half_x + half_y * half_y;
        if max_d2 == 0 {
            return;
        }
        let radius = i64::from(self.radius);
        let amount = i64::from(self.amount);
        let span = 100 - radius;
        let visible_width = frame.width;
        for y in 0..frame.height {
            let dy = 2 * i64::from(y) - half_y;
            let row = frame.visible_row_mut(y);
            for x in 0..visible_width {
                let dx = 2 * i64::from(x) - half_x;
                let t = (dx * dx + dy * dy) * 100 / max_d2;
                if t <= radius {
                    continue;
                }
                let drop = if span == 0 {
                    amount
                } else {
                    amount * (t - radius) / span
                };
                let scale = (100 - drop).clamp(0, 100) as u32;
                let base = x as usize * BYTES_PER_PIXEL;
                for channel in 0..3 {
                    row[base + channel] = (u32::from(row[base + channel]) * scale / 100) as u8;
                }
            }
        }
    }
}

/// Add deterministic film grain.
///
/// `amount` is clamped to `0..=100`; `0` is the identity. The noise is a hash
/// of the pixel's coordinates and the frame's `pts`, so the same frame always
/// looks the same and two runs never disagree. Alpha is preserved.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct Grain {
    amount: u8,
}

impl Grain {
    /// Build the effect with a percentage amount.
    pub fn new(amount: u8) -> Self {
        Self {
            amount: amount.min(100),
        }
    }

    /// The grain strength.
    pub fn amount(&self) -> u8 {
        self.amount
    }
}

impl Effect for Grain {
    fn name(&self) -> &'static str {
        "grain"
    }

    fn apply(&self, frame: &mut Frame) {
        if self.amount == 0 {
            return;
        }
        let width = frame.width;
        let height = frame.height;
        let stride = frame.stride;
        let pts = frame.pts;
        let amount = i32::from(self.amount);
        for y in 0..height {
            for x in 0..width {
                let delta = noise_at(x, y, pts) * amount / 32768;
                if delta == 0 {
                    continue;
                }
                let base = y as usize * stride + x as usize * BYTES_PER_PIXEL;
                for channel in 0..3 {
                    let value = i32::from(frame.data[base + channel]) + delta;
                    frame.data[base + channel] = value.clamp(0, 255) as u8;
                }
            }
        }
    }
}

/// Replace pixels whose hue and saturation match a key colour with a solid
/// fill — a green screen with any key hue.
///
/// `hue` is the key hue in degrees (`0..=359`, default `120`). `tolerance` is
/// the widest circular hue distance still keyed, in degrees (`0..=100`, default
/// `30`). `softness` is the width of the feather inside that edge (`0..=100`,
/// default `10`), so a keyed pixel blends toward the fill instead of snapping.
/// `min_sat` keeps a near-grey pixel from being keyed (`0..=100`, default `20`).
/// The fill is `fill_r`/`fill_g`/`fill_b` (`0..=255`, default black). Alpha is
/// preserved; the picture's shape never changes.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct ChromaKey {
    hue: u16,
    tolerance: u8,
    softness: u8,
    min_sat: u8,
    fill: [u8; 3],
    spill: u8,
}

impl ChromaKey {
    /// Build the effect from its key hue, feathering and fill colour.
    pub fn new(hue: u16, tolerance: u8, softness: u8, min_sat: u8, fill: [u8; 3]) -> Self {
        Self {
            hue: hue.min(359),
            tolerance: tolerance.min(100),
            softness: softness.min(100),
            min_sat: min_sat.min(100),
            fill,
            spill: 0,
        }
    }

    /// Suppress the spill of the key colour on the pixels the key keeps.
    ///
    /// `spill` is the percentage of the key-coloured fringe to pull back
    /// toward the other two channels (`0..=100`); `0` is off, which is what
    /// every older plan and saved song gets. Builder style so the four
    /// existing arguments keep their meaning.
    pub fn with_spill(mut self, spill: u8) -> Self {
        self.spill = spill.min(100);
        self
    }

    /// The key hue in degrees.
    pub fn hue(&self) -> u16 {
        self.hue
    }

    /// The widest keyed hue distance, in degrees.
    pub fn tolerance(&self) -> u8 {
        self.tolerance
    }

    /// The feather width, in degrees.
    pub fn softness(&self) -> u8 {
        self.softness
    }

    /// The minimum saturation a pixel must have to be keyed.
    pub fn min_sat(&self) -> u8 {
        self.min_sat
    }

    /// The solid fill the keyed pixels become.
    pub fn fill(&self) -> [u8; 3] {
        self.fill
    }

    /// The spill suppression, in percent.
    pub fn spill(&self) -> u8 {
        self.spill
    }
}

impl Default for ChromaKey {
    fn default() -> Self {
        Self::new(120, 30, 10, 20, [0, 0, 0])
    }
}

impl Effect for ChromaKey {
    fn name(&self) -> &'static str {
        "chroma_key"
    }

    fn apply(&self, frame: &mut Frame) {
        let key_hue = i32::from(self.hue);
        let tolerance = i32::from(self.tolerance);
        let softness = i32::from(self.softness);
        let min_sat = i32::from(self.min_sat);
        let fill = [
            i32::from(self.fill[0]),
            i32::from(self.fill[1]),
            i32::from(self.fill[2]),
        ];
        let spill = i32::from(self.spill);
        let spill_channel = key_spill_channel(self.hue);
        for y in 0..frame.height {
            for pixel in frame.visible_row_mut(y).chunks_exact_mut(BYTES_PER_PIXEL) {
                let (hue, sat) = rgb_hue_saturation(pixel[0], pixel[1], pixel[2]);
                if sat < min_sat {
                    continue;
                }
                let mut distance = (hue - key_hue).abs();
                if distance > 180 {
                    distance = 360 - distance;
                }
                let strength = key_strength(distance, tolerance, softness);
                // Spill suppression pulls the key-coloured fringe back toward
                // the other two channels, including the feathered edge the key
                // only partly removes. It runs before the fill so a keyed
                // pixel still lands on the fill colour.
                if spill > 0 && distance <= tolerance + 30 {
                    let channels = [
                        i32::from(pixel[0]),
                        i32::from(pixel[1]),
                        i32::from(pixel[2]),
                    ];
                    let other = match spill_channel {
                        0 => (channels[1] + channels[2]) / 2,
                        1 => (channels[0] + channels[2]) / 2,
                        _ => (channels[0] + channels[1]) / 2,
                    };
                    let channel = channels[spill_channel];
                    let pulled = channel - (channel - other) * spill / 100;
                    pixel[spill_channel] = pulled.clamp(0, 255) as u8;
                }
                if strength == 0 {
                    continue;
                }
                for channel in 0..3 {
                    let value = i32::from(pixel[channel]);
                    pixel[channel] =
                        (value + (fill[channel] - value) * strength / 100).clamp(0, 255) as u8;
                }
            }
        }
    }
}

/// The channel a key hue leaves as spill: green for a green key, blue for a
/// blue key, and red otherwise.
fn key_spill_channel(hue: u16) -> usize {
    match hue {
        60..=180 => 1,
        181..=300 => 2,
        _ => 0,
    }
}

/// Hue in `0..=359` and saturation in `0..=100` for one RGB pixel.
fn rgb_hue_saturation(r: u8, g: u8, b: u8) -> (i32, i32) {
    let (r, g, b) = (i32::from(r), i32::from(g), i32::from(b));
    let max = r.max(g).max(b);
    let min = r.min(g).min(b);
    let delta = max - min;
    if delta == 0 {
        return (0, 0);
    }
    let sat = delta * 100 / max.max(1);
    let hue = if max == r {
        60 * (g - b) / delta
    } else if max == g {
        60 * (b - r) / delta + 120
    } else {
        60 * (r - g) / delta + 240
    };
    (((hue % 360) + 360) % 360, sat)
}

/// The 0..=100 key strength for a hue `distance`, feathering the inner edge by
/// `softness` degrees.
fn key_strength(distance: i32, tolerance: i32, softness: i32) -> i32 {
    if distance > tolerance {
        return 0;
    }
    if softness == 0 {
        return 100;
    }
    let inner = (tolerance - softness).max(0);
    if distance <= inner {
        100
    } else {
        (tolerance - distance) * 100 / (tolerance - inner)
    }
}

/// Posterize each channel and darken strong edges — a comic-book look.
///
/// `levels` is the number of posterized steps (`2..=64`, default `6`). `edge`
/// is how much an edge pixel is darkened, in percent (`0..=100`, default `40`).
/// `threshold` is the Sobel edge magnitude, on Rec. 709 luma over the 3x3
/// neighbourhood, at which darkening begins (`0..=255`, default `60`). The
/// effect builds one luma plane per frame so the neighbourhood reads untouched
/// pixels; padding and alpha are preserved.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Cartoon {
    levels: u8,
    edge: u8,
    threshold: u8,
}

impl Cartoon {
    /// Build the effect from its posterize depth, darkening and edge threshold.
    pub fn new(levels: u8, edge: u8, threshold: u8) -> Self {
        Self {
            levels: levels.clamp(2, 64),
            edge: edge.min(100),
            threshold,
        }
    }

    /// The number of posterized steps.
    pub fn levels(&self) -> u8 {
        self.levels
    }

    /// The percentage an edge pixel is darkened.
    pub fn edge(&self) -> u8 {
        self.edge
    }

    /// The edge magnitude at which darkening begins.
    pub fn threshold(&self) -> u8 {
        self.threshold
    }
}

impl Default for Cartoon {
    fn default() -> Self {
        Self::new(6, 40, 60)
    }
}

impl Effect for Cartoon {
    fn name(&self) -> &'static str {
        "cartoon"
    }

    fn apply(&self, frame: &mut Frame) {
        let width = frame.width;
        let height = frame.height;
        if width == 0 || height == 0 {
            return;
        }
        let levels = i32::from(self.levels);
        let edge = i32::from(self.edge);
        let threshold = i32::from(self.threshold);
        let w = width as usize;
        let h = height as usize;

        // One Rec. 709 luma per pixel, computed once. The Sobel window then
        // reads this plane, instead of recomputing luma up to eight times per
        // pixel (and copying the whole frame to keep the source untouched).
        let mut luma = vec![0u8; w * h];
        for (y, plane_row) in luma.chunks_exact_mut(w).enumerate() {
            let row = frame.row(y as u32);
            for (dst, pixel) in plane_row.iter_mut().zip(row.chunks_exact(BYTES_PER_PIXEL)) {
                *dst = rec709_luma(pixel[0], pixel[1], pixel[2]);
            }
        }

        // Posterize is a pure 8-bit map, so resolve both the plain and the
        // edge-darkened result once for every channel value, rather than
        // dividing per pixel. `dark` is exactly `posterize(v) * (100-edge)/100`.
        let keep = 100 - edge;
        let mut plain = [0u8; 256];
        let mut dark = [0u8; 256];
        for value in 0..256usize {
            let posterized = posterize(value as u8, levels);
            plain[value] = posterized;
            dark[value] = (i32::from(posterized) * keep / 100) as u8;
        }

        // The old float form (`normalized = magnitude * 255 / SOBEL_MAX` then
        // `normalized >= threshold`) is exactly `gx^2 + gy^2 >= limit^2` for
        // integer gx/gy, with the threshold scaled onto the Sobel magnitude.
        // Squaring the exact rational `threshold * SOBEL_MAX / 255`
        // (`SOBEL_MAX = 1442.5 = 2885/2 = 577 * 5/2`) and rounding that square
        // up keeps the decision bit-for-bit identical, unlike rounding the
        // limit before squaring (which is stricter by up to one magnitude step).
        // threshold^2 * 577^2 / 102^2, rounded up.
        let threshold_sq = i64::from(threshold) * i64::from(threshold);
        let limit_sq = (threshold_sq * 332_929 + 10_403) / 10_404;

        for y in 0..h {
            let y0 = y.saturating_sub(1);
            let y2 = (y + 1).min(h - 1);
            let top = &luma[y0 * w..y0 * w + w];
            let mid = &luma[y * w..y * w + w];
            let bottom = &luma[y2 * w..y2 * w + w];
            let row = frame.visible_row_mut(y as u32);

            // Interior columns index their neighbours directly, so the bounds
            // checks disappear from the hot loop; only the two border columns
            // need clamped indices.
            if w >= 3 {
                for x in 1..w - 1 {
                    cartoon_pixel(
                        x,
                        x - 1,
                        x + 1,
                        top,
                        mid,
                        bottom,
                        row,
                        &plain,
                        &dark,
                        limit_sq,
                    );
                }
                cartoon_pixel(0, 0, 1, top, mid, bottom, row, &plain, &dark, limit_sq);
                cartoon_pixel(
                    w - 1,
                    w - 2,
                    w - 1,
                    top,
                    mid,
                    bottom,
                    row,
                    &plain,
                    &dark,
                    limit_sq,
                );
            } else if w == 2 {
                cartoon_pixel(0, 0, 1, top, mid, bottom, row, &plain, &dark, limit_sq);
                cartoon_pixel(1, 0, 1, top, mid, bottom, row, &plain, &dark, limit_sq);
            } else {
                // w == 1: the left and right taps are the pixel itself.
                cartoon_pixel(0, 0, 0, top, mid, bottom, row, &plain, &dark, limit_sq);
            }
        }
    }
}

/// Posterize one pixel through `plain` or, when the Sobel window crosses the
/// edge limit, through `dark`. `top`/`mid`/`bottom` are the luma rows around
/// the pixel and `x0`/`x2` are its clamped neighbour columns.
#[inline(always)]
#[allow(clippy::too_many_arguments)]
fn cartoon_pixel(
    x: usize,
    x0: usize,
    x2: usize,
    top: &[u8],
    mid: &[u8],
    bottom: &[u8],
    row: &mut [u8],
    plain: &[u8; 256],
    dark: &[u8; 256],
    limit_sq: i64,
) {
    // gx: right column minus left; gy: bottom row minus top, per Sobel.
    let gx = (i32::from(top[x2]) + 2 * i32::from(mid[x2]) + i32::from(bottom[x2]))
        - (i32::from(top[x0]) + 2 * i32::from(mid[x0]) + i32::from(bottom[x0]));
    let gy = (i32::from(bottom[x0]) + 2 * i32::from(bottom[x]) + i32::from(bottom[x2]))
        - (i32::from(top[x0]) + 2 * i32::from(top[x]) + i32::from(top[x2]));
    let squared = i64::from(gx) * i64::from(gx) + i64::from(gy) * i64::from(gy);
    let table = if squared >= limit_sq { dark } else { plain };
    let base = x * BYTES_PER_PIXEL;
    row[base] = table[usize::from(row[base])];
    row[base + 1] = table[usize::from(row[base + 1])];
    row[base + 2] = table[usize::from(row[base + 2])];
}

/// Map one channel to `levels` evenly spaced steps across `0..=255`.
fn posterize(value: u8, levels: i32) -> u8 {
    if levels < 2 {
        return value;
    }
    let v = i32::from(value);
    let index = (v * levels / 256).min(levels - 1);
    (index * 255 / (levels - 1)) as u8
}

/// A stable signed 16-bit noise value for one pixel of one frame.
fn noise_at(x: u32, y: u32, pts: i64) -> i32 {
    let mut hash = u64::from(x).wrapping_mul(0x9E37_79B9_7F4A_7C15)
        ^ u64::from(y).wrapping_mul(0xC2B2_AE3D_27D4_EB4F)
        ^ (pts as u64).wrapping_mul(0x1656_67B1_9E37_79F9);
    hash ^= hash >> 33;
    hash = hash.wrapping_mul(0xFF51_AFD7_ED55_8CCD);
    hash ^= hash >> 33;
    ((hash >> 48) & 0xFFFF) as i32 - 32768
}

/// Pull the picture toward a warm sepia tone, via the classic sepia matrix.
///
/// `mix` is clamped to `0..=100` when built; `0` is the identity and `100` is
/// the full sepia matrix. Each channel is computed in integer fixed point
/// (divide by 1000), then the original is lerped toward that result by
/// `mix`/100. Alpha is preserved.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct Sepia {
    mix: u8,
}

impl Sepia {
    /// Build the effect with a mix percentage.
    pub fn new(mix: u8) -> Self {
        Self { mix: mix.min(100) }
    }

    /// The percentage the effect applies.
    pub fn mix(&self) -> u8 {
        self.mix
    }
}

impl Effect for Sepia {
    fn name(&self) -> &'static str {
        "sepia"
    }

    fn apply(&self, frame: &mut Frame) {
        if self.mix == 0 {
            return;
        }
        let mix = i32::from(self.mix);
        for y in 0..frame.height {
            for pixel in frame.visible_row_mut(y).chunks_exact_mut(BYTES_PER_PIXEL) {
                let r = i32::from(pixel[0]);
                let g = i32::from(pixel[1]);
                let b = i32::from(pixel[2]);
                let sepia = [
                    ((393 * r + 769 * g + 189 * b) / 1000).clamp(0, 255),
                    ((349 * r + 686 * g + 168 * b) / 1000).clamp(0, 255),
                    ((272 * r + 534 * g + 131 * b) / 1000).clamp(0, 255),
                ];
                for channel in 0..3 {
                    let value = i32::from(pixel[channel]);
                    pixel[channel] =
                        (value + (sepia[channel] - value) * mix / 100).clamp(0, 255) as u8;
                }
            }
        }
    }
}

/// Give a black-and-white picture a plausible colour tint — a heuristic
/// false-colour, not a learned reconstruction.
///
/// `strength` is clamped to `0..=100` when built; `0` is the identity and
/// `100` replaces each pixel with its tint. The tint is the Rec. 709 luma `Y`
/// read as a position between a cool shadow and a warm highlight, then rescaled
/// so the tint's own luma is `Y`. The pixel is lerped from the original toward
/// that tint by `strength`/100. Deterministic and O(n); alpha is preserved.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct Colourize {
    strength: u8,
}

impl Colourize {
    /// Build the effect with a strength percentage.
    pub fn new(strength: u8) -> Self {
        Self {
            strength: strength.min(100),
        }
    }

    /// The percentage the effect applies.
    pub fn strength(&self) -> u8 {
        self.strength
    }
}

impl Effect for Colourize {
    fn name(&self) -> &'static str {
        "colourize"
    }

    fn apply(&self, frame: &mut Frame) {
        if self.strength == 0 {
            return;
        }
        const SHADOW: [i32; 3] = [30, 40, 90];
        const HIGHLIGHT: [i32; 3] = [255, 235, 205];
        let strength = i32::from(self.strength);
        for y in 0..frame.height {
            for pixel in frame.visible_row_mut(y).chunks_exact_mut(BYTES_PER_PIXEL) {
                let y_luma = i32::from(rec709_luma(pixel[0], pixel[1], pixel[2]));
                let mut tint = [0i32; 3];
                for channel in 0..3 {
                    tint[channel] =
                        SHADOW[channel] + (HIGHLIGHT[channel] - SHADOW[channel]) * y_luma / 255;
                }
                let tint_luma = i32::from(rec709_luma(
                    tint[0].clamp(0, 255) as u8,
                    tint[1].clamp(0, 255) as u8,
                    tint[2].clamp(0, 255) as u8,
                ));
                if tint_luma > 0 {
                    for channel in 0..3 {
                        tint[channel] = (tint[channel] * y_luma / tint_luma).clamp(0, 255);
                    }
                }
                for channel in 0..3 {
                    let original = i32::from(pixel[channel]);
                    pixel[channel] = (original + (tint[channel] - original) * strength / 100)
                        .clamp(0, 255) as u8;
                }
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn rgb_frame(width: u32, height: u32) -> Frame {
        let mut frame = Frame::new(width, height, 1_000_000);
        for y in 0..height {
            for x in 0..width {
                let r = (x * 40) as u8;
                let g = (y * 60) as u8;
                let b = ((x + y) * 20) as u8;
                frame.set_pixel(x, y, [r, g, b, 255]);
            }
        }
        frame
    }

    #[test]
    fn a_new_frame_is_packed_and_zeroed() {
        let frame = Frame::new(3, 2, 42);
        assert_eq!(frame.format(), PixelFormat::Rgba8);
        assert_eq!(frame.width(), 3);
        assert_eq!(frame.height(), 2);
        assert_eq!(frame.stride(), 12);
        assert_eq!(frame.pts(), 42);
        assert_eq!(frame.data().len(), 24);
        assert!(frame.data().iter().all(|byte| *byte == 0));
    }

    #[test]
    fn grayscale_replaces_every_channel_and_keeps_alpha() {
        let mut frame = Frame::new(3, 1, 0);
        frame.set_pixel(0, 0, [255, 0, 0, 7]);
        frame.set_pixel(1, 0, [0, 255, 0, 128]);
        frame.set_pixel(2, 0, [0, 0, 255, 255]);

        Grayscale.apply(&mut frame);

        assert_eq!(frame.pixel(0, 0), Some([54, 54, 54, 7]));
        assert_eq!(frame.pixel(1, 0), Some([182, 182, 182, 128]));
        assert_eq!(frame.pixel(2, 0), Some([19, 19, 19, 255]));
        assert_eq!(frame.width(), 3);
        assert_eq!(frame.height(), 1);
    }

    #[test]
    fn mirror_swaps_columns_and_preserves_the_middle() {
        let mut frame = Frame::new(3, 2, 5);
        for y in 0..2 {
            for x in 0..3 {
                frame.set_pixel(x, y, [x as u8, y as u8, 9, 200]);
            }
        }

        Mirror.apply(&mut frame);

        assert_eq!(frame.pixel(0, 0), Some([2, 0, 9, 200]));
        assert_eq!(frame.pixel(1, 0), Some([1, 0, 9, 200]));
        assert_eq!(frame.pixel(2, 0), Some([0, 0, 9, 200]));
        assert_eq!(frame.pixel(0, 1), Some([2, 1, 9, 200]));
        assert_eq!(frame.pixel(2, 1), Some([0, 1, 9, 200]));
        assert_eq!(frame.pts(), 5);
    }

    #[test]
    fn brightness_adds_and_clamps_each_channel() {
        let mut frame = Frame::new(3, 1, 0);
        frame.set_pixel(0, 0, [10, 20, 30, 7]);
        frame.set_pixel(1, 0, [250, 250, 250, 8]);
        frame.set_pixel(2, 0, [0, 5, 255, 9]);

        Brightness::new(20).apply(&mut frame);

        assert_eq!(frame.pixel(0, 0), Some([30, 40, 50, 7]));
        assert_eq!(frame.pixel(1, 0), Some([255, 255, 255, 8]));
        assert_eq!(frame.pixel(2, 0), Some([20, 25, 255, 9]));
    }

    #[test]
    fn brightness_is_clamped_when_built() {
        assert_eq!(Brightness::new(9_999).delta(), 255);
        assert_eq!(Brightness::new(-9_999).delta(), -255);
    }

    #[test]
    fn a_pipeline_runs_in_order_and_preserves_dimensions() {
        let mut frame = Frame::new(2, 2, 77);
        frame.set_pixel(0, 0, [255, 0, 0, 255]);
        frame.set_pixel(1, 0, [0, 0, 255, 255]);

        let mut pipeline = Pipeline::new();
        pipeline.push(Grayscale).push(Brightness::new(10));

        assert_eq!(pipeline.len(), 2);
        assert_eq!(pipeline.names(), vec!["grayscale", "brightness"]);
        assert!(!pipeline.is_empty());

        pipeline.apply(&mut frame);

        assert_eq!(frame.pixel(0, 0), Some([64, 64, 64, 255]));
        assert_eq!(frame.pixel(1, 0), Some([29, 29, 29, 255]));
        assert_eq!(frame.width(), 2);
        assert_eq!(frame.height(), 2);
        assert_eq!(frame.stride(), 8);
        assert_eq!(frame.pts(), 77);
    }

    #[test]
    fn an_empty_pipeline_is_the_identity() {
        let mut frame = rgb_frame(2, 2);
        let before = frame.clone();
        Pipeline::new().apply(&mut frame);
        assert_eq!(frame, before);
        assert!(Pipeline::new().is_empty());
        assert_eq!(Pipeline::new().names(), Vec::<&'static str>::new());
    }

    #[test]
    fn padded_rows_keep_their_padding() {
        let mut frame =
            Frame::from_rgba(2, 2, 12, 0, vec![0; 24]).expect("2x2 with four bytes of padding");
        for y in 0..2 {
            frame.set_pixel(0, y, [10, 20, 30, 255]);
            frame.set_pixel(1, y, [40, 50, 60, 255]);
            for byte in &mut frame.row_mut(y)[8..12] {
                *byte = 0xAB;
            }
        }

        Mirror.apply(&mut frame);
        Brightness::new(5).apply(&mut frame);

        assert_eq!(frame.pixel(0, 0), Some([45, 55, 65, 255]));
        assert_eq!(frame.pixel(1, 0), Some([15, 25, 35, 255]));
        for y in 0..2 {
            assert_eq!(&frame.row(y)[8..12], &[0xAB, 0xAB, 0xAB, 0xAB]);
        }
    }

    #[test]
    fn from_rgba_rejects_a_short_or_unaligned_stride() {
        assert_eq!(
            Frame::from_rgba(2, 1, 4, 0, vec![0; 8]),
            Err(FrameError::StrideTooSmall {
                stride: 4,
                minimum: 8
            })
        );
        assert_eq!(
            Frame::from_rgba(1, 1, 6, 0, vec![0; 6]),
            Err(FrameError::UnalignedStride { stride: 6 })
        );
        assert_eq!(
            Frame::from_rgba(1, 2, 4, 0, vec![0; 4]),
            Err(FrameError::DataTooShort { have: 4, need: 8 })
        );
    }

    #[test]
    fn from_rgba_drops_trailing_bytes() {
        let frame = Frame::from_rgba(1, 1, 4, 0, vec![1, 2, 3, 4, 5, 6]).expect("valid frame");
        assert_eq!(frame.data(), &[1, 2, 3, 4]);
    }

    #[test]
    fn a_boxed_effect_can_join_the_chain() {
        let mut pipeline = Pipeline::new();
        pipeline.push_boxed(Box::new(Grayscale));
        let mut frame = Frame::new(1, 1, 0);
        frame.set_pixel(0, 0, [0, 255, 0, 0]);
        pipeline.apply(&mut frame);
        assert_eq!(frame.pixel(0, 0), Some([182, 182, 182, 0]));
    }

    #[test]
    fn a_source_can_drive_a_sink_through_the_public_traits() {
        let dir = std::env::temp_dir().join(format!("jawn-video-seam-{}", std::process::id()));
        let mut source = TestPatternSource::bars(2, 2, FrameRate::hz(30), Some(1));
        let mut sink = PngFileSink::new(&dir, "seam");

        let frame = source
            .next_frame()
            .expect("the test source never errors")
            .expect("one frame is configured");
        sink.write(&frame).expect("write the frame as a PNG");

        let bytes = std::fs::read(sink.path_for(0)).expect("read the written file");
        assert_eq!(
            &bytes[..8],
            &[0x89, b'P', b'N', b'G', 0x0D, 0x0A, 0x1A, 0x0A]
        );
        std::fs::remove_dir_all(&dir).ok();
    }

    #[test]
    fn contrast_is_the_identity_at_zero_and_stretches_at_one_hundred() {
        let mut flat = Frame::new(1, 1, 0);
        flat.set_pixel(0, 0, [100, 100, 100, 200]);
        Contrast::new(0, 128).apply(&mut flat);
        assert_eq!(flat.pixel(0, 0), Some([100, 100, 100, 200]));

        let mut frame = Frame::new(1, 1, 0);
        frame.set_pixel(0, 0, [100, 100, 100, 200]);
        Contrast::new(100, 128).apply(&mut frame);
        // (100 - 128) * 2 + 128 = 72
        assert_eq!(frame.pixel(0, 0), Some([72, 72, 72, 200]));
    }

    #[test]
    fn saturation_at_minus_one_hundred_is_the_luma() {
        let mut frame = Frame::new(1, 1, 0);
        frame.set_pixel(0, 0, [255, 0, 0, 255]);
        Saturation::new(-100).apply(&mut frame);
        assert_eq!(frame.pixel(0, 0), Some([54, 54, 54, 255]));
    }

    #[test]
    fn hue_is_the_identity_at_zero_and_turns_red_cyan_at_half_turn() {
        let mut identity = Frame::new(1, 1, 0);
        identity.set_pixel(0, 0, [12, 34, 56, 78]);
        Hue::new(0).apply(&mut identity);
        assert_eq!(identity.pixel(0, 0), Some([12, 34, 56, 78]));

        let mut half = Frame::new(1, 1, 0);
        half.set_pixel(0, 0, [255, 0, 0, 255]);
        Hue::new(180).apply(&mut half);
        let pixel = half.pixel(0, 0).expect("one pixel");
        assert_eq!(pixel[0], 0, "red is gone");
        assert_eq!(pixel[1], pixel[2], "green and blue are symmetric");
        assert!(pixel[1] > 0, "the picture is not black");
    }

    #[test]
    fn color_balance_lifts_black_with_the_shadow_control() {
        let mut frame = Frame::new(1, 1, 0);
        frame.set_pixel(0, 0, [0, 0, 0, 255]);
        ColorBalance::new(255, 0, 0).apply(&mut frame);
        assert_eq!(frame.pixel(0, 0), Some([255, 255, 255, 255]));
    }

    #[test]
    fn sharpen_leaves_a_flat_frame_alone_and_zero_is_the_identity() {
        let mut frame = Frame::new(3, 3, 0);
        for y in 0..3 {
            for x in 0..3 {
                frame.set_pixel(x, y, [100, 100, 100, 255]);
            }
        }
        let before = frame.clone();
        Sharpen::new(0).apply(&mut frame);
        assert_eq!(frame, before);
        Sharpen::new(100).apply(&mut frame);
        assert_eq!(frame, before, "a flat picture has nothing to sharpen");
    }

    #[test]
    fn a_box_blur_spreads_a_bright_pixel_and_keeps_a_flat_frame() {
        let mut flat = Frame::new(3, 3, 0);
        for y in 0..3 {
            for x in 0..3 {
                flat.set_pixel(x, y, [10, 20, 30, 255]);
            }
        }
        let before = flat.clone();
        Blur::new(2).apply(&mut flat);
        assert_eq!(flat, before, "a flat picture is unchanged by a blur");

        let mut frame = Frame::new(3, 3, 0);
        for y in 0..3 {
            for x in 0..3 {
                frame.set_pixel(x, y, [0, 0, 0, 255]);
            }
        }
        frame.set_pixel(1, 1, [255, 255, 255, 255]);
        Blur::new(1).apply(&mut frame);
        // 255 in a 3x3 box is 28 on both passes.
        assert_eq!(frame.pixel(1, 1), Some([28, 28, 28, 255]));
    }

    #[test]
    fn neighborhood_effects_leave_row_padding_alone() {
        let mut frame =
            Frame::from_rgba(2, 2, 12, 0, vec![0; 24]).expect("2x2 with four bytes of padding");
        for y in 0..2 {
            frame.set_pixel(0, y, [10, 20, 30, 255]);
            frame.set_pixel(1, y, [40, 50, 60, 255]);
            for byte in &mut frame.row_mut(y)[8..12] {
                *byte = 0xAB;
            }
        }
        Blur::new(1).apply(&mut frame);
        Sharpen::new(50).apply(&mut frame);
        for y in 0..2 {
            assert_eq!(&frame.row(y)[8..12], &[0xAB, 0xAB, 0xAB, 0xAB]);
        }
    }

    #[test]
    fn a_vignette_darkens_the_corner_and_keeps_the_center() {
        let mut frame = Frame::new(3, 3, 0);
        for y in 0..3 {
            for x in 0..3 {
                frame.set_pixel(x, y, [200, 200, 200, 255]);
            }
        }
        Vignette::new(100, 0).apply(&mut frame);
        assert_eq!(
            frame.pixel(0, 0),
            Some([0, 0, 0, 255]),
            "the corner is black"
        );
        assert_eq!(
            frame.pixel(1, 1),
            Some([200, 200, 200, 255]),
            "the center is untouched"
        );
    }

    #[test]
    fn grain_is_deterministic_and_follows_the_pts() {
        let build = |pts: i64| {
            let mut frame = Frame::new(4, 4, pts);
            for y in 0..4 {
                for x in 0..4 {
                    frame.set_pixel(x, y, [100, 100, 100, 255]);
                }
            }
            frame
        };

        let zero = build(0);
        let mut untouched = zero.clone();
        Grain::new(0).apply(&mut untouched);
        assert_eq!(untouched, zero, "zero amount is the identity");

        let mut first = build(1_000_000);
        Grain::new(100).apply(&mut first);
        let mut second = build(1_000_000);
        Grain::new(100).apply(&mut second);
        assert_eq!(first, second, "the same pts and pixels give the same grain");
        assert_ne!(first, zero, "grain changes the picture");

        let mut other = build(2_000_000);
        Grain::new(100).apply(&mut other);
        assert_ne!(first, other, "a different pts is a different noise field");
    }

    #[test]
    fn the_new_effects_clamp_their_controls_when_built() {
        assert_eq!(Contrast::new(999, 128).amount(), 100);
        assert_eq!(Saturation::new(-999).amount(), -100);
        assert_eq!(Hue::new(999).degrees(), 180);
        assert_eq!(ColorBalance::new(999, -999, 0).low(), 255);
        assert_eq!(ColorBalance::new(999, -999, 0).mid(), -255);
        assert_eq!(Sharpen::new(255).amount(), 100);
        assert_eq!(Blur::new(255).radius(), 64);
        assert_eq!(Vignette::new(255, 255).amount(), 100);
        assert_eq!(Vignette::new(255, 255).radius(), 100);
        assert_eq!(Grain::new(255).amount(), 100);
    }

    #[test]
    fn chroma_key_replaces_green_with_the_fill_and_leaves_red() {
        let mut frame = Frame::new(2, 1, 0);
        frame.set_pixel(0, 0, [0, 255, 0, 200]);
        frame.set_pixel(1, 0, [255, 0, 0, 90]);

        ChromaKey::default().apply(&mut frame);

        // Green matches the default 120 degree key hue and becomes the black fill.
        assert_eq!(frame.pixel(0, 0), Some([0, 0, 0, 200]));
        // Red is 120 degrees away, well outside the 30 degree tolerance: untouched.
        assert_eq!(frame.pixel(1, 0), Some([255, 0, 0, 90]));
    }

    #[test]
    fn chroma_key_blends_toward_a_non_black_fill() {
        let mut frame = Frame::new(1, 1, 0);
        frame.set_pixel(0, 0, [0, 255, 0, 255]);

        ChromaKey::new(120, 30, 10, 20, [100, 50, 25]).apply(&mut frame);

        // A fully keyed pixel lands exactly on the fill; alpha is kept.
        assert_eq!(frame.pixel(0, 0), Some([100, 50, 25, 255]));
    }

    #[test]
    fn chroma_key_spill_suppression_pulls_the_edge_colour_back() {
        // A pixel just outside the key (tolerance 0) is not replaced, but its
        // green fringe is pulled toward the other two channels when spill is
        // on. The same pixel without spill is untouched.
        let mut frame = Frame::new(1, 1, 0);
        frame.set_pixel(0, 0, [100, 200, 50, 255]);
        ChromaKey::new(120, 0, 0, 0, [0, 0, 0]).apply(&mut frame);
        assert_eq!(frame.pixel(0, 0), Some([100, 200, 50, 255]));

        let mut spilled = Frame::new(1, 1, 0);
        spilled.set_pixel(0, 0, [100, 200, 50, 255]);
        ChromaKey::new(120, 0, 0, 0, [0, 0, 0])
            .with_spill(100)
            .apply(&mut spilled);
        assert_eq!(spilled.pixel(0, 0), Some([100, 75, 50, 255]));
    }

    #[test]
    fn chroma_key_clamps_its_controls_when_built() {
        let keyed = ChromaKey::new(9_999, 255, 255, 255, [0, 0, 0]);
        assert_eq!(keyed.hue(), 359);
        assert_eq!(keyed.tolerance(), 100);
        assert_eq!(keyed.softness(), 100);
        assert_eq!(keyed.min_sat(), 100);
    }

    #[test]
    fn cartoon_posterizes_to_the_requested_levels() {
        let mut frame = Frame::new(2, 1, 0);
        frame.set_pixel(0, 0, [100, 100, 100, 255]);
        frame.set_pixel(1, 0, [200, 200, 200, 255]);

        // Threshold 255 keeps the flat frame from edge darkening.
        Cartoon::new(2, 40, 255).apply(&mut frame);
        assert_eq!(frame.pixel(0, 0), Some([0, 0, 0, 255]));
        assert_eq!(frame.pixel(1, 0), Some([255, 255, 255, 255]));
    }

    #[test]
    fn cartoon_darkens_an_edge() {
        // A hard vertical edge: two black pixels then two white ones.
        let mut frame = Frame::new(4, 1, 0);
        for x in 0..4 {
            let value = if x < 2 { 0 } else { 255 };
            frame.set_pixel(x, 0, [value, value, value, 255]);
        }

        // levels 64 keeps 0 and 255; a 100% edge darkens the boundary pixel.
        Cartoon::new(64, 100, 30).apply(&mut frame);
        assert_eq!(
            frame.pixel(2, 0),
            Some([0, 0, 0, 255]),
            "edge pixel darkened"
        );
        assert_eq!(
            frame.pixel(3, 0),
            Some([255, 255, 255, 255]),
            "interior kept"
        );
        assert_eq!(frame.pixel(0, 0), Some([0, 0, 0, 255]));
    }

    #[test]
    fn cartoon_matches_the_slow_float_reference() {
        // The reference is the original algorithm: a full-frame copy, a luma
        // lookup per Sobel tap and an f64 sqrt for the magnitude. The rewrite
        // must produce identical bytes, so a regression in the luma plane, the
        // Sobel window, the edge decision or the posterize LUT is caught here.
        fn slow(frame: &Frame, levels: i32, edge: i32, threshold: i32) -> Frame {
            let width = frame.width;
            let height = frame.height;
            let stride = frame.stride;
            let source = frame.data.clone();
            let luma = |x: u32, y: u32| -> i32 {
                let base = y as usize * stride + x as usize * BYTES_PER_PIXEL;
                i32::from(rec709_luma(
                    source[base],
                    source[base + 1],
                    source[base + 2],
                ))
            };
            let mut out = frame.clone();
            for y in 0..height {
                let y0 = y.saturating_sub(1);
                let y2 = (y + 1).min(height - 1);
                let row = out.visible_row_mut(y);
                for x in 0..width {
                    let x0 = x.saturating_sub(1);
                    let x2 = (x + 1).min(width - 1);
                    let gx = (luma(x2, y0) + 2 * luma(x2, y) + luma(x2, y2))
                        - (luma(x0, y0) + 2 * luma(x0, y) + luma(x0, y2));
                    let gy = (luma(x0, y2) + 2 * luma(x, y2) + luma(x2, y2))
                        - (luma(x0, y0) + 2 * luma(x, y0) + luma(x2, y0));
                    let magnitude = ((gx * gx + gy * gy) as f64).sqrt();
                    let normalized = (magnitude * 255.0 / 1442.5) as i32;
                    let edge_hit = normalized >= threshold;
                    let base = y as usize * stride + x as usize * BYTES_PER_PIXEL;
                    let out_base = x as usize * BYTES_PER_PIXEL;
                    for channel in 0..3 {
                        let mut value = i32::from(posterize(source[base + channel], levels));
                        if edge_hit {
                            value = value * (100 - edge) / 100;
                        }
                        row[out_base + channel] = value.clamp(0, 255) as u8;
                    }
                }
            }
            out
        }

        let sizes = [
            (1u32, 1u32),
            (1, 5),
            (5, 1),
            (3, 2),
            (13, 9),
            (17, 6),
            (32, 18),
        ];
        let controls = [
            (6u8, 40u8, 60u8),
            (2, 0, 0),
            (64, 100, 255),
            (5, 73, 30),
            (3, 50, 120),
        ];
        for (i, &(width, height)) in sizes.iter().enumerate() {
            // Alternate packed and padded rows so the padding check rides along.
            let stride = width as usize * BYTES_PER_PIXEL + (i % 2) * 8;
            let mut data = vec![0u8; stride * height as usize];
            for y in 0..height as usize {
                for x in 0..width as usize {
                    let base = y * stride + x * BYTES_PER_PIXEL;
                    data[base] = ((x * 37 + y * 11 + i * 7) % 256) as u8;
                    data[base + 1] = ((x * 5 + y * 53 + i * 13) % 256) as u8;
                    data[base + 2] = ((x * 91 + y * 3 + i * 29) % 256) as u8;
                    data[base + 3] = 200 + ((x + y + i) % 55) as u8;
                }
                for pad in width as usize * BYTES_PER_PIXEL..stride {
                    data[y * stride + pad] = 0xAB;
                }
            }
            let original = Frame::from_rgba(width, height, stride, 0, data).unwrap();
            for &(levels, edge, threshold) in &controls {
                let cartoon = Cartoon::new(levels, edge, threshold);
                let mut optimized = original.clone();
                cartoon.apply(&mut optimized);
                let reference = slow(
                    &original,
                    i32::from(cartoon.levels()),
                    i32::from(cartoon.edge()),
                    i32::from(cartoon.threshold()),
                );
                assert_eq!(
                    optimized, reference,
                    "{width}x{height} levels {levels} edge {edge} threshold {threshold}"
                );
            }
        }
    }

    #[test]
    fn cartoon_clamps_its_controls_when_built() {
        let cartoon = Cartoon::new(0, 255, 255);
        assert_eq!(cartoon.levels(), 2);
        assert_eq!(cartoon.edge(), 100);
        assert_eq!(cartoon.threshold(), 255);
        assert_eq!(Cartoon::new(255, 0, 0).levels(), 64);
        assert_eq!(Cartoon::default().levels(), 6);
    }

    #[test]
    fn sepia_at_zero_mix_is_the_identity() {
        let mut frame = rgb_frame(2, 2);
        let before = frame.clone();
        Sepia::new(0).apply(&mut frame);
        assert_eq!(frame, before);
    }

    #[test]
    fn sepia_full_mix_moves_red_toward_the_matrix() {
        let mut frame = Frame::new(1, 1, 0);
        frame.set_pixel(0, 0, [255, 0, 0, 200]);

        Sepia::new(100).apply(&mut frame);

        // Red through the classic matrix, integer-divided by 1000.
        assert_eq!(frame.pixel(0, 0), Some([100, 88, 69, 200]));
    }

    #[test]
    fn sepia_mix_lerps_between_original_and_matrix() {
        let mut frame = Frame::new(1, 1, 0);
        frame.set_pixel(0, 0, [255, 0, 0, 255]);

        Sepia::new(50).apply(&mut frame);

        // Halfway from (255, 0, 0) to (100, 88, 69): (178, 44, 34).
        assert_eq!(frame.pixel(0, 0), Some([178, 44, 34, 255]));
    }

    #[test]
    fn colourize_at_zero_strength_is_the_identity() {
        let mut frame = rgb_frame(2, 2);
        let before = frame.clone();
        Colourize::new(0).apply(&mut frame);
        assert_eq!(frame, before);
    }

    #[test]
    fn colourize_full_strength_tints_gray_and_keeps_luma() {
        let mut frame = Frame::new(1, 1, 0);
        frame.set_pixel(0, 0, [128, 128, 128, 200]);

        Colourize::new(100).apply(&mut frame);

        let [r, g, b, a] = frame.pixel(0, 0).expect("pixel in range");
        assert_eq!(a, 200, "alpha is preserved");
        assert!(
            !(r == g && g == b),
            "a mid-gray is tinted off neutral, got {r},{g},{b}"
        );
        let luma = i32::from(rec709_luma(r, g, b));
        assert!(
            (luma - 128).abs() <= 3,
            "tint keeps the luma near 128, got {luma}"
        );
    }

    #[test]
    fn sepia_and_colourize_clamp_their_controls_when_built() {
        assert_eq!(Sepia::new(255).mix(), 100);
        assert_eq!(Colourize::new(255).strength(), 100);
    }
}
