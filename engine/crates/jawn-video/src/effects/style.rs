//! Stylisation pedals: animated film grain, glitch, CRT/VHS, pixelate,
//! halftone and an unsharp mask.
//!
//! Every effect here changes visible pixels only: the frame's width, height,
//! stride, format and `pts` are untouched, and row padding is never written.
//! Animation comes from the frame's own `pts`, never from a clock or hidden
//! state, so the same frame always renders the same picture and A/V sync
//! survives any pedal chain.

use crate::{rec709_luma, Effect, Frame, BYTES_PER_PIXEL};

/// Animated procedural film grain.
///
/// `amount` is clamped to `0..=100` and `size` to `1..=8`. The noise cell is
/// `size x size` pixels, and its signed value hashes the cell coordinate with a
/// seed derived from `pts`; `amount = 0` is the exact identity.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct FilmGrain {
    amount: u8,
    size: u8,
}

impl FilmGrain {
    /// Build the effect with a percentage amount and a grain cell size.
    pub fn new(amount: u8, size: u8) -> Self {
        Self {
            amount: amount.min(100),
            size: size.clamp(1, 8),
        }
    }
}

impl Effect for FilmGrain {
    fn name(&self) -> &'static str {
        "film_grain"
    }

    fn apply(&self, frame: &mut Frame) {
        if self.amount == 0 {
            return;
        }
        let width = frame.width();
        let height = frame.height();
        let stride = frame.stride();
        if width == 0 || height == 0 {
            return;
        }
        let seed = pts_seed(frame.pts());
        let size = u32::from(self.size);
        let amount = i64::from(self.amount);
        // n is -1..1, so the soft-light delta is n * amount/100 * 0.5 of the
        // channel range. The 32768 divisor turns the signed hash into -1..1.
        let data = frame.data_mut();
        for y in 0..height {
            let base = y as usize * stride;
            for x in 0..width {
                let noise = grain_noise(x / size, y / size, seed);
                let delta = i64::from(noise) * amount * 255 / (32768_i64 * 100 * 2);
                if delta == 0 {
                    continue;
                }
                let pixel = base + x as usize * BYTES_PER_PIXEL;
                for channel in 0..3 {
                    let value = i64::from(data[pixel + channel]) + delta;
                    data[pixel + channel] = value.clamp(0, 255) as u8;
                }
            }
        }
    }
}

/// Digital glitch / datamosh.
///
/// `amount` is clamped to `0..=100` and `block` (the horizontal block width in
/// pixels) to `1..=64`. Rows are cut into blocks that slide sideways on a hash
/// of `pts`, the row and the block index; a few dark bands are drawn, and the
/// result is RGB-split by a pixel or two. `amount = 0` is the exact identity.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Glitch {
    amount: u8,
    block: u8,
}

impl Glitch {
    /// Build the effect with a percentage amount and a block width.
    pub fn new(amount: u8, block: u8) -> Self {
        Self {
            amount: amount.min(100),
            block: block.clamp(1, 64),
        }
    }
}

impl Effect for Glitch {
    fn name(&self) -> &'static str {
        "glitch"
    }

    fn apply(&self, frame: &mut Frame) {
        if self.amount == 0 {
            return;
        }
        let width = frame.width();
        let height = frame.height();
        let stride = frame.stride();
        if width == 0 || height == 0 {
            return;
        }
        let pts = frame.pts();
        let seed = pts_seed(pts);
        let amount = u32::from(self.amount);
        let block_width = u32::from(self.block);
        let max_shift = (amount * block_width / 100) as i32;
        let split = ((amount as usize) * 2 / 100).max(1);
        let mut scratch = frame.data().to_vec();

        {
            let data = frame.data_mut();
            let mut y = 0;
            while y < height {
                let base = y as usize * stride;
                let scale = glitch_band_scale(seed, y, height, self.amount);
                let mut bx = 0u32;
                let mut x0 = 0u32;
                while x0 < width {
                    let x1 = (x0 + block_width).min(width);
                    let shift = if max_shift > 0 {
                        (hash3(seed, y, bx) % (2 * max_shift as u32 + 1)) as i32 - max_shift
                    } else {
                        0
                    };
                    for x in x0..x1 {
                        let source_x = (x as i32 - shift).clamp(0, width as i32 - 1) as usize;
                        let source = base + source_x * BYTES_PER_PIXEL;
                        let dest = base + x as usize * BYTES_PER_PIXEL;
                        for channel in 0..3 {
                            let value = u32::from(scratch[source + channel]) * scale / 100;
                            data[dest + channel] = value.min(255) as u8;
                        }
                    }
                    bx += 1;
                    x0 = x1;
                }
                y += 1;
            }
        }

        // RGB-split the displaced result: red comes from the left, green stays,
        // blue comes from the right. Alpha is left exactly as it was.
        scratch.copy_from_slice(frame.data());
        let data = frame.data_mut();
        for y in 0..height {
            let base = y as usize * stride;
            for x in 0..width {
                let xl = (x as usize).saturating_sub(split).min(width as usize - 1);
                let xr = (x as usize + split).min(width as usize - 1);
                let dest = base + x as usize * BYTES_PER_PIXEL;
                data[dest] = scratch[base + xl * BYTES_PER_PIXEL];
                data[dest + 1] = scratch[base + x as usize * BYTES_PER_PIXEL + 1];
                data[dest + 2] = scratch[base + xr * BYTES_PER_PIXEL + 2];
            }
        }
    }
}

