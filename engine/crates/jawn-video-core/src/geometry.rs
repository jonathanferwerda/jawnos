//! Geometry: the stage that is allowed to change a frame's shape.
//!
//! [`Effect`](crate::Effect) deliberately cannot change width, height, stride
//! or format, so `crop`, `scale` and `rotate` live here instead. A
//! [`GeometryPlan`] is an ordered list of [`GeometryOp`]s; each op consumes one
//! [`Frame`] and returns the next, preserving the presentation timestamp.
//!
//! The scaler is nearest-neighbour on integer pixel coordinates. That keeps
//! this slice dependency-free and deterministic; a later phase can add a
//! separable filter behind the same op names. `fit` keeps the source's aspect
//! ratio inside the requested box, `fill` covers the box (centre-cropping the
//! source) and `stretch` maps the whole source onto the requested size.
//!
//! Every output is capped at [`MAX_OUTPUT_BYTES`] so an untrusted plan cannot
//! ask the engine to allocate without bound. An empty plan is the identity.

use std::fmt;

use crate::{Frame, BYTES_PER_PIXEL};

/// The largest frame a geometry stage will allocate: 64 MiB.
pub const MAX_OUTPUT_BYTES: usize = 64 * 1024 * 1024;

/// The largest width or height a single geometry control may name.
pub const MAX_DIMENSION: u32 = 16_384;

/// How [`GeometryOp::Scale`] maps the source into the requested box.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum ScaleMode {
    /// Aspect-preserving, as large as fits inside the requested box.
    Fit,
    /// Aspect-preserving, covering the box and centre-cropping the source.
    Fill,
    /// Map the whole source onto the requested size without preserving aspect.
    Stretch,
}

impl ScaleMode {
    /// Parse the wire name used by the plan.
    pub fn from_wire(name: &str) -> Option<Self> {
        match name {
            "fit" => Some(ScaleMode::Fit),
            "fill" => Some(ScaleMode::Fill),
            "stretch" => Some(ScaleMode::Stretch),
            _ => None,
        }
    }

    /// Parse the numeric control form (`0` fit, `1` fill, `2` stretch).
    pub fn from_control(value: i64) -> Option<Self> {
        match value {
            0 => Some(ScaleMode::Fit),
            1 => Some(ScaleMode::Fill),
            2 => Some(ScaleMode::Stretch),
            _ => None,
        }
    }

    /// The wire name this mode writes.
    pub const fn as_str(self) -> &'static str {
        match self {
            ScaleMode::Fit => "fit",
            ScaleMode::Fill => "fill",
            ScaleMode::Stretch => "stretch",
        }
    }
}

/// One shape-changing operation.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum GeometryOp {
    /// Keep the visible rectangle, clamped to the source frame.
    Crop {
        /// Left edge.
        x: u32,
        /// Top edge.
        y: u32,
        /// Visible width.
        width: u32,
        /// Visible height.
        height: u32,
    },
    /// Resize using nearest-neighbour sampling.
    Scale {
        /// Requested width.
        width: u32,
        /// Requested height.
        height: u32,
        /// How the source is mapped into the box.
        mode: ScaleMode,
    },
    /// Quarter turns; the value is taken modulo four.
    Rotate {
        /// Number of clockwise quarter turns.
        turns: u32,
    },
}

impl GeometryOp {
    /// The wire name shared by the plan and the status line.
    pub const fn name(&self) -> &'static str {
        match self {
            GeometryOp::Crop { .. } => "crop",
            GeometryOp::Scale { .. } => "scale",
            GeometryOp::Rotate { .. } => "rotate",
        }
    }

    /// Apply this op to one frame.
    pub fn apply(&self, frame: Frame) -> Result<Frame, GeometryError> {
        match self {
            GeometryOp::Crop {
                x,
                y,
                width,
                height,
            } => crop(frame, *x, *y, *width, *height),
            GeometryOp::Scale {
                width,
                height,
                mode,
            } => scale(frame, *width, *height, *mode),
            GeometryOp::Rotate { turns } => rotate(frame, *turns),
        }
    }
}

