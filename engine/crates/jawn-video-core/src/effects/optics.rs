//! Optics, blur and glow pedals: Gaussian and Kawase blur, motion and zoom
//! blur, bloom/halation, lens distortion and chromatic aberration.
//!
//! Every effect here is pure pixel work. It reads and writes only the visible
//! bytes of a row, never touches padding, and never changes the frame's width,
//! height, stride, format or `pts`. That is what lets any chain keep picture and
//! sound synchronized: the engine compares each frame's own `pts` to the audio
//! master clock, so a pedal that preserved the timestamp cannot shift the
//! picture against the sound.
//!
//! Scratch buffers are allocated inside `apply` (one per call, like the box
//! blur in `lib.rs`) and every sample count is capped. All colour resampling
//! keeps the frame's original alpha.

use crate::{Frame, BYTES_PER_PIXEL};

/// A normalized 1D Gaussian kernel: `sigma = max(1, radius/2)`, with the kernel
/// radius capped at 32 so the tap count cannot grow without bound.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct GaussianBlur {
    radius: u8,
}

impl GaussianBlur {
    /// Build the effect with a pixel radius, clamped to `0..=64`.
    pub fn new(radius: u8) -> Self {
        Self {
            radius: radius.min(64),
        }
    }
}

impl crate::Effect for GaussianBlur {
    fn name(&self) -> &'static str {
        "gaussian_blur"
    }

    fn apply(&self, frame: &mut Frame) {
        if self.radius == 0 {
            return;
        }
        let width = frame.width();
        let height = frame.height();
        if width == 0 || height == 0 {
            return;
        }
        let w = width as usize;
        let h = height as usize;
        let stride = frame.stride();

        // The stored radius may reach 64, but the kernel itself is capped at 32
        // taps either side of the centre.
        let kernel_radius = self.radius.min(32) as i32;
        let sigma = (self.radius as f32 / 2.0).max(1.0);
        let mut kernel = Vec::with_capacity((2 * kernel_radius + 1) as usize);
        let mut total = 0.0f32;
        for i in -kernel_radius..=kernel_radius {
            let d = i as f32;
            let weight = (-(d * d) / (2.0 * sigma * sigma)).exp();
            kernel.push(weight);
            total += weight;
        }
        for weight in kernel.iter_mut() {
            *weight /= total;
        }

        // Horizontal pass reads the frame and writes a packed RGB scratch
        // buffer; the vertical pass reads that buffer and writes the frame.
        let source = frame.data();
        let mut horizontal = vec![0u8; w * h * 3];
        for y in 0..h {
            let base = y * stride;
            for x in 0..w {
                let mut acc = [0.0f32; 3];
                for (index, weight) in kernel.iter().enumerate() {
                    let dx = index as i32 - kernel_radius;
                    let nx = (x as i32 + dx).clamp(0, width as i32 - 1) as usize;
                    let p = base + nx * BYTES_PER_PIXEL;
                    acc[0] += weight * source[p] as f32;
                    acc[1] += weight * source[p + 1] as f32;
                    acc[2] += weight * source[p + 2] as f32;
                }
                let o = (y * w + x) * 3;
                horizontal[o] = round_clamp(acc[0]);
                horizontal[o + 1] = round_clamp(acc[1]);
                horizontal[o + 2] = round_clamp(acc[2]);
            }
        }

        for y in 0..h {
            let row = frame.row_mut(y as u32);
            for x in 0..w {
                let mut acc = [0.0f32; 3];
                for (index, weight) in kernel.iter().enumerate() {
                    let dy = index as i32 - kernel_radius;
                    let ny = (y as i32 + dy).clamp(0, height as i32 - 1) as usize;
                    let p = (ny * w + x) * 3;
                    acc[0] += weight * horizontal[p] as f32;
                    acc[1] += weight * horizontal[p + 1] as f32;
                    acc[2] += weight * horizontal[p + 2] as f32;
                }
                let base = x * BYTES_PER_PIXEL;
                row[base] = round_clamp(acc[0]);
                row[base + 1] = round_clamp(acc[1]);
                row[base + 2] = round_clamp(acc[2]);
            }
        }
    }
}