/// CRT / VHS look.
///
/// Each control is clamped to `0..=100`: `curvature` bends the UVs with a
/// radial warp and fills outside black, `scanlines` darkens alternating rows,
/// `mask` adds an aperture-grille RGB tint per column, and `jitter` shifts a few
/// rows vertically on a hash of `pts`. All four zero is the exact identity.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Crt {
    curvature: u8,
    scanlines: u8,
    mask: u8,
    jitter: u8,
}

impl Crt {
    /// Build the effect with its four percentages.
    pub fn new(curvature: u8, scanlines: u8, mask: u8, jitter: u8) -> Self {
        Self {
            curvature: curvature.min(100),
            scanlines: scanlines.min(100),
            mask: mask.min(100),
            jitter: jitter.min(100),
        }
    }
}

impl Effect for Crt {
    fn name(&self) -> &'static str {
        "crt"
    }

    fn apply(&self, frame: &mut Frame) {
        if self.curvature == 0 && self.scanlines == 0 && self.mask == 0 && self.jitter == 0 {
            return;
        }
        let width = frame.width();
        let height = frame.height();
        let stride = frame.stride();
        if width == 0 || height == 0 {
            return;
        }
        let pts = frame.pts();
        let source = frame.data().to_vec();
        let curvature = f32::from(self.curvature) * 0.006;
        let scanlines = u32::from(self.scanlines);
        let mask = u32::from(self.mask);
        let jitter = u32::from(self.jitter);
        let w = width as f32;
        let h = height as f32;
        let data = frame.data_mut();
        for y in 0..height {
            let base = y as usize * stride;
            let jitter_px = crt_jitter(pts, y, height, jitter);
            let scan_scale = if scanlines > 0 && y % 2 == 1 {
                100 - scanlines * 60 / 100
            } else {
                100
            };
            for x in 0..width {
                let u = (x as f32 + 0.5) / w * 2.0 - 1.0;
                let v = (y as f32 + 0.5) / h * 2.0 - 1.0;
                let radius_sq = u * u + v * v;
                let factor = 1.0 + curvature * radius_sq;
                let warped_u = u * factor;
                let warped_v = v * factor;
                let rgb = if warped_u.abs() > 1.0 || warped_v.abs() > 1.0 {
                    [0, 0, 0]
                } else {
                    let sample_x = (warped_u * 0.5 + 0.5) * w - 0.5;
                    let sample_y = (warped_v * 0.5 + 0.5) * h - 0.5 + f32::from(jitter_px as i16);
                    sample_bilinear(&source, stride, width, height, sample_x, sample_y)
                };
                let column = (x % 3) as usize;
                let dest = base + x as usize * BYTES_PER_PIXEL;
                for channel in 0..3 {
                    let mask_scale = if channel == column {
                        100
                    } else {
                        100 - mask * 35 / 100
                    };
                    let value = u32::from(rgb[channel]) * scan_scale * mask_scale / 10_000;
                    data[dest + channel] = value.min(255) as u8;
                }
            }
        }
    }
}