/// An ordered geometry chain. Empty is the identity.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct GeometryPlan {
    /// The ops in chain order.
    pub ops: Vec<GeometryOp>,
}

impl GeometryPlan {
    /// An empty plan.
    pub fn new() -> Self {
        Self::default()
    }

    /// Append one op, builder style.
    pub fn push(&mut self, op: GeometryOp) -> &mut Self {
        self.ops.push(op);
        self
    }

    /// How many ops run.
    pub fn len(&self) -> usize {
        self.ops.len()
    }

    /// True when the chain changes nothing.
    pub fn is_empty(&self) -> bool {
        self.ops.is_empty()
    }

    /// The op names in chain order.
    pub fn names(&self) -> Vec<&'static str> {
        self.ops.iter().map(GeometryOp::name).collect()
    }

    /// Apply the chain in order, preserving the frame's `pts`.
    pub fn apply(&self, mut frame: Frame) -> Result<Frame, GeometryError> {
        for op in &self.ops {
            frame = op.apply(frame)?;
        }
        Ok(frame)
    }

    /// Walk the chain by dimensions only, without allocating pixels.
    ///
    /// The control path uses this to refuse a plan whose declared output would
    /// exceed [`MAX_OUTPUT_BYTES`] before a worker ever runs.
    pub fn output_dimensions(&self, width: u32, height: u32) -> Result<(u32, u32), GeometryError> {
        let (mut width, mut height) = (width, height);
        check_dimensions("source", width, height)?;
        for op in &self.ops {
            match op {
                GeometryOp::Crop {
                    x,
                    y,
                    width: crop_width,
                    height: crop_height,
                } => {
                    let x = (*x).min(width);
                    let y = (*y).min(height);
                    width = (*crop_width).min(width - x);
                    height = (*crop_height).min(height - y);
                    if width == 0 || height == 0 {
                        return Err(GeometryError::EmptyCrop);
                    }
                }
                GeometryOp::Scale {
                    width: target_width,
                    height: target_height,
                    mode,
                } => {
                    let (target_width, target_height, _) =
                        scale_target(width, height, *target_width, *target_height, *mode)?;
                    width = target_width;
                    height = target_height;
                }
                GeometryOp::Rotate { turns } => {
                    if turns % 2 == 1 {
                        std::mem::swap(&mut width, &mut height);
                    }
                }
            }
            check_dimensions(op.name(), width, height)?;
        }
        Ok((width, height))
    }
}

/// Why a geometry op could not produce a frame.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum GeometryError {
    /// The operation produced a zero-width or zero-height picture.
    ZeroDimension {
        /// The op that produced it.
        op: &'static str,
    },
    /// A crop rectangle lies wholly outside the frame.
    EmptyCrop,
    /// The output would exceed [`MAX_OUTPUT_BYTES`].
    OutputTooLarge {
        /// The output width.
        width: u32,
        /// The output height.
        height: u32,
        /// The byte cap that was exceeded.
        max_bytes: usize,
    },
    /// The output size cannot be represented in `usize`.
    SizeOverflow,
}

impl fmt::Display for GeometryError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            GeometryError::ZeroDimension { op } => {
                write!(f, "{op} produced a zero-width or zero-height frame")
            }
            GeometryError::EmptyCrop => write!(f, "the crop rectangle is empty"),
            GeometryError::OutputTooLarge {
                width,
                height,
                max_bytes,
            } => write!(
                f,
                "a {width}x{height} frame needs more than {max_bytes} bytes"
            ),
            GeometryError::SizeOverflow => write!(f, "the frame size overflows the address space"),
        }
    }
}

impl std::error::Error for GeometryError {}

/// A source rectangle selected by `fill` before it is mapped onto the box.
#[derive(Clone, Copy, Debug)]
struct Rect {
    x: u32,
    y: u32,
    width: u32,
    height: u32,
}