/// A three-pass dual-filter Kawase blur at full resolution.
///
/// This is the **single-resolution** variant: the effect contract forbids
/// changing a frame's dimensions, so the usual downsampled Kawase pyramid
/// cannot be built. Each pass averages the four diagonal taps
/// `(-o,-o), (o,-o), (-o,o), (o,o)` scaled by the radius, with `o` taken from
/// `0.5`, `1.5` and `2.5`. Sampling is bilinear and edge-clamped; alpha is
/// preserved.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct KawaseBlur {
    radius: u8,
}

impl KawaseBlur {
    /// Build the effect with a pixel radius, clamped to `0..=64`.
    pub fn new(radius: u8) -> Self {
        Self {
            radius: radius.min(64),
        }
    }
}

impl crate::Effect for KawaseBlur {
    fn name(&self) -> &'static str {
        "kawase_blur"
    }

    fn apply(&self, frame: &mut Frame) {
        if self.radius == 0 {
            return;
        }
        let width = frame.width();
        let height = frame.height();
        if width == 0 || height == 0 {
            return;
        }
        let w = width as usize;
        let h = height as usize;
        let mut scratch = vec![0u8; w * h * 3];
        let radius = self.radius as f32;
        for step in [0.5f32, 1.5, 2.5] {
            kawase_pass(frame, &mut scratch, (step * radius).max(0.5));
        }
    }
}

fn kawase_pass(frame: &mut Frame, scratch: &mut [u8], offset: f32) {
    let width = frame.width();
    let height = frame.height();
    let w = width as usize;
    let h = height as usize;
    for y in 0..h {
        for x in 0..w {
            let fx = x as f32;
            let fy = y as f32;
            let a = sample_bilinear(frame, fx - offset, fy - offset);
            let b = sample_bilinear(frame, fx + offset, fy - offset);
            let c = sample_bilinear(frame, fx - offset, fy + offset);
            let d = sample_bilinear(frame, fx + offset, fy + offset);
            let o = (y * w + x) * 3;
            for channel in 0..3 {
                let sum = u32::from(a[channel])
                    + u32::from(b[channel])
                    + u32::from(c[channel])
                    + u32::from(d[channel]);
                scratch[o + channel] = ((sum + 2) / 4) as u8;
            }
        }
    }
    for y in 0..h {
        let row = frame.row_mut(y as u32);
        for x in 0..w {
            let o = (y * w + x) * 3;
            let base = x * BYTES_PER_PIXEL;
            row[base] = scratch[o];
            row[base + 1] = scratch[o + 1];
            row[base + 2] = scratch[o + 2];
        }
    }
}

/// A directional blur along `angle` degrees from the +x axis.
///
/// The sample count is `distance + 1` capped at 17, so the cost stays bounded;
/// a distance of 1 is a near-identity half-pixel blur. Sampling is bilinear and
/// alpha is preserved.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct MotionBlur {
    angle: u16,
    distance: u8,
}

impl MotionBlur {
    /// Build the effect. `angle` is normalized modulo 360; `distance` is
    /// clamped to `1..=64`.
    pub fn new(angle: u16, distance: u8) -> Self {
        Self {
            angle: angle % 360,
            distance: distance.clamp(1, 64),
        }
    }
}

impl crate::Effect for MotionBlur {
    fn name(&self) -> &'static str {
        "motion_blur"
    }

    fn apply(&self, frame: &mut Frame) {
        let width = frame.width();
        let height = frame.height();
        if width == 0 || height == 0 {
            return;
        }
        let w = width as usize;
        let h = height as usize;
        let source = frame.clone();

        let radians = f32::from(self.angle) * std::f32::consts::PI / 180.0;
        let dir_x = radians.cos();
        let dir_y = radians.sin();
        let distance = f32::from(self.distance);
        let taps = (usize::from(self.distance) + 1).clamp(2, 17);
        let inv_taps = 1.0 / taps as f32;
        let span = (taps - 1) as f32;

        for y in 0..h {
            for x in 0..w {
                let mut acc = [0.0f32; 3];
                for tap in 0..taps {
                    let fraction = tap as f32 / span - 0.5;
                    let offset = fraction * distance;
                    let sample = sample_bilinear(
                        &source,
                        x as f32 + dir_x * offset,
                        y as f32 + dir_y * offset,
                    );
                    acc[0] += sample[0] as f32;
                    acc[1] += sample[1] as f32;
                    acc[2] += sample[2] as f32;
                }
                let alpha = source
                    .pixel(x as u32, y as u32)
                    .map(|pixel| pixel[3])
                    .unwrap_or(255);
                frame.set_pixel(
                    x as u32,
                    y as u32,
                    [
                        round_clamp(acc[0] * inv_taps),
                        round_clamp(acc[1] * inv_taps),
                        round_clamp(acc[2] * inv_taps),
                        alpha,
                    ],
                );
            }
        }
    }
}