/// UV quantisation: every `size x size` block becomes one average colour.
///
/// `size` is clamped to `1..=128`; `size = 1` is the exact identity. Alpha is
/// left untouched.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Pixelate {
    size: u8,
}

impl Pixelate {
    /// Build the effect with a block size in pixels.
    pub fn new(size: u8) -> Self {
        Self {
            size: size.clamp(1, 128),
        }
    }
}

impl Effect for Pixelate {
    fn name(&self) -> &'static str {
        "pixelate"
    }

    fn apply(&self, frame: &mut Frame) {
        if self.size <= 1 {
            return;
        }
        let size = u32::from(self.size);
        let width = frame.width();
        let height = frame.height();
        let stride = frame.stride();
        if width == 0 || height == 0 {
            return;
        }
        let mut by = 0u32;
        while by < height {
            let y1 = (by + size).min(height);
            let mut bx = 0u32;
            while bx < width {
                let x1 = (bx + size).min(width);
                let (mut r, mut g, mut b, mut count) = (0u64, 0u64, 0u64, 0u64);
                {
                    let data = frame.data();
                    for y in by..y1 {
                        let base = y as usize * stride;
                        for x in bx..x1 {
                            let pixel = base + x as usize * BYTES_PER_PIXEL;
                            r += u64::from(data[pixel]);
                            g += u64::from(data[pixel + 1]);
                            b += u64::from(data[pixel + 2]);
                            count += 1;
                        }
                    }
                }
                if count > 0 {
                    let r = (r / count) as u8;
                    let g = (g / count) as u8;
                    let b = (b / count) as u8;
                    let data = frame.data_mut();
                    for y in by..y1 {
                        let base = y as usize * stride;
                        for x in bx..x1 {
                            let pixel = base + x as usize * BYTES_PER_PIXEL;
                            data[pixel] = r;
                            data[pixel + 1] = g;
                            data[pixel + 2] = b;
                        }
                    }
                }
                bx = x1;
            }
            by = y1;
        }
    }
}

/// Dot-matrix halftone.
///
/// `size` (the cell width) is clamped to `1..=64` and `mix` to `0..=100`. Each
/// cell paints a circular dot whose radius grows with the cell's average luma,
/// in the cell's average colour on black, then lerps toward the original by
/// `mix`. `mix = 0` is the exact identity.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Halftone {
    size: u8,
    mix: u8,
}

impl Halftone {
    /// Build the effect with a cell size and a blend mix.
    pub fn new(size: u8, mix: u8) -> Self {
        Self {
            size: size.clamp(1, 64),
            mix: mix.min(100),
        }
    }
}

impl Effect for Halftone {
    fn name(&self) -> &'static str {
        "halftone"
    }

    fn apply(&self, frame: &mut Frame) {
        if self.mix == 0 {
            return;
        }
        let size = u32::from(self.size);
        let mix = u32::from(self.mix);
        let width = frame.width();
        let height = frame.height();
        let stride = frame.stride();
        if width == 0 || height == 0 {
            return;
        }
        let mut by = 0u32;
        while by < height {
            let cell_height = (by + size).min(height) - by;
            let mut bx = 0u32;
            while bx < width {
                let cell_width = (bx + size).min(width) - bx;
                let (mut r, mut g, mut b, mut luma, mut count) = (0u64, 0u64, 0u64, 0u64, 0u64);
                {
                    let data = frame.data();
                    for y in by..by + cell_height {
                        let base = y as usize * stride;
                        for x in bx..bx + cell_width {
                            let pixel = base + x as usize * BYTES_PER_PIXEL;
                            let (pr, pg, pb) = (data[pixel], data[pixel + 1], data[pixel + 2]);
                            r += u64::from(pr);
                            g += u64::from(pg);
                            b += u64::from(pb);
                            luma += u64::from(rec709_luma(pr, pg, pb));
                            count += 1;
                        }
                    }
                }
                if count == 0 {
                    bx += cell_width;
                    continue;
                }
                let dot = [(r / count) as u8, (g / count) as u8, (b / count) as u8];
                let average_luma = (luma / count) as u32;
                // Work in doubled pixel coordinates so the cell centre and the
                // dot radius stay integers.
                let center_x2 = 2 * bx + cell_width;
                let center_y2 = 2 * by + cell_height;
                let base_dim = cell_width.min(cell_height);
                let radius2 = base_dim * average_luma / 255;
                let radius_sq = i64::from(radius2) * i64::from(radius2);
                let data = frame.data_mut();
                for y in by..by + cell_height {
                    let dy2 = i64::from(2 * y + 1) - i64::from(center_y2);
                    let base = y as usize * stride;
                    for x in bx..bx + cell_width {
                        let dx2 = i64::from(2 * x + 1) - i64::from(center_x2);
                        let inside = dx2 * dx2 + dy2 * dy2 <= radius_sq;
                        let pixel = base + x as usize * BYTES_PER_PIXEL;
                        for channel in 0..3 {
                            let original = u32::from(data[pixel + channel]);
                            let ink = if inside { u32::from(dot[channel]) } else { 0 };
                            let value = (original * (100 - mix) + ink * mix + 50) / 100;
                            data[pixel + channel] = value.min(255) as u8;
                        }
                    }
                }
                bx += cell_width;
            }
            by += cell_height;
        }
    }
}