fn crop(frame: Frame, x: u32, y: u32, width: u32, height: u32) -> Result<Frame, GeometryError> {
    let source_width = frame.width();
    let source_height = frame.height();
    let x = x.min(source_width);
    let y = y.min(source_height);
    let width = width.min(source_width - x);
    let height = height.min(source_height - y);
    if width == 0 || height == 0 {
        return Err(GeometryError::EmptyCrop);
    }

    let pts = frame.pts();
    let mut output = new_frame("crop", width, height, pts)?;
    for dy in 0..height {
        for dx in 0..width {
            if let Some(pixel) = frame.pixel(x + dx, y + dy) {
                output.set_pixel(dx, dy, pixel);
            }
        }
    }
    Ok(output)
}

fn scale(
    frame: Frame,
    width: u32,
    height: u32,
    mode: ScaleMode,
) -> Result<Frame, GeometryError> {
    let source_width = frame.width();
    let source_height = frame.height();
    let (target_width, target_height, source) =
        scale_target(source_width, source_height, width, height, mode)?;
    let pts = frame.pts();
    let mut output = new_frame("scale", target_width, target_height, pts)?;

    // Nearest neighbour: the source coordinate is the destination coordinate
    // scaled by the source rectangle's size over the target size. Integers only.
    for dy in 0..target_height {
        let sy = source.y + (u64::from(dy) * u64::from(source.height) / u64::from(target_height))
            as u32;
        for dx in 0..target_width {
            let sx = source.x
                + (u64::from(dx) * u64::from(source.width) / u64::from(target_width)) as u32;
            if let Some(pixel) = frame.pixel(sx, sy) {
                output.set_pixel(dx, dy, pixel);
            }
        }
    }
    Ok(output)
}

/// The output dimensions and the source rectangle a scale op reads.
fn scale_target(
    source_width: u32,
    source_height: u32,
    width: u32,
    height: u32,
    mode: ScaleMode,
) -> Result<(u32, u32, Rect), GeometryError> {
    if width == 0 || height == 0 {
        return Err(GeometryError::ZeroDimension { op: "scale" });
    }
    if source_width == 0 || source_height == 0 {
        return Err(GeometryError::ZeroDimension { op: "scale" });
    }
    let sw = u64::from(source_width);
    let sh = u64::from(source_height);
    let bw = u64::from(width);
    let bh = u64::from(height);
    let full = Rect {
        x: 0,
        y: 0,
        width: source_width,
        height: source_height,
    };

    let (target_width, target_height, source) = match mode {
        ScaleMode::Stretch => (width, height, full),
        ScaleMode::Fit => {
            // Compare sw/sh with bw/bh without dividing. A source wider than
            // the box is width-limited; otherwise it is height-limited.
            if sw * bh > sh * bw {
                let fitted = (bw * sh / sw).max(1).min(bh) as u32;
                (width, fitted, full)
            } else {
                let fitted = (bh * sw / sh).max(1).min(bw) as u32;
                (fitted, height, full)
            }
        }
        ScaleMode::Fill => {
            // Cover the box: crop the source to the box's aspect ratio.
            let (crop_width, crop_height) = if sw * bh > sh * bw {
                ((sh * bw / bh).max(1).min(sw) as u32, source_height)
            } else {
                (source_width, (sw * bh / bw).max(1).min(sh) as u32)
            };
            let x = (source_width - crop_width) / 2;
            let y = (source_height - crop_height) / 2;
            (
                width,
                height,
                Rect {
                    x,
                    y,
                    width: crop_width,
                    height: crop_height,
                },
            )
        }
    };
    Ok((target_width, target_height, source))
}

