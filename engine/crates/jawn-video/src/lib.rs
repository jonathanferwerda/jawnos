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
//!   [`TestPatternSource`], [`PngFileSink`] and [`VideoPlan`]. Still to come:
//!   the GStreamer file source, the engine `video` command and the browser
//!   consumer.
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

mod context;
mod plan;
mod sink;
mod source;

pub use context::{pts_ns_to_samples, samples_to_pts_ns, FrameContext};
pub use plan::{
    is_known_effect, ControlChange, DroppedEffect, Insert, PlanProblem, PlanRepair, VideoPlan,
    BRIGHTNESS_MAX, BRIGHTNESS_MIN, SUPPORTED_EFFECTS,
};
pub use sink::{encode_png, PngFileSink, Sink, SinkError};
pub use source::{FrameRate, Source, SourceError, SourceInfo, TestPattern, TestPatternSource};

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
        let need = stride.checked_mul(height as usize).ok_or(FrameError::TooLarge)?;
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
        let dir = std::env::temp_dir().join(format!(
            "jawn-video-seam-{}",
            std::process::id()
        ));
        let mut source = TestPatternSource::bars(2, 2, FrameRate::hz(30), Some(1));
        let mut sink = PngFileSink::new(&dir, "seam");

        let frame = source
            .next_frame()
            .expect("the test source never errors")
            .expect("one frame is configured");
        sink.write(&frame).expect("write the frame as a PNG");

        let bytes = std::fs::read(sink.path_for(0)).expect("read the written file");
        assert_eq!(&bytes[..8], &[0x89, b'P', b'N', b'G', 0x0D, 0x0A, 0x1A, 0x0A]);
        std::fs::remove_dir_all(&dir).ok();
    }
}