/// Unsharp mask.
///
/// `amount` is clamped to `0..=100` and `radius` to `1..=16`. A separable,
/// edge-clamped box blur is subtracted from the original and `amount` percent
/// of that difference is added back. `amount = 0` is the exact identity.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Unsharp {
    amount: u8,
    radius: u8,
}

impl Unsharp {
    /// Build the effect with a percentage amount and a blur radius.
    pub fn new(amount: u8, radius: u8) -> Self {
        Self {
            amount: amount.min(100),
            radius: radius.clamp(1, 16),
        }
    }
}

impl Effect for Unsharp {
    fn name(&self) -> &'static str {
        "unsharp"
    }

    fn apply(&self, frame: &mut Frame) {
        if self.amount == 0 {
            return;
        }
        let width = frame.width();
        let height = frame.height();
        let stride = frame.stride();
        if width == 0 || height == 0 {
            return;
        }
        let blurred = box_blur_rgb(frame, u32::from(self.radius));
        let amount = i64::from(self.amount);
        let data = frame.data_mut();
        for y in 0..height {
            let base = y as usize * stride;
            for x in 0..width {
                let pixel = base + x as usize * BYTES_PER_PIXEL;
                for channel in 0..3 {
                    let original = i64::from(data[pixel + channel]);
                    let blur = i64::from(blurred[pixel + channel]);
                    let value = original + (original - blur) * amount / 100;
                    data[pixel + channel] = value.clamp(0, 255) as u8;
                }
            }
        }
    }
}

/// A cheap avalanche mix so nearby seeds do not produce nearby noise.
fn mix_u64(mut x: u64) -> u64 {
    x ^= x >> 33;
    x = x.wrapping_mul(0xFF51_AFD7_ED55_8CCD);
    x ^= x >> 33;
    x = x.wrapping_mul(0xC4CE_B9FE_1A85_EC53);
    x ^= x >> 33;
    x
}

/// A deterministic 32-bit hash of three coordinates.
fn hash3(a: u32, b: u32, c: u32) -> u32 {
    let h = u64::from(a).wrapping_mul(0x9E37_79B9_7F4A_7C15)
        ^ u64::from(b).wrapping_mul(0xC2B2_AE3D_27D4_EB4F)
        ^ u64::from(c).wrapping_mul(0x1656_67B1_9E37_79F9);
    (mix_u64(h) >> 32) as u32
}

/// The per-frame seed, mixed from the whole nanosecond timestamp.
fn pts_seed(pts: i64) -> u32 {
    (mix_u64(pts as u64) >> 32) as u32
}

/// A signed 16-bit noise value for one grain cell of one frame.
fn grain_noise(cell_x: u32, cell_y: u32, seed: u32) -> i32 {
    (hash3(cell_x, cell_y, seed) & 0xFFFF) as i32 - 32768
}

/// The darkening percentage for a row inside one of the glitch bands.
fn glitch_band_scale(seed: u32, y: u32, height: u32, amount: u8) -> u32 {
    if amount == 0 || height == 0 {
        return 100;
    }
    for band in 0..3u32 {
        let start = hash3(seed, band, 0x9E37) % height;
        let len = 1 + hash3(seed, band, 0x1234) % 3;
        if y >= start && y < start.saturating_add(len) {
            return 100 - u32::from(amount) * 60 / 100;
        }
    }
    100
}