fn rotate(frame: Frame, turns: u32) -> Result<Frame, GeometryError> {
    let turns = turns % 4;
    if turns == 0 {
        return Ok(frame);
    }

    let source_width = frame.width();
    let source_height = frame.height();
    let (target_width, target_height) = if turns % 2 == 1 {
        (source_height, source_width)
    } else {
        (source_width, source_height)
    };
    let pts = frame.pts();
    let mut output = new_frame("rotate", target_width, target_height, pts)?;

    for y in 0..source_height {
        for x in 0..source_width {
            let (dx, dy) = match turns {
                // Clockwise: the top row becomes the right column.
                1 => (source_height - 1 - y, x),
                // Half turn: both axes reverse.
                2 => (source_width - 1 - x, source_height - 1 - y),
                // Counter-clockwise: the top row becomes the left column.
                _ => (y, source_width - 1 - x),
            };
            if let Some(pixel) = frame.pixel(x, y) {
                output.set_pixel(dx, dy, pixel);
            }
        }
    }
    Ok(output)
}

/// Allocate a zeroed output frame, enforcing the zero and byte caps.
fn new_frame(
    op: &'static str,
    width: u32,
    height: u32,
    pts: i64,
) -> Result<Frame, GeometryError> {
    let (stride, len) = dimensions(op, width, height)?;
    let data = vec![0u8; len];
    Frame::from_rgba(width, height, stride, pts, data).map_err(|_| GeometryError::SizeOverflow)
}

fn check_dimensions(op: &'static str, width: u32, height: u32) -> Result<(), GeometryError> {
    dimensions(op, width, height).map(|_| ())
}

fn dimensions(
    op: &'static str,
    width: u32,
    height: u32,
) -> Result<(usize, usize), GeometryError> {
    if width == 0 || height == 0 {
        return Err(GeometryError::ZeroDimension { op });
    }
    let stride = (width as usize)
        .checked_mul(BYTES_PER_PIXEL)
        .ok_or(GeometryError::SizeOverflow)?;
    let len = stride
        .checked_mul(height as usize)
        .ok_or(GeometryError::SizeOverflow)?;
    if len > MAX_OUTPUT_BYTES {
        return Err(GeometryError::OutputTooLarge {
            width,
            height,
            max_bytes: MAX_OUTPUT_BYTES,
        });
    }
    Ok((stride, len))
}

#[cfg(test)]
mod tests {
    use super::*;

    fn frame(width: u32, height: u32, pts: i64) -> Frame {
        Frame::new(width, height, pts)
    }

    fn filled(width: u32, height: u32, value: u8, pts: i64) -> Frame {
        let mut frame = Frame::new(width, height, pts);
        for y in 0..height {
            for x in 0..width {
                frame.set_pixel(x, y, [value, value, value, 255]);
            }
        }
        frame
    }

    #[test]
    fn crop_keeps_the_visible_rectangle_and_its_pts() {
        // A 4x4 frame whose red channel is the pixel's x and green is its y.
        let mut source = frame(4, 4, 1234);
        for y in 0..4 {
            for x in 0..4 {
                source.set_pixel(x, y, [x as u8, y as u8, 9, 255]);
            }
        }

        let plan = GeometryPlan {
            ops: vec![GeometryOp::Crop {
                x: 1,
                y: 1,
                width: 2,
                height: 2,
            }],
        };
        let cropped = plan.apply(source).expect("a valid crop");

        assert_eq!((cropped.width(), cropped.height()), (2, 2));
        assert_eq!(cropped.stride(), 8);
        assert_eq!(cropped.pts(), 1234);
        assert_eq!(cropped.pixel(0, 0), Some([1, 1, 9, 255]));
        assert_eq!(cropped.pixel(1, 1), Some([2, 2, 9, 255]));
    }

    #[test]
    fn crop_clamps_to_the_frame_and_rejects_an_empty_rectangle() {
        let plan = GeometryPlan {
            ops: vec![GeometryOp::Crop {
                x: 3,
                y: 3,
                width: 99,
                height: 99,
            }],
        };
        let cropped = plan.apply(filled(4, 4, 7, 0)).expect("a clamped crop");
        assert_eq!((cropped.width(), cropped.height()), (1, 1));

        let outside = GeometryPlan {
            ops: vec![GeometryOp::Crop {
                x: 4,
                y: 0,
                width: 2,
                height: 2,
            }],
        };
        assert_eq!(
            outside.apply(filled(4, 4, 7, 0)),
            Err(GeometryError::EmptyCrop)
        );
    }