/// A radial zoom blur around a focus point given as a percentage of the frame.
///
/// Each pixel averages eight bilinear taps along the ray from the focus through
/// the pixel, at scales from `1` down to `1 - strength`. `amount` 0 is the
/// identity; alpha is preserved.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct ZoomBlur {
    amount: u8,
    cx: u8,
    cy: u8,
}

impl ZoomBlur {
    /// `amount` is clamped to `0..=100`; `cx`/`cy` are percent of width/height,
    /// clamped to `0..=100`.
    pub fn new(amount: u8, cx: u8, cy: u8) -> Self {
        Self {
            amount: amount.min(100),
            cx: cx.min(100),
            cy: cy.min(100),
        }
    }
}

impl crate::Effect for ZoomBlur {
    fn name(&self) -> &'static str {
        "zoom_blur"
    }

    fn apply(&self, frame: &mut Frame) {
        if self.amount == 0 {
            return;
        }
        let width = frame.width();
        let height = frame.height();
        if width == 0 || height == 0 {
            return;
        }
        let w = width as usize;
        let h = height as usize;
        let source = frame.clone();

        let focus_x = f32::from(self.cx) / 100.0 * (width as f32 - 1.0);
        let focus_y = f32::from(self.cy) / 100.0 * (height as f32 - 1.0);
        let strength = f32::from(self.amount) / 100.0 * 0.25;

        for y in 0..h {
            for x in 0..w {
                let dx = x as f32 - focus_x;
                let dy = y as f32 - focus_y;
                let mut acc = [0.0f32; 3];
                for tap in 0..8 {
                    let t = tap as f32 / 8.0;
                    let scale = 1.0 - strength * t;
                    let sample =
                        sample_bilinear(&source, focus_x + dx * scale, focus_y + dy * scale);
                    acc[0] += sample[0] as f32;
                    acc[1] += sample[1] as f32;
                    acc[2] += sample[2] as f32;
                }
                let alpha = source
                    .pixel(x as u32, y as u32)
                    .map(|pixel| pixel[3])
                    .unwrap_or(255);
                frame.set_pixel(
                    x as u32,
                    y as u32,
                    [
                        round_clamp(acc[0] / 8.0),
                        round_clamp(acc[1] / 8.0),
                        round_clamp(acc[2] / 8.0),
                        alpha,
                    ],
                );
            }
        }
    }
}

/// Additive bloom (halation) from the bright parts of a frame.
///
/// Pixels whose Rec. 709 luma is at least `threshold` are copied into a scratch
/// RGB buffer, box-blurred separably with `radius` (edge-clamped), and added
/// back scaled by `amount/100`. `tint` lerps the glow from neutral at 0 toward
/// red-orange `[1.0, 0.55, 0.25]` at 100. Alpha is preserved; a black frame
/// stays black.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Bloom {
    threshold: u8,
    radius: u8,
    amount: u8,
    tint: u8,
}

impl Bloom {
    /// `threshold` is a luma in `0..=255`; `radius` is clamped to `0..=64`;
    /// `amount` is clamped to `0..=100`; `tint` is clamped to `0..=100`.
    pub fn new(threshold: u8, radius: u8, amount: u8, tint: u8) -> Self {
        Self {
            threshold,
            radius: radius.min(64),
            amount: amount.min(100),
            tint: tint.min(100),
        }
    }
}