/// How many pixels a row of the CRT picture jumps vertically this frame.
fn crt_jitter(pts: i64, y: u32, height: u32, jitter: u32) -> i32 {
    if jitter == 0 || height == 0 {
        return 0;
    }
    let max_shift = 1 + (jitter / 51) as i32;
    let seed = pts_seed(pts);
    for band in 0..3u32 {
        let row = hash3(seed, band, 0x5A5A) % height;
        if y == row {
            let span = 2 * max_shift as u32 + 1;
            return (hash3(seed, y, band) % span) as i32 - max_shift;
        }
    }
    0
}

/// Bilinear sample of the RGB channels; black outside the visible picture.
/// Alpha is never read here because callers leave the destination alpha alone.
fn sample_bilinear(
    data: &[u8],
    stride: usize,
    width: u32,
    height: u32,
    fx: f32,
    fy: f32,
) -> [u8; 3] {
    if width == 0 || height == 0 {
        return [0, 0, 0];
    }
    if fx < -0.5 || fy < -0.5 || fx > width as f32 - 0.5 || fy > height as f32 - 0.5 {
        return [0, 0, 0];
    }
    let x0 = fx.floor() as i32;
    let y0 = fy.floor() as i32;
    let x0 = x0.clamp(0, width as i32 - 1);
    let y0 = y0.clamp(0, height as i32 - 1);
    let x1 = (x0 + 1).clamp(0, width as i32 - 1);
    let y1 = (y0 + 1).clamp(0, height as i32 - 1);
    let tx = (fx - x0 as f32).clamp(0.0, 1.0);
    let ty = (fy - y0 as f32).clamp(0.0, 1.0);
    let mut out = [0u8; 3];
    for channel in 0..3 {
        let p00 = u32::from(data[y0 as usize * stride + x0 as usize * BYTES_PER_PIXEL + channel]);
        let p10 = u32::from(data[y0 as usize * stride + x1 as usize * BYTES_PER_PIXEL + channel]);
        let p01 = u32::from(data[y1 as usize * stride + x0 as usize * BYTES_PER_PIXEL + channel]);
        let p11 = u32::from(data[y1 as usize * stride + x1 as usize * BYTES_PER_PIXEL + channel]);
        let top = p00 as f32 * (1.0 - tx) + p10 as f32 * tx;
        let bottom = p01 as f32 * (1.0 - tx) + p11 as f32 * tx;
        let value = top * (1.0 - ty) + bottom * ty;
        out[channel] = value.round().clamp(0.0, 255.0) as u8;
    }
    out
}

/// A separable, edge-clamped box blur of the RGB channels only.
fn box_blur_rgb(frame: &Frame, radius: u32) -> Vec<u8> {
    let width = frame.width();
    let height = frame.height();
    let stride = frame.stride();
    let mut horizontal = vec![0u8; stride * height as usize];
    let mut blurred = vec![0u8; stride * height as usize];
    if width == 0 || height == 0 {
        return blurred;
    }
    let radius = i64::from(radius.max(1));
    let divisor = (2 * radius + 1) as u32;
    let source = frame.data();
    for y in 0..height {
        let base = y as usize * stride;
        for x in 0..width {
            let pixel = base + x as usize * BYTES_PER_PIXEL;
            for channel in 0..3 {
                let mut sum = 0u32;
                for dx in -radius..=radius {
                    let nx = (i64::from(x) + dx).clamp(0, i64::from(width) - 1) as usize;
                    sum += u32::from(source[base + nx * BYTES_PER_PIXEL + channel]);
                }
                horizontal[pixel + channel] = (sum / divisor) as u8;
            }
        }
    }
    for y in 0..height {
        let base = y as usize * stride;
        for x in 0..width {
            let pixel = base + x as usize * BYTES_PER_PIXEL;
            for channel in 0..3 {
                let mut sum = 0u32;
                for dy in -radius..=radius {
                    let ny = (i64::from(y) + dy).clamp(0, i64::from(height) - 1) as usize;
                    sum +=
                        u32::from(horizontal[ny * stride + x as usize * BYTES_PER_PIXEL + channel]);
                }
                blurred[pixel + channel] = (sum / divisor) as u8;
            }
        }
    }
    blurred
}