    #[test]
    fn stretch_scales_up_and_down_by_nearest_neighbour() {
        let mut source = frame(2, 2, 0);
        source.set_pixel(0, 0, [1, 1, 1, 255]);
        source.set_pixel(1, 0, [2, 2, 2, 255]);
        source.set_pixel(0, 1, [3, 3, 3, 255]);
        source.set_pixel(1, 1, [4, 4, 4, 255]);

        let up = GeometryPlan {
            ops: vec![GeometryOp::Scale {
                width: 4,
                height: 4,
                mode: ScaleMode::Stretch,
            }],
        }
        .apply(source.clone())
        .expect("a valid upscale");
        assert_eq!((up.width(), up.height()), (4, 4));
        assert_eq!(up.pixel(0, 0), Some([1, 1, 1, 255]));
        assert_eq!(up.pixel(3, 0), Some([2, 2, 2, 255]));
        assert_eq!(up.pixel(0, 3), Some([3, 3, 3, 255]));
        assert_eq!(up.pixel(3, 3), Some([4, 4, 4, 255]));

        let down = GeometryPlan {
            ops: vec![GeometryOp::Scale {
                width: 1,
                height: 1,
                mode: ScaleMode::Stretch,
            }],
        }
        .apply(source)
        .expect("a valid downscale");
        assert_eq!((down.width(), down.height()), (1, 1));
        assert_eq!(down.pixel(0, 0), Some([1, 1, 1, 255]));
    }

    #[test]
    fn fit_preserves_the_source_aspect_ratio_inside_the_box() {
        let wide = GeometryPlan {
            ops: vec![GeometryOp::Scale {
                width: 4,
                height: 4,
                mode: ScaleMode::Fit,
            }],
        }
        .apply(filled(4, 2, 10, 0))
        .expect("a valid fit");
        assert_eq!((wide.width(), wide.height()), (4, 2));

        let tall = GeometryPlan {
            ops: vec![GeometryOp::Scale {
                width: 4,
                height: 4,
                mode: ScaleMode::Fit,
            }],
        }
        .apply(filled(2, 4, 10, 0))
        .expect("a valid fit");
        assert_eq!((tall.width(), tall.height()), (2, 4));
    }

    #[test]
    fn fill_covers_the_box_and_centre_crops_the_source() {
        // The source is 4x2; a 2x2 box takes the middle two columns.
        let mut source = frame(4, 2, 0);
        for x in 0..4 {
            source.set_pixel(x, 0, [x as u8, 0, 0, 255]);
            source.set_pixel(x, 1, [x as u8, 0, 0, 255]);
        }
        let filled = GeometryPlan {
            ops: vec![GeometryOp::Scale {
                width: 2,
                height: 2,
                mode: ScaleMode::Fill,
            }],
        }
        .apply(source)
        .expect("a valid fill");
        assert_eq!((filled.width(), filled.height()), (2, 2));
        // Centre crop starts at x = 1.
        assert_eq!(filled.pixel(0, 0), Some([1, 0, 0, 255]));
        assert_eq!(filled.pixel(1, 1), Some([2, 0, 0, 255]));
    }

    #[test]
    fn stretch_uses_the_requested_dimensions_without_fit() {
        let stretched = GeometryPlan {
            ops: vec![GeometryOp::Scale {
                width: 3,
                height: 5,
                mode: ScaleMode::Stretch,
            }],
        }
        .apply(filled(2, 2, 0, 0))
        .expect("a valid stretch");
        assert_eq!((stretched.width(), stretched.height()), (3, 5));
    }

