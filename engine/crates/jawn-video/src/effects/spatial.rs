//! Spatial pedals: a 2D transform (pan, zoom, rotate) and a feathered shape
//! mask. Both preserve the frame's dimensions and timestamp.

use crate::{Effect, Frame, BYTES_PER_PIXEL};

/// The widest feather band, in pixels, reached at `feather = 100`.
const FEATHER_MAX_PX: f32 = 16.0;

/// Pan, zoom and rotate the picture around its centre.
///
/// Every destination pixel is inverse-mapped back through the transform and
/// bilinearly sampled from the source; samples wholly outside the frame are
/// black with the destination pixel's alpha kept. `x` and `y` are percentages
/// of the frame's width and height (`-100..=100`), `zoom` is a percentage where
/// `100` is the identity (`0..=400`) and `rotate` is degrees (`-180..=180`).
/// All four are clamped when the effect is built. `zoom = 0` gives a black
/// frame, and the all-zero identity is exact.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Transform2d {
    x: i16,
    y: i16,
    zoom: u16,
    rotate: i16,
}

impl Transform2d {
    /// Build the transform, clamping each control to its meaningful range.
    pub fn new(x: i16, y: i16, zoom: u16, rotate: i16) -> Self {
        Self {
            x: x.clamp(-100, 100),
            y: y.clamp(-100, 100),
            zoom: zoom.min(400),
            rotate: rotate.clamp(-180, 180),
        }
    }
}

impl Effect for Transform2d {
    fn name(&self) -> &'static str {
        "transform"
    }

    fn apply(&self, frame: &mut Frame) {
        let width = frame.width();
        let height = frame.height();
        if width == 0 || height == 0 {
            return;
        }
        if self.x == 0 && self.y == 0 && self.zoom == 100 && self.rotate == 0 {
            return;
        }

        let stride = frame.stride();
        let source = frame.data().to_vec();

        if self.zoom == 0 {
            for y in 0..height {
                for x in 0..width {
                    let offset = y as usize * stride + x as usize * BYTES_PER_PIXEL;
                    let alpha = source[offset + 3];
                    frame.set_pixel(x, y, [0, 0, 0, alpha]);
                }
            }
            return;
        }

        let w = width as f32;
        let h = height as f32;
        let cx = w / 2.0;
        let cy = h / 2.0;
        let scale = f32::from(self.zoom) / 100.0;
        let (sin_t, cos_t) = f32::from(self.rotate).to_radians().sin_cos();
        let tx = f32::from(self.x) / 100.0 * w;
        let ty = f32::from(self.y) / 100.0 * h;

        for y in 0..height {
            for x in 0..width {
                let dx = x as f32 - cx - tx;
                let dy = y as f32 - cy - ty;
                let rx = dx * cos_t + dy * sin_t;
                let ry = -dx * sin_t + dy * cos_t;
                let sx = cx + rx / scale;
                let sy = cy + ry / scale;
                let pixel = match sample_bilinear(&source, stride, width, height, sx, sy) {
                    Some(sample) => [
                        to_u8(sample[0]),
                        to_u8(sample[1]),
                        to_u8(sample[2]),
                        to_u8(sample[3]),
                    ],
                    None => {
                        let offset = y as usize * stride + x as usize * BYTES_PER_PIXEL;
                        [0, 0, 0, source[offset + 3]]
                    }
                };
                frame.set_pixel(x, y, pixel);
            }
        }
    }
}

/// A rectangle or ellipse that masks everything outside it.
///
/// `shape` is `0` for a rectangle and `1` for an ellipse (any other value is a
/// rectangle). `x` and `y` are the top-left corner as percentages of the frame
/// (`0..=100`), `width` and `height` are percentages (`1..=100`, clamped),
/// `feather` softens the edge with a smooth pixel ramp (`0..=100`) and `invert`
/// swaps inside and outside (`0` or `1`). Inside, RGB and alpha are kept;
/// outside, RGB is scaled to black and alpha to zero. A full-frame rectangle
/// with no feather and no invert is the identity.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct ShapeMask {
    shape: u8,
    x: u8,
    y: u8,
    width: u8,
    height: u8,
    feather: u8,
    invert: bool,
}

impl ShapeMask {
    /// Build the mask, clamping each control to its meaningful range.
    pub fn new(shape: u8, x: u8, y: u8, width: u8, height: u8, feather: u8, invert: u8) -> Self {
        Self {
            shape: if shape == 1 { 1 } else { 0 },
            x: x.min(100),
            y: y.min(100),
            width: width.clamp(1, 100),
            height: height.clamp(1, 100),
            feather: feather.min(100),
            invert: invert != 0,
        }
    }
}