#[cfg(test)]
mod tests {
    use super::{Crt, FilmGrain, Glitch, Halftone, Pixelate, Unsharp};
    use crate::{Effect, Frame};

    fn styled_frame() -> Frame {
        let mut frame = Frame::new(6, 5, 4242);
        for y in 0..5u32 {
            for x in 0..6u32 {
                frame.set_pixel(
                    x,
                    y,
                    [
                        (10 + x * 31 + y * 7) as u8,
                        (20 + x * 11 + y * 41) as u8,
                        (30 + x * 41 + y * 3) as u8,
                        255,
                    ],
                );
            }
        }
        frame
    }

    fn assert_shape(frame: &Frame) {
        assert_eq!(frame.width(), 6);
        assert_eq!(frame.height(), 5);
        assert_eq!(frame.stride(), 24);
        assert_eq!(frame.pts(), 4242);
    }

    #[test]
    fn every_style_effect_preserves_the_frame_shape_and_pts() {
        let effects: Vec<(&str, Box<dyn Effect>)> = vec![
            ("film_grain", Box::new(FilmGrain::new(60, 3))),
            ("glitch", Box::new(Glitch::new(70, 8))),
            ("crt", Box::new(Crt::new(50, 40, 30, 20))),
            ("pixelate", Box::new(Pixelate::new(3))),
            ("halftone", Box::new(Halftone::new(4, 80))),
            ("unsharp", Box::new(Unsharp::new(80, 2))),
        ];
        for (name, effect) in effects {
            let mut frame = styled_frame();
            effect.apply(&mut frame);
            assert_eq!(effect.name(), name);
            assert_shape(&frame);
        }
    }

    #[test]
    fn film_grain_at_zero_amount_is_the_identity() {
        let mut frame = styled_frame();
        let before = frame.clone();
        FilmGrain::new(0, 4).apply(&mut frame);
        assert_eq!(frame, before);
    }

    #[test]
    fn film_grain_is_deterministic_at_one_pts_and_animates_across_pts() {
        let effect = FilmGrain::new(100, 2);
        let mut first = styled_frame();
        let mut second = styled_frame();
        effect.apply(&mut first);
        effect.apply(&mut second);
        assert_eq!(first, second);

        let mut later = styled_frame();
        later.set_pts(4242 + 1_000_000_000);
        effect.apply(&mut later);
        assert_ne!(first.data(), later.data());
        assert_eq!(later.width(), 6);
        assert_eq!(later.height(), 5);
        assert_eq!(later.stride(), 24);
        assert_eq!(later.pts(), 1000004242);
    }

    #[test]
    fn glitch_at_zero_amount_is_the_identity() {
        let mut frame = styled_frame();
        let before = frame.clone();
        Glitch::new(0, 8).apply(&mut frame);
        assert_eq!(frame, before);
    }

    #[test]
    fn crt_with_all_controls_zero_is_the_identity() {
        let mut frame = styled_frame();
        let before = frame.clone();
        Crt::new(0, 0, 0, 0).apply(&mut frame);
        assert_eq!(frame, before);
    }

    #[test]
    fn pixelate_size_one_is_the_identity_and_a_block_becomes_uniform() {
        let mut frame = styled_frame();
        let before = frame.clone();
        Pixelate::new(1).apply(&mut frame);
        assert_eq!(frame, before);

        let mut frame = styled_frame();
        Pixelate::new(2).apply(&mut frame);
        let top_left = frame.pixel(0, 0).unwrap();
        for y in 0..2 {
            for x in 0..2 {
                assert_eq!(frame.pixel(x, y).unwrap(), top_left);
            }
        }
        assert_shape(&frame);
    }

    #[test]
    fn halftone_at_zero_mix_is_the_identity() {
        let mut frame = styled_frame();
        let before = frame.clone();
        Halftone::new(4, 0).apply(&mut frame);
        assert_eq!(frame, before);
    }

    #[test]
    fn unsharp_at_zero_amount_is_the_identity() {
        let mut frame = styled_frame();
        let before = frame.clone();
        Unsharp::new(0, 4).apply(&mut frame);
        assert_eq!(frame, before);
    }
}