impl crate::Effect for Bloom {
    fn name(&self) -> &'static str {
        "bloom"
    }

    fn apply(&self, frame: &mut Frame) {
        if self.amount == 0 {
            return;
        }
        let width = frame.width();
        let height = frame.height();
        if width == 0 || height == 0 {
            return;
        }
        let w = width as usize;
        let h = height as usize;

        // Extract the bright pixels, ignoring alpha.
        let mut glow = vec![0u8; w * h * 3];
        for y in 0..h {
            for x in 0..w {
                if let Some(pixel) = frame.pixel(x as u32, y as u32) {
                    if crate::rec709_luma(pixel[0], pixel[1], pixel[2]) >= self.threshold {
                        let o = (y * w + x) * 3;
                        glow[o] = pixel[0];
                        glow[o + 1] = pixel[1];
                        glow[o + 2] = pixel[2];
                    }
                }
            }
        }

        // Separable box blur, capped at 32 either side.
        let radius = i32::from(self.radius.min(32));
        if radius > 0 {
            let divisor = (2 * radius + 1) as u32;
            let mut horizontal = vec![0u8; w * h * 3];
            for y in 0..h {
                for x in 0..w {
                    for channel in 0..3 {
                        let mut sum = 0u32;
                        for d in -radius..=radius {
                            let nx = (x as i32 + d).clamp(0, width as i32 - 1) as usize;
                            sum += u32::from(glow[(y * w + nx) * 3 + channel]);
                        }
                        horizontal[(y * w + x) * 3 + channel] = (sum / divisor) as u8;
                    }
                }
            }
            for y in 0..h {
                for x in 0..w {
                    for channel in 0..3 {
                        let mut sum = 0u32;
                        for d in -radius..=radius {
                            let ny = (y as i32 + d).clamp(0, height as i32 - 1) as usize;
                            sum += u32::from(horizontal[(ny * w + x) * 3 + channel]);
                        }
                        glow[(y * w + x) * 3 + channel] = (sum / divisor) as u8;
                    }
                }
            }
        }

        let scale = f32::from(self.amount) / 100.0;
        let tint = f32::from(self.tint) / 100.0;
        let tint = [1.0f32, 1.0 - 0.45 * tint, 1.0 - 0.75 * tint];
        for y in 0..h {
            let row = frame.row_mut(y as u32);
            for x in 0..w {
                let o = (y * w + x) * 3;
                for channel in 0..3 {
                    let base = x * BYTES_PER_PIXEL + channel;
                    let add = f32::from(glow[o + channel]) * scale * tint[channel];
                    row[base] = round_clamp(f32::from(row[base]) + add);
                }
            }
        }
    }
}

/// Radial lens distortion: negative `amount` is barrel (the pixel samples
/// farther from the centre, so the periphery is magnified) and positive is
/// pincushion (it samples inside, compressing the picture toward the centre).
///
/// Inverse mapping with bilinear sampling; samples outside the source become
/// black while the frame's original alpha is preserved. 0 is the identity.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct LensDistortion {
    amount: i16,
}

impl LensDistortion {
    /// Build the effect, clamping to `-100..=100`.
    pub fn new(amount: i16) -> Self {
        Self {
            amount: amount.clamp(-100, 100),
        }
    }
}

impl crate::Effect for LensDistortion {
    fn name(&self) -> &'static str {
        "lens_distortion"
    }

    fn apply(&self, frame: &mut Frame) {
        if self.amount == 0 {
            return;
        }
        let width = frame.width();
        let height = frame.height();
        if width == 0 || height == 0 {
            return;
        }
        let w = width as usize;
        let h = height as usize;
        let source = frame.clone();

        let centre_x = (width as f32 - 1.0) / 2.0;
        let centre_y = (height as f32 - 1.0) / 2.0;
        // Negative amount samples beyond the pixel (barrel); positive samples
        // inside (pincushion).
        let strength = f32::from(self.amount) / 100.0 * 0.3;
        let max_x = width as f32 - 1.0;
        let max_y = height as f32 - 1.0;

        for y in 0..h {
            for x in 0..w {
                let alpha = source
                    .pixel(x as u32, y as u32)
                    .map(|pixel| pixel[3])
                    .unwrap_or(255);
                let nx = if centre_x > 0.0 {
                    (x as f32 - centre_x) / centre_x
                } else {
                    0.0
                };
                let ny = if centre_y > 0.0 {
                    (y as f32 - centre_y) / centre_y
                } else {
                    0.0
                };
                let factor = 1.0 - strength * (nx * nx + ny * ny);
                let sx = centre_x + (x as f32 - centre_x) * factor;
                let sy = centre_y + (y as f32 - centre_y) * factor;
                let rgb = if sx < 0.0 || sx > max_x || sy < 0.0 || sy > max_y {
                    [0, 0, 0]
                } else {
                    sample_bilinear(&source, sx, sy)
                };
                frame.set_pixel(x as u32, y as u32, [rgb[0], rgb[1], rgb[2], alpha]);
            }
        }
    }
}