impl Effect for ShapeMask {
    fn name(&self) -> &'static str {
        "shape_mask"
    }

    fn apply(&self, frame: &mut Frame) {
        let width = frame.width();
        let height = frame.height();
        if width == 0 || height == 0 {
            return;
        }

        let w = width as f32;
        let h = height as f32;
        let left = f32::from(self.x) / 100.0 * w;
        let top = f32::from(self.y) / 100.0 * h;
        let rect_w = f32::from(self.width) / 100.0 * w;
        let rect_h = f32::from(self.height) / 100.0 * h;
        let right = left + rect_w;
        let bottom = top + rect_h;
        let half_band = f32::from(self.feather) / 100.0 * FEATHER_MAX_PX / 2.0;
        let ellipse = self.shape == 1;
        let cx = left + rect_w / 2.0;
        let cy = top + rect_h / 2.0;
        let rx = rect_w / 2.0;
        let ry = rect_h / 2.0;

        for y in 0..height {
            for x in 0..width {
                let px = x as f32;
                let py = y as f32;
                let coverage = if ellipse {
                    let nx = (px - cx) / rx;
                    let ny = (py - cy) / ry;
                    let distance = 1.0 - (nx * nx + ny * ny).sqrt();
                    smoothstep(-half_band, half_band, distance * rx.min(ry))
                } else {
                    let dx = (px - left).min(right - px);
                    let dy = (py - top).min(bottom - py);
                    smoothstep(-half_band, half_band, dx.min(dy))
                };
                let coverage = if self.invert {
                    1.0 - coverage
                } else {
                    coverage
                };
                let source = frame.pixel(x, y).unwrap_or([0, 0, 0, 0]);
                let out = [
                    to_u8(f32::from(source[0]) * coverage),
                    to_u8(f32::from(source[1]) * coverage),
                    to_u8(f32::from(source[2]) * coverage),
                    to_u8(f32::from(source[3]) * coverage),
                ];
                frame.set_pixel(x, y, out);
            }
        }
    }
}

/// Sample four neighbours of `(fx, fy)` and weight them bilinearly.
///
/// Returns `None` when the coordinate is wholly outside the visible picture,
/// so the caller can write black without losing the destination's alpha.
fn sample_bilinear(
    source: &[u8],
    stride: usize,
    width: u32,
    height: u32,
    fx: f32,
    fy: f32,
) -> Option<[f32; 4]> {
    let w = width as f32;
    let h = height as f32;
    if fx <= -1.0 || fy <= -1.0 || fx >= w || fy >= h {
        return None;
    }
    let x0 = fx.floor() as i64;
    let y0 = fy.floor() as i64;
    let wx = fx - x0 as f32;
    let wy = fy - y0 as f32;
    let mut out = [0.0f32; 4];
    let taps = [
        (x0, y0, (1.0 - wx) * (1.0 - wy)),
        (x0 + 1, y0, wx * (1.0 - wy)),
        (x0, y0 + 1, (1.0 - wx) * wy),
        (x0 + 1, y0 + 1, wx * wy),
    ];
    for (x, y, weight) in taps {
        if weight == 0.0 {
            continue;
        }
        if x < 0 || y < 0 || x >= width as i64 || y >= height as i64 {
            continue;
        }
        let offset = y as usize * stride + x as usize * BYTES_PER_PIXEL;
        for channel in 0..4 {
            out[channel] += source[offset + channel] as f32 * weight;
        }
    }
    Some(out)
}

/// Hermite ramp from 0 to 1 across `edge0..edge1`; a collapsed edge is a step.
fn smoothstep(edge0: f32, edge1: f32, x: f32) -> f32 {
    if edge1 <= edge0 {
        return if x >= edge1 { 1.0 } else { 0.0 };
    }
    let t = ((x - edge0) / (edge1 - edge0)).clamp(0.0, 1.0);
    t * t * (3.0 - 2.0 * t)
}

/// Round a float channel to `0..=255`.
fn to_u8(value: f32) -> u8 {
    value.clamp(0.0, 255.0).round() as u8
}

#[cfg(test)]
mod tests {
    use super::*;

    fn gradient_frame(width: u32, height: u32) -> Frame {
        let mut frame = Frame::new(width, height, 1_000_000);
        for y in 0..height {
            for x in 0..width {
                let r = (x * 31 % 256) as u8;
                let g = (y * 37 % 256) as u8;
                let b = ((x + y) * 13 % 256) as u8;
                frame.set_pixel(x, y, [r, g, b, 255]);
            }
        }
        frame
    }