    #[test]
    fn rotate_quarter_turns_reorder_pixels_and_swap_dimensions() {
        // A 2x1 frame: [a, b].
        let mut source = frame(2, 1, 77);
        source.set_pixel(0, 0, [1, 0, 0, 255]);
        source.set_pixel(1, 0, [2, 0, 0, 255]);

        let one = GeometryOp::Rotate { turns: 1 }
            .apply(source.clone())
            .expect("a quarter turn");
        assert_eq!((one.width(), one.height()), (1, 2));
        assert_eq!(one.pts(), 77);
        assert_eq!(one.pixel(0, 0), Some([1, 0, 0, 255]));
        assert_eq!(one.pixel(0, 1), Some([2, 0, 0, 255]));

        let three = GeometryOp::Rotate { turns: 3 }
            .apply(source.clone())
            .expect("a three-quarter turn");
        assert_eq!((three.width(), three.height()), (1, 2));
        assert_eq!(three.pixel(0, 0), Some([2, 0, 0, 255]));
        assert_eq!(three.pixel(0, 1), Some([1, 0, 0, 255]));

        // Two turns and four turns keep the shape; four is the identity.
        let two = GeometryOp::Rotate { turns: 2 }
            .apply(source.clone())
            .expect("a half turn");
        assert_eq!((two.width(), two.height()), (2, 1));
        assert_eq!(two.pixel(0, 0), Some([2, 0, 0, 255]));

        let four = GeometryOp::Rotate { turns: 4 }
            .apply(source.clone())
            .expect("four turns");
        assert_eq!(four, source);
    }

    #[test]
    fn empty_is_the_identity_and_an_ordered_chain_runs_in_order() {
        let source = filled(4, 4, 5, 42);
        assert_eq!(
            GeometryPlan::new().apply(source.clone()),
            Ok(source.clone())
        );

        let mut chained = GeometryPlan::new();
        chained.push(GeometryOp::Crop {
            x: 1,
            y: 1,
            width: 2,
            height: 2,
        });
        chained.push(GeometryOp::Scale {
            width: 4,
            height: 4,
            mode: ScaleMode::Stretch,
        });
        let output = chained.apply(source).expect("a valid chain");
        assert_eq!((output.width(), output.height()), (4, 4));
        assert_eq!(output.pts(), 42);
    }

    #[test]
    fn zero_and_oversized_outputs_are_rejected() {
        assert_eq!(
            GeometryOp::Scale {
                width: 0,
                height: 4,
                mode: ScaleMode::Stretch,
            }
            .apply(filled(2, 2, 0, 0)),
            Err(GeometryError::ZeroDimension { op: "scale" })
        );
        assert!(matches!(
            GeometryOp::Scale {
                width: 20_000,
                height: 20_000,
                mode: ScaleMode::Stretch,
            }
            .apply(filled(2, 2, 0, 0)),
            Err(GeometryError::OutputTooLarge { .. })
        ));
        assert_eq!(
            GeometryOp::Scale {
                width: 2,
                height: 2,
                mode: ScaleMode::Fit,
            }
            .apply(Frame::new(0, 0, 0)),
            Err(GeometryError::ZeroDimension { op: "scale" })
        );
    }

    #[test]
    fn output_dimensions_walks_the_chain_without_allocating() {
        let mut plan = GeometryPlan::new();
        plan.push(GeometryOp::Crop {
            x: 0,
            y: 0,
            width: 8,
            height: 4,
        });
        plan.push(GeometryOp::Rotate { turns: 1 });
        assert_eq!(plan.output_dimensions(16, 16), Ok((4, 8)));

        let oversized = GeometryPlan {
            ops: vec![GeometryOp::Scale {
                width: 16_384,
                height: 16_384,
                mode: ScaleMode::Stretch,
            }],
        };
        assert!(matches!(
            oversized.output_dimensions(16, 16),
            Err(GeometryError::OutputTooLarge { .. })
        ));
    }
}