/// Radial RGB split (a cheap prism): red and blue are sampled at slightly
/// different radial scales than green, growing with `amount`.
///
/// The split is `1 + amount * 0.004` for red and `1 - amount * 0.004` for blue.
/// Sampling is bilinear and edge-clamped; 0 is the exact identity and alpha is
/// preserved.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct ChromaticAberration {
    amount: u8,
}

impl ChromaticAberration {
    /// Build the effect, clamping `amount` to `0..=100`.
    pub fn new(amount: u8) -> Self {
        Self {
            amount: amount.min(100),
        }
    }
}

impl crate::Effect for ChromaticAberration {
    fn name(&self) -> &'static str {
        "chromatic_aberration"
    }

    fn apply(&self, frame: &mut Frame) {
        if self.amount == 0 {
            return;
        }
        let width = frame.width();
        let height = frame.height();
        if width == 0 || height == 0 {
            return;
        }
        let w = width as usize;
        let h = height as usize;
        let source = frame.clone();

        let centre_x = (width as f32 - 1.0) / 2.0;
        let centre_y = (height as f32 - 1.0) / 2.0;
        let split = f32::from(self.amount) * 0.004;
        let scale_r = 1.0 + split;
        let scale_b = 1.0 - split;

        for y in 0..h {
            for x in 0..w {
                let dx = x as f32 - centre_x;
                let dy = y as f32 - centre_y;
                let red =
                    sample_bilinear(&source, centre_x + dx * scale_r, centre_y + dy * scale_r);
                let green = sample_bilinear(&source, x as f32, y as f32);
                let blue =
                    sample_bilinear(&source, centre_x + dx * scale_b, centre_y + dy * scale_b);
                let alpha = source
                    .pixel(x as u32, y as u32)
                    .map(|pixel| pixel[3])
                    .unwrap_or(255);
                frame.set_pixel(x as u32, y as u32, [red[0], green[1], blue[2], alpha]);
            }
        }
    }
}

/// Bilinear sample of the frame's RGB at fractional pixel coordinates.
///
/// Coordinates are clamped to the picture's edges, so the sample always lands
/// on a real pixel. Alpha is not sampled; callers carry it through unchanged.
fn sample_bilinear(frame: &Frame, fx: f32, fy: f32) -> [u8; 3] {
    let width = frame.width();
    let height = frame.height();
    if width == 0 || height == 0 {
        return [0, 0, 0];
    }
    let max_x = (width - 1) as f32;
    let max_y = (height - 1) as f32;
    let x = if fx.is_finite() {
        fx.clamp(0.0, max_x)
    } else {
        0.0
    };
    let y = if fy.is_finite() {
        fy.clamp(0.0, max_y)
    } else {
        0.0
    };
    let x0 = x.floor() as u32;
    let y0 = y.floor() as u32;
    let x1 = (x0 + 1).min(width - 1);
    let y1 = (y0 + 1).min(height - 1);
    let tx = x - x0 as f32;
    let ty = y - y0 as f32;
    let p00 = frame.pixel(x0, y0).unwrap_or([0, 0, 0, 0]);
    let p10 = frame.pixel(x1, y0).unwrap_or([0, 0, 0, 0]);
    let p01 = frame.pixel(x0, y1).unwrap_or([0, 0, 0, 0]);
    let p11 = frame.pixel(x1, y1).unwrap_or([0, 0, 0, 0]);
    let mut out = [0u8; 3];
    for channel in 0..3 {
        let top = p00[channel] as f32 + (p10[channel] as f32 - p00[channel] as f32) * tx;
        let bottom = p01[channel] as f32 + (p11[channel] as f32 - p01[channel] as f32) * tx;
        out[channel] = round_clamp(top + (bottom - top) * ty);
    }
    out
}