    fn full_frame(width: u32, height: u32, rgba: [u8; 4]) -> Frame {
        let mut frame = Frame::new(width, height, 0);
        for y in 0..height {
            for x in 0..width {
                frame.set_pixel(x, y, rgba);
            }
        }
        frame
    }

    #[test]
    fn transform_preserves_dimensions_stride_and_pts() {
        let mut frame = gradient_frame(9, 7);
        frame.set_pts(4242);
        let before = (frame.width(), frame.height(), frame.stride(), frame.pts());
        Transform2d::new(120, -120, 500, 200).apply(&mut frame);
        let after = (frame.width(), frame.height(), frame.stride(), frame.pts());
        assert_eq!(before, after);
    }

    #[test]
    fn transform_identity_is_exact() {
        let mut frame = gradient_frame(8, 6);
        let expected = frame.clone();
        Transform2d::new(0, 0, 100, 0).apply(&mut frame);
        assert_eq!(frame, expected);
    }

    #[test]
    fn transform_zoom_zero_is_black_but_keeps_alpha() {
        let mut frame = full_frame(8, 8, [200, 150, 100, 123]);
        Transform2d::new(0, 0, 0, 0).apply(&mut frame);
        for y in 0..8 {
            for x in 0..8 {
                assert_eq!(frame.pixel(x, y).unwrap(), [0, 0, 0, 123]);
            }
        }
        assert_eq!(frame.width(), 8);
    }

    #[test]
    fn transform_zoom_keeps_a_bright_centre_pixel() {
        let mut frame = Frame::new(8, 8, 0);
        frame.set_pixel(4, 4, [255, 255, 255, 255]);
        Transform2d::new(0, 0, 200, 0).apply(&mut frame);
        let centre = frame.pixel(4, 4).unwrap();
        assert!(centre[0] > 128, "centre dimmed to {centre:?}");
        assert_eq!(frame.width(), 8);
        assert_eq!(frame.height(), 8);
    }

    #[test]
    fn transform_rotation_moves_a_side_pixel_downward() {
        let mut frame = Frame::new(16, 16, 0);
        frame.set_pixel(12, 8, [255, 255, 255, 255]);
        Transform2d::new(0, 0, 100, 90).apply(&mut frame);
        let moved = frame.pixel(8, 12).unwrap();
        assert!(
            moved[0] > 100,
            "expected the bright pixel below the centre, got {moved:?}"
        );
        let old = frame.pixel(12, 8).unwrap();
        assert!(
            old[0] < 100,
            "the source spot should have moved, got {old:?}"
        );
    }

    #[test]
    fn shape_mask_preserves_dimensions_stride_and_pts() {
        let mut frame = gradient_frame(10, 8);
        frame.set_pts(99);
        let before = (frame.width(), frame.height(), frame.stride(), frame.pts());
        ShapeMask::new(0, 10, 10, 50, 50, 20, 0).apply(&mut frame);
        let after = (frame.width(), frame.height(), frame.stride(), frame.pts());
        assert_eq!(before, after);
    }

    #[test]
    fn a_full_frame_rect_with_no_feather_is_the_identity() {
        let mut frame = gradient_frame(8, 8);
        let expected = frame.clone();
        ShapeMask::new(0, 0, 0, 100, 100, 0, 0).apply(&mut frame);
        assert_eq!(frame, expected);
    }

    #[test]
    fn a_rect_keeps_its_inside_and_clears_the_outside() {
        let mut frame = full_frame(16, 16, [200, 100, 50, 255]);
        ShapeMask::new(0, 25, 25, 50, 50, 0, 0).apply(&mut frame);
        assert_eq!(frame.pixel(8, 8).unwrap(), [200, 100, 50, 255]);
        assert_eq!(frame.pixel(0, 0).unwrap(), [0, 0, 0, 0]);
    }

    #[test]
    fn invert_blacks_the_centre_and_keeps_a_corner() {
        let mut frame = full_frame(16, 16, [200, 100, 50, 255]);
        // A full-size rectangle offset to the bottom-right: its inside covers
        // the centre, while the top-left corner lies outside.
        ShapeMask::new(0, 50, 50, 100, 100, 0, 1).apply(&mut frame);
        assert_eq!(frame.pixel(8, 8).unwrap(), [0, 0, 0, 0]);
        assert_eq!(frame.pixel(0, 0).unwrap(), [200, 100, 50, 255]);
    }
}