/// Round a float colour to the nearest byte, clamping to `0..=255`.
fn round_clamp(value: f32) -> u8 {
    if !value.is_finite() {
        return 0;
    }
    value.round().clamp(0.0, 255.0) as u8
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::{Effect, Frame};

    fn patterned(width: u32, height: u32) -> Frame {
        let mut frame = Frame::new(width, height, 777);
        for y in 0..height {
            for x in 0..width {
                frame.set_pixel(
                    x,
                    y,
                    [(x * 40) as u8, (y * 60) as u8, ((x + y) * 20) as u8, 255],
                );
            }
        }
        frame
    }

    fn assert_geometry(frame: &Frame) {
        assert_eq!(frame.width(), 5);
        assert_eq!(frame.height(), 4);
        assert_eq!(frame.stride(), 5 * BYTES_PER_PIXEL);
        assert_eq!(frame.pts(), 777);
    }

    #[test]
    fn every_optics_effect_preserves_frame_geometry() {
        let effects: Vec<Box<dyn Effect>> = vec![
            Box::new(GaussianBlur::new(6)),
            Box::new(KawaseBlur::new(6)),
            Box::new(MotionBlur::new(30, 8)),
            Box::new(ZoomBlur::new(50, 50, 50)),
            Box::new(Bloom::new(120, 6, 70, 60)),
            Box::new(LensDistortion::new(40)),
            Box::new(ChromaticAberration::new(50)),
        ];
        for effect in effects {
            let mut frame = patterned(5, 4);
            effect.apply(&mut frame);
            assert_geometry(&frame);
        }
    }

    #[test]
    fn neutral_settings_are_bit_identical() {
        let neutral: Vec<Box<dyn Effect>> = vec![
            Box::new(GaussianBlur::new(0)),
            Box::new(KawaseBlur::new(0)),
            Box::new(ZoomBlur::new(0, 50, 50)),
            Box::new(Bloom::new(100, 8, 0, 50)),
            Box::new(LensDistortion::new(0)),
            Box::new(ChromaticAberration::new(0)),
        ];
        for effect in neutral {
            let original = patterned(5, 4);
            let mut frame = original.clone();
            effect.apply(&mut frame);
            assert_eq!(frame, original, "{} was not the identity", effect.name());
        }
    }

    #[test]
    fn blurs_keep_a_uniform_frame_uniform() {
        let mut gaussian = Frame::new(6, 5, 777);
        let mut kawase = Frame::new(6, 5, 777);
        for y in 0..5 {
            for x in 0..6 {
                gaussian.set_pixel(x, y, [90, 120, 200, 255]);
                kawase.set_pixel(x, y, [90, 120, 200, 255]);
            }
        }
        GaussianBlur::new(9).apply(&mut gaussian);
        KawaseBlur::new(9).apply(&mut kawase);
        for y in 0..5 {
            for x in 0..6 {
                assert_eq!(gaussian.pixel(x, y), Some([90, 120, 200, 255]));
                assert_eq!(kawase.pixel(x, y), Some([90, 120, 200, 255]));
            }
        }
    }

    #[test]
    fn bloom_leaves_a_black_frame_black() {
        let mut frame = Frame::new(5, 4, 777);
        Bloom::new(0, 6, 100, 100).apply(&mut frame);
        assert_eq!(frame, Frame::new(5, 4, 777));
    }

    #[test]
    fn bloom_spreads_a_bright_pixel_onto_a_neighbour() {
        let mut frame = Frame::new(5, 4, 777);
        frame.set_pixel(2, 2, [255, 255, 255, 255]);
        Bloom::new(1, 4, 100, 0).apply(&mut frame);
        let mut brightened = false;
        for (x, y) in [(1, 2), (3, 2), (2, 1), (2, 3)] {
            if frame.pixel(x, y).unwrap()[0] > 0 {
                brightened = true;
            }
        }
        assert!(brightened, "bloom did not brighten a neighbour");
    }

    #[test]
    fn chromatic_aberration_splits_an_off_centre_pixel() {
        let mut frame = Frame::new(5, 4, 777);
        frame.set_pixel(0, 0, [255, 255, 255, 255]);
        let original = frame.clone();
        ChromaticAberration::new(100).apply(&mut frame);
        let mut changed = false;
        for y in 0..4 {
            for x in 0..5 {
                if frame.pixel(x, y) != original.pixel(x, y) {
                    changed = true;
                }
            }
        }
        assert!(changed, "chromatic aberration changed nothing");
    }

    #[test]
    fn motion_blur_at_distance_one_keeps_the_centre() {
        let mut frame = patterned(5, 4);
        let before = frame.pixel(2, 2);
        MotionBlur::new(0, 1).apply(&mut frame);
        assert_eq!(frame.pixel(2, 2), before);
    }
}
